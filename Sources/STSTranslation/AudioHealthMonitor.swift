import Foundation

public enum HealthSignal: Equatable, Sendable {
    case responsesWithoutPlayableAudio(count: Int)
    case transcriptWithoutPCM(seconds: Double)
    case pcmByteCount(Int)
    case expectedOutputLevel(seconds: Double, dbfs: Double)

    public static let threeResponsesWithoutAudio = Self.responsesWithoutPlayableAudio(count: 3)

    public static func invalidPCMByteCount(_ byteCount: Int) -> Self {
        .pcmByteCount(byteCount)
    }

    public static func silentExpectedOutput(seconds: Double, dbfs: Double) -> Self {
        .expectedOutputLevel(seconds: seconds, dbfs: dbfs)
    }
}

public enum AudioHealthFailure: Equatable, Hashable, Sendable {
    case threeResponsesWithoutAudio
    case transcriptWithoutPCM
    case invalidPCMByteCount(Int)
    case invalidPCMFormat(sampleRate: Int, channelCount: Int, bitsPerSample: Int)
    case silentExpectedOutput
    /// A producer violated the bounded observation protocol. This is never an
    /// automatic stable-voice signal; callers must handle it as translation failure.
    case observationWindowOverflow
}

public enum AudioHealthAction: Equatable, Sendable {
    case continueCharacterizedAudio
    case switchToStableVoice
    case handleTranslationFailure
}

public struct AudioHealthIncident: Equatable, Sendable {
    public let failure: AudioHealthFailure
    public let action: AudioHealthAction

    public init(failure: AudioHealthFailure, action: AudioHealthAction) {
        self.failure = failure
        self.action = action
    }
}

public struct PCMObservation: Equatable, Sendable {
    public let bytes: Data
    public let sampleRate: Int
    public let channelCount: Int
    public let bitsPerSample: Int
    public let at: Duration

    public init(
        bytes: Data,
        sampleRate: Int,
        channelCount: Int,
        bitsPerSample: Int,
        at: Duration
    ) {
        self.bytes = bytes
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitsPerSample = bitsPerSample
        self.at = at
    }
}

public enum AudioHealthObservation: Equatable, Sendable {
    case generationStarted(generationID: UInt64, firstResponseSequence: UInt64 = 1)
    /// A strict final barrier for one response. Producers, including the Task 18
    /// adapter, must serialize every PCM and transcription observation for this
    /// response before this event. Later observations for it are discarded.
    case responseCompleted(
        generationID: UInt64,
        responseSequence: UInt64,
        at: Duration
    )
    case outputTranscription(
        generationID: UInt64,
        responseSequence: UInt64,
        state: TranscriptionState,
        at: Duration
    )
    case pcm(
        generationID: UInt64,
        responseSequence: UInt64,
        pcm: PCMObservation
    )
    case timeAdvanced(generationID: UInt64, to: Duration)
    case expectedSpeechLevel(
        generationID: UInt64,
        responseSequence: UInt64,
        segmentID: UInt64,
        start: Duration,
        duration: Duration,
        outputTranscription: TranscriptionState,
        dbfs: Double
    )
    case expectedSpeechGap(generationID: UInt64)

    fileprivate var generationID: UInt64 {
        switch self {
        case .generationStarted(let generationID, _),
             .responseCompleted(let generationID, _, _),
             .outputTranscription(let generationID, _, _, _),
             .pcm(let generationID, _, _),
             .timeAdvanced(let generationID, _),
             .expectedSpeechLevel(let generationID, _, _, _, _, _, _),
             .expectedSpeechGap(let generationID):
            generationID
        }
    }
}

public final class AudioHealthMonitor: @unchecked Sendable {
    private enum PendingFailureKey: Hashable {
        case transcriptWithoutPCM
        case invalidPCM
        case silence(UInt64)
    }

    private struct PendingFailure {
        let key: PendingFailureKey
        let failure: AudioHealthFailure
    }

    private struct ResponseState {
        var hasChineseTranscript = false
        var hasFinalChinese = false
        var transcriptDeadline: Duration?
        var transcriptDeadlineExpired = false
        var hasPlayablePCM = false
        var invalidPCMFailure: AudioHealthFailure?
        var completed = false
        var pendingFailures = [PendingFailure]()
        var emittedFailures = Set<PendingFailureKey>()

        mutating func addPending(
            _ failure: AudioHealthFailure,
            key: PendingFailureKey
        ) {
            guard !pendingFailures.contains(where: { $0.key == key }) else { return }
            pendingFailures.append(PendingFailure(key: key, failure: failure))
        }

        mutating func cancelPendingTranscriptFailureIfUnemitted() {
            guard !emittedFailures.contains(.transcriptWithoutPCM) else { return }
            pendingFailures.removeAll { $0.key == .transcriptWithoutPCM }
            transcriptDeadline = nil
            transcriptDeadlineExpired = false
        }

        var hasUnresolvedDeadline: Bool {
            transcriptDeadline != nil && !transcriptDeadlineExpired && !hasPlayablePCM
        }
    }

    private struct SilenceState {
        var responseSequence: UInt64?
        var segmentID: UInt64?
        var windowID: UInt64?
        var end: Duration?
        var duration = Duration.zero
        var thresholdRecorded = false

        mutating func reset() {
            self = SilenceState()
        }
    }

    private struct State {
        var generationID: UInt64?
        var currentTime = Duration.zero
        var nextResponseSequence: UInt64 = 1
        var responses = [UInt64: ResponseState]()
        var consecutiveResponsesWithoutAudio = 0
        var missingAudioActionRank = 0
        var nextSilenceWindowID: UInt64 = 0
        var silence = SilenceState()

        mutating func activate(generationID: UInt64, firstResponseSequence: UInt64) {
            self = State(
                generationID: generationID,
                nextResponseSequence: firstResponseSequence
            )
        }
    }

    static let responseStateLimit: UInt64 = 256
    private let lock = NSLock()
    private var state = State()

    public init() {}

    public func observe(_ observation: AudioHealthObservation) -> [AudioHealthIncident] {
        lock.withLock {
            if case .generationStarted(let generationID, let firstSequence) = observation {
                if state.generationID.map({ generationID > $0 }) ?? true {
                    state.activate(
                        generationID: generationID,
                        firstResponseSequence: firstSequence
                    )
                }
                return []
            }
            guard observation.generationID == state.generationID else { return [] }

            switch observation {
            case .generationStarted:
                return []
            case .responseCompleted(_, let sequence, let timestamp):
                advanceClock(to: timestamp)
                var incidents = settleExpiredDeadlines()
                let admission = admitResponse(sequence)
                incidents += admission.incidents
                guard admission.allowed else { return incidents }
                incidents += completeResponse(sequence: sequence)
                return incidents

            case .outputTranscription(_, let sequence, let transcription, let timestamp):
                advanceClock(to: timestamp)
                var incidents = settleExpiredDeadlines()
                let admission = admitResponse(sequence)
                incidents += admission.incidents
                guard admission.allowed else { return incidents }
                incidents += recordTranscription(
                    transcription,
                    sequence: sequence,
                    at: timestamp
                )
                incidents += settleExpiredDeadlines()
                return incidents

            case .pcm(_, let sequence, let pcm):
                advanceClock(to: pcm.at)
                var incidents = settleExpiredDeadlines()
                let admission = admitResponse(sequence)
                incidents += admission.incidents
                guard admission.allowed else { return incidents }
                incidents += recordPCM(pcm, sequence: sequence)
                return incidents

            case .timeAdvanced(_, let timestamp):
                advanceClock(to: timestamp)
                return settleExpiredDeadlines()

            case .expectedSpeechLevel(
                _, let response, let segment, let start, let duration,
                let transcription, let dbfs
            ):
                advanceClock(to: start + duration)
                var incidents = settleExpiredDeadlines()
                guard duration > .zero, !dbfs.isNaN, dbfs != .infinity else {
                    return incidents
                }
                let admission = admitResponse(response)
                incidents += admission.incidents
                guard admission.allowed else { return incidents }
                incidents += recordTranscription(
                    transcription,
                    sequence: response,
                    at: start + duration
                )
                incidents += recordExpectedSpeech(
                    responseSequence: response,
                    segmentID: segment,
                    start: start,
                    duration: duration,
                    dbfs: dbfs
                )
                incidents += settleExpiredDeadlines()
                return incidents

            case .expectedSpeechGap:
                state.silence.reset()
                return []
            }
        }
    }

    var debugTrackedResponseCount: Int {
        lock.withLock { state.responses.count }
    }

    func failure(for signal: HealthSignal) -> AudioHealthFailure? {
        switch signal {
        case .responsesWithoutPlayableAudio(let count):
            return count >= 3 ? .threeResponsesWithoutAudio : nil
        case .transcriptWithoutPCM(let seconds):
            return seconds.isFinite && seconds >= 1.5 ? .transcriptWithoutPCM : nil
        case .pcmByteCount(let byteCount):
            return byteCount <= 0 || !byteCount.isMultiple(of: MemoryLayout<Int16>.size)
                ? .invalidPCMByteCount(byteCount)
                : nil
        case .expectedOutputLevel(let seconds, let dbfs):
            guard seconds.isFinite, seconds >= 1, !dbfs.isNaN, dbfs != .infinity else {
                return nil
            }
            return dbfs < -60 ? .silentExpectedOutput : nil
        }
    }

    private func advanceClock(to timestamp: Duration) {
        state.currentTime = max(state.currentTime, timestamp)
    }

    private func admitResponse(
        _ sequence: UInt64
    ) -> (allowed: Bool, incidents: [AudioHealthIncident]) {
        guard sequence >= state.nextResponseSequence else { return (false, []) }
        if let response = state.responses[sequence] {
            return (!response.completed, [])
        }

        let outsideFutureWindow = sequence - state.nextResponseSequence
            >= Self.responseStateLimit
        let atCapacity = state.responses.count >= Int(Self.responseStateLimit)
        var incidents = [AudioHealthIncident]()
        if outsideFutureWindow || atCapacity {
            recoverFromObservationOverflow(at: sequence)
            incidents.append(AudioHealthIncident(
                failure: .observationWindowOverflow,
                action: .handleTranslationFailure
            ))
        }
        state.responses[sequence] = ResponseState()
        return (true, incidents)
    }

    private func recoverFromObservationOverflow(at sequence: UInt64) {
        state.responses.removeAll(keepingCapacity: true)
        state.nextResponseSequence = sequence
        state.consecutiveResponsesWithoutAudio = 0
        state.missingAudioActionRank = 0
        state.silence.reset()
    }

    private func recordTranscription(
        _ transcription: TranscriptionState,
        sequence: UInt64,
        at timestamp: Duration
    ) -> [AudioHealthIncident] {
        guard var response = state.responses[sequence], !response.completed else { return [] }
        guard isNonemptyChineseTranscription(transcription) else { return [] }

        if !response.hasChineseTranscript {
            response.hasChineseTranscript = true
            if !response.hasPlayablePCM {
                response.transcriptDeadline = timestamp + .milliseconds(1_500)
            }
        }
        if isValidFinalChineseTranscript(transcription) {
            response.hasFinalChinese = true
        }
        let incidents = classifyPendingFailures(in: &response)
        state.responses[sequence] = response
        return incidents
    }

    private func recordPCM(
        _ pcm: PCMObservation,
        sequence: UInt64
    ) -> [AudioHealthIncident] {
        guard var response = state.responses[sequence], !response.completed else { return [] }
        if let failure = invalidPCMFailure(pcm) {
            if response.invalidPCMFailure == nil {
                response.invalidPCMFailure = failure
                response.addPending(failure, key: .invalidPCM)
            }
        } else {
            response.hasPlayablePCM = true
            if let deadline = response.transcriptDeadline,
               pcm.at < deadline,
               !response.emittedFailures.contains(.transcriptWithoutPCM) {
                response.cancelPendingTranscriptFailureIfUnemitted()
            }
        }
        let incidents = classifyPendingFailures(in: &response)
        state.responses[sequence] = response
        return incidents
    }

    private func completeResponse(sequence: UInt64) -> [AudioHealthIncident] {
        guard var response = state.responses[sequence], !response.completed else { return [] }
        response.completed = true
        var incidents = classifyPendingFailures(in: &response)
        state.responses[sequence] = response

        while let current = state.responses[state.nextResponseSequence], current.completed {
            if current.hasPlayablePCM {
                state.consecutiveResponsesWithoutAudio = 0
                state.missingAudioActionRank = 0
            } else {
                state.consecutiveResponsesWithoutAudio += 1
                if state.consecutiveResponsesWithoutAudio >= 3 {
                    let action: AudioHealthAction = current.hasFinalChinese
                        ? .switchToStableVoice
                        : .handleTranslationFailure
                    let rank = actionRank(action)
                    if rank > state.missingAudioActionRank {
                        state.missingAudioActionRank = rank
                        incidents.append(AudioHealthIncident(
                            failure: .threeResponsesWithoutAudio,
                            action: action
                        ))
                    }
                }
            }

            let foldedSequence = state.nextResponseSequence
            guard state.nextResponseSequence < UInt64.max else { break }
            state.nextResponseSequence += 1
            if current.hasUnresolvedDeadline {
                state.responses[foldedSequence] = current
            } else {
                state.responses.removeValue(forKey: foldedSequence)
            }
        }
        cleanupResolvedCompletedResponses()
        return incidents
    }

    private func settleExpiredDeadlines() -> [AudioHealthIncident] {
        var incidents = [AudioHealthIncident]()
        let sequences = state.responses.keys.sorted()
        for sequence in sequences {
            guard var response = state.responses[sequence],
                  let deadline = response.transcriptDeadline,
                  !response.transcriptDeadlineExpired,
                  !response.hasPlayablePCM,
                  state.currentTime >= deadline
            else {
                continue
            }
            response.transcriptDeadlineExpired = true
            response.addPending(.transcriptWithoutPCM, key: .transcriptWithoutPCM)
            incidents += classifyPendingFailures(in: &response)
            state.responses[sequence] = response
        }
        cleanupResolvedCompletedResponses()
        return incidents
    }

    private func recordExpectedSpeech(
        responseSequence: UInt64,
        segmentID: UInt64,
        start: Duration,
        duration: Duration,
        dbfs: Double
    ) -> [AudioHealthIncident] {
        guard var response = state.responses[responseSequence], !response.completed else {
            return []
        }
        guard dbfs < -60 else {
            state.silence.reset()
            return []
        }

        let contiguous = state.silence.responseSequence == responseSequence
            && state.silence.segmentID == segmentID
            && state.silence.end == start
        if !contiguous {
            state.silence.reset()
            state.nextSilenceWindowID &+= 1
            state.silence.responseSequence = responseSequence
            state.silence.segmentID = segmentID
            state.silence.windowID = state.nextSilenceWindowID
        }
        state.silence.end = start + duration
        state.silence.duration += duration

        if state.silence.duration >= .seconds(1),
           !state.silence.thresholdRecorded,
           let windowID = state.silence.windowID {
            state.silence.thresholdRecorded = true
            response.addPending(.silentExpectedOutput, key: .silence(windowID))
        }
        let incidents = classifyPendingFailures(in: &response)
        state.responses[responseSequence] = response
        return incidents
    }

    private func classifyPendingFailures(
        in response: inout ResponseState
    ) -> [AudioHealthIncident] {
        let action: AudioHealthAction
        if response.hasFinalChinese {
            action = .switchToStableVoice
        } else if response.completed {
            action = .handleTranslationFailure
        } else {
            return []
        }

        var incidents = [AudioHealthIncident]()
        for pending in response.pendingFailures
        where response.emittedFailures.insert(pending.key).inserted {
            incidents.append(AudioHealthIncident(
                failure: pending.failure,
                action: action
            ))
        }
        return incidents
    }

    private func cleanupResolvedCompletedResponses() {
        state.responses = state.responses.filter { sequence, response in
            if sequence >= state.nextResponseSequence { return true }
            return response.completed && response.hasUnresolvedDeadline
        }
    }

    private func actionRank(_ action: AudioHealthAction) -> Int {
        switch action {
        case .continueCharacterizedAudio: 0
        case .handleTranslationFailure: 1
        case .switchToStableVoice: 2
        }
    }
}

private func invalidPCMFailure(_ pcm: PCMObservation) -> AudioHealthFailure? {
    guard pcm.sampleRate == 24_000,
          pcm.channelCount == 1,
          pcm.bitsPerSample == 16
    else {
        return .invalidPCMFormat(
            sampleRate: pcm.sampleRate,
            channelCount: pcm.channelCount,
            bitsPerSample: pcm.bitsPerSample
        )
    }
    guard !pcm.bytes.isEmpty,
          pcm.bytes.count.isMultiple(of: MemoryLayout<Int16>.size)
    else {
        return .invalidPCMByteCount(pcm.bytes.count)
    }
    return nil
}

func isValidFinalChineseTranscript(_ transcription: TranscriptionState) -> Bool {
    guard case .final(let transcript) = transcription else { return false }
    return isValidChineseTranscript(transcript)
}

func isValidChineseTranscript(_ transcription: TranscriptionState) -> Bool {
    isNonemptyChineseTranscription(transcription)
}

private func isNonemptyChineseTranscription(_ transcription: TranscriptionState) -> Bool {
    switch transcription {
    case .unavailable:
        false
    case .partial(let transcript), .final(let transcript):
        isValidChineseTranscript(transcript)
    }
}

func isValidChineseTranscript(_ transcript: String?) -> Bool {
    guard let transcript,
          !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
        return false
    }
    return transcript.unicodeScalars.contains { scalar in
        switch scalar.value {
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x20000...0x2CEAF:
            true
        default:
            false
        }
    }
}
