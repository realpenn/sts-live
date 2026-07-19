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
    case silentExpectedOutput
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
    private struct ResponseState {
        var hasFinalChinese = false
        var transcriptDeadline: Duration?
        var transcriptFaultSettled = false
        var hasPlayablePCM = false
        var malformedPCMByteCount: Int?
        var completed = false
        var missingAudioRunID: UInt64?
        var emittedActionRanks = [AudioHealthFailure: Int]()
    }

    private struct SilenceState {
        var responseSequence: UInt64?
        var segmentID: UInt64?
        var end: Duration?
        var duration = Duration.zero
        var emittedActionRank = 0

        mutating func reset() {
            self = SilenceState()
        }
    }

    private struct State {
        var generationID: UInt64?
        var nextResponseSequence: UInt64 = 1
        var responses = [UInt64: ResponseState]()
        var consecutiveResponsesWithoutAudio = 0
        var missingAudioActionRank = 0
        var missingAudioRunID: UInt64 = 0
        var silence = SilenceState()

        mutating func activate(generationID: UInt64, firstResponseSequence: UInt64) {
            self = State(
                generationID: generationID,
                nextResponseSequence: firstResponseSequence
            )
        }
    }

    private static let responseRetentionLimit: UInt64 = 256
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
                var incidents = advanceTime(to: timestamp)
                incidents += completeResponse(sequence: sequence)
                return incidents
            case .outputTranscription(_, let sequence, let transcription, let timestamp):
                var incidents = advanceTime(to: timestamp)
                incidents += recordTranscription(
                    transcription,
                    sequence: sequence,
                    at: timestamp
                )
                return incidents
            case .pcm(_, let sequence, let pcm):
                var incidents = advanceTime(to: pcm.at)
                incidents += recordPCM(pcm, sequence: sequence)
                return incidents
            case .timeAdvanced(_, let timestamp):
                return advanceTime(to: timestamp)
            case .expectedSpeechLevel(
                _, let response, let segment, let start, let duration,
                let transcription, let dbfs
            ):
                return recordExpectedSpeech(
                    responseSequence: response,
                    segmentID: segment,
                    start: start,
                    duration: duration,
                    transcription: transcription,
                    dbfs: dbfs
                )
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

    private func responseIsInWindow(_ sequence: UInt64) -> Bool {
        if sequence < state.nextResponseSequence {
            return state.responses[sequence] != nil
        }
        return sequence - state.nextResponseSequence < Self.responseRetentionLimit
    }

    private func recordTranscription(
        _ transcription: TranscriptionState,
        sequence: UInt64,
        at timestamp: Duration
    ) -> [AudioHealthIncident] {
        guard responseIsInWindow(sequence), isValidFinalChineseTranscript(transcription) else {
            return []
        }
        var response = state.responses[sequence] ?? ResponseState()
        guard !response.hasFinalChinese else { return [] }
        response.hasFinalChinese = true
        if !response.hasPlayablePCM, !response.transcriptFaultSettled {
            response.transcriptDeadline = timestamp + .milliseconds(1_500)
        }

        var incidents = [AudioHealthIncident]()
        if let byteCount = response.malformedPCMByteCount,
           let incident = emit(
               failure: .invalidPCMByteCount(byteCount),
               action: .switchToStableVoice,
               response: &response
           ) {
            incidents.append(incident)
        }
        if response.completed,
           response.missingAudioRunID == state.missingAudioRunID,
           state.consecutiveResponsesWithoutAudio >= 3,
           state.missingAudioActionRank < actionRank(.switchToStableVoice) {
            state.missingAudioActionRank = actionRank(.switchToStableVoice)
            incidents.append(AudioHealthIncident(
                failure: .threeResponsesWithoutAudio,
                action: .switchToStableVoice
            ))
        }
        state.responses[sequence] = response
        return incidents
    }

    private func recordPCM(
        _ pcm: PCMObservation,
        sequence: UInt64
    ) -> [AudioHealthIncident] {
        guard responseIsInWindow(sequence) else { return [] }
        var response = state.responses[sequence] ?? ResponseState()
        if isPlayableGeminiPCM(pcm) {
            response.hasPlayablePCM = true
            response.transcriptDeadline = nil
            state.responses[sequence] = response
            return []
        }
        if response.malformedPCMByteCount == nil {
            response.malformedPCMByteCount = pcm.bytes.count
        }
        var incidents = [AudioHealthIncident]()
        if response.hasFinalChinese,
           let byteCount = response.malformedPCMByteCount,
           let incident = emit(
               failure: .invalidPCMByteCount(byteCount),
               action: .switchToStableVoice,
               response: &response
           ) {
            incidents.append(incident)
        }
        state.responses[sequence] = response
        return incidents
    }

    private func completeResponse(sequence: UInt64) -> [AudioHealthIncident] {
        guard sequence >= state.nextResponseSequence,
              sequence - state.nextResponseSequence < Self.responseRetentionLimit
        else {
            return []
        }
        var response = state.responses[sequence] ?? ResponseState()
        guard !response.completed else { return [] }
        response.completed = true
        state.responses[sequence] = response

        var incidents = [AudioHealthIncident]()
        while var current = state.responses[state.nextResponseSequence], current.completed {
            if let byteCount = current.malformedPCMByteCount {
                let action: AudioHealthAction = current.hasFinalChinese
                    ? .switchToStableVoice
                    : .handleTranslationFailure
                if let incident = emit(
                    failure: .invalidPCMByteCount(byteCount),
                    action: action,
                    response: &current
                ) {
                    incidents.append(incident)
                }
            }

            if current.hasPlayablePCM {
                state.consecutiveResponsesWithoutAudio = 0
                state.missingAudioActionRank = 0
                state.missingAudioRunID &+= 1
            } else {
                current.missingAudioRunID = state.missingAudioRunID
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
            state.responses[state.nextResponseSequence] = current
            guard state.nextResponseSequence < UInt64.max else { break }
            state.nextResponseSequence += 1
        }
        pruneResponses()
        return incidents
    }

    private func advanceTime(to timestamp: Duration) -> [AudioHealthIncident] {
        let expired = state.responses.compactMap { sequence, response -> UInt64? in
            guard let deadline = response.transcriptDeadline,
                  !response.transcriptFaultSettled,
                  !response.hasPlayablePCM,
                  timestamp >= deadline
            else {
                return nil
            }
            return sequence
        }.sorted()

        return expired.compactMap { sequence in
            guard var response = state.responses[sequence] else { return nil }
            response.transcriptDeadline = nil
            response.transcriptFaultSettled = true
            let incident = emit(
                failure: .transcriptWithoutPCM,
                action: .switchToStableVoice,
                response: &response
            )
            state.responses[sequence] = response
            return incident
        }
    }

    private func recordExpectedSpeech(
        responseSequence: UInt64,
        segmentID: UInt64,
        start: Duration,
        duration: Duration,
        transcription: TranscriptionState,
        dbfs: Double
    ) -> [AudioHealthIncident] {
        guard duration > .zero, !dbfs.isNaN, dbfs != .infinity else { return [] }
        guard dbfs < -60 else {
            state.silence.reset()
            return []
        }

        let contiguous = state.silence.responseSequence == responseSequence
            && state.silence.segmentID == segmentID
            && state.silence.end == start
        if !contiguous {
            state.silence.reset()
            state.silence.responseSequence = responseSequence
            state.silence.segmentID = segmentID
        }
        state.silence.end = start + duration
        state.silence.duration += duration

        guard state.silence.duration >= .seconds(1) else { return [] }
        let action: AudioHealthAction = isValidFinalChineseTranscript(transcription)
            ? .switchToStableVoice
            : .handleTranslationFailure
        let rank = actionRank(action)
        guard rank > state.silence.emittedActionRank else { return [] }
        state.silence.emittedActionRank = rank
        return [AudioHealthIncident(failure: .silentExpectedOutput, action: action)]
    }

    private func emit(
        failure: AudioHealthFailure,
        action: AudioHealthAction,
        response: inout ResponseState
    ) -> AudioHealthIncident? {
        let rank = actionRank(action)
        guard rank > response.emittedActionRanks[failure, default: 0] else { return nil }
        response.emittedActionRanks[failure] = rank
        return AudioHealthIncident(failure: failure, action: action)
    }

    private func actionRank(_ action: AudioHealthAction) -> Int {
        switch action {
        case .continueCharacterizedAudio: 0
        case .handleTranslationFailure: 1
        case .switchToStableVoice: 2
        }
    }

    private func pruneResponses() {
        let lowerBound = state.nextResponseSequence > Self.responseRetentionLimit
            ? state.nextResponseSequence - Self.responseRetentionLimit
            : 0
        state.responses = state.responses.filter { sequence, _ in
            sequence >= lowerBound
                && (sequence < state.nextResponseSequence
                    || sequence - state.nextResponseSequence < Self.responseRetentionLimit)
        }
    }
}

private func isPlayableGeminiPCM(_ pcm: PCMObservation) -> Bool {
    pcm.sampleRate == 24_000
        && pcm.channelCount == 1
        && pcm.bitsPerSample == 16
        && !pcm.bytes.isEmpty
        && pcm.bytes.count.isMultiple(of: MemoryLayout<Int16>.size)
}

func isValidFinalChineseTranscript(_ transcription: TranscriptionState) -> Bool {
    guard case .final(let transcript) = transcription else { return false }
    return isValidChineseTranscript(transcript)
}

func isValidChineseTranscript(_ transcription: TranscriptionState) -> Bool {
    isValidFinalChineseTranscript(transcription)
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
