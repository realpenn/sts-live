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

public enum AudioHealthObservation: Equatable, Sendable {
    case responseCompleted(
        generationID: UInt64,
        responseSequence: UInt64,
        outputTranscription: TranscriptionState,
        pcm: Data,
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
        bytes: Data,
        at: Duration
    )
    case timeAdvanced(generationID: UInt64, to: Duration)
    case expectedSpeechLevel(
        generationID: UInt64,
        outputTranscription: TranscriptionState,
        duration: Duration,
        dbfs: Double
    )

    var generationID: UInt64 {
        switch self {
        case .responseCompleted(let generationID, _, _, _, _),
             .outputTranscription(let generationID, _, _, _),
             .pcm(let generationID, _, _, _),
             .timeAdvanced(let generationID, _),
             .expectedSpeechLevel(let generationID, _, _, _):
            generationID
        }
    }
}

public final class AudioHealthMonitor: @unchecked Sendable {
    private struct ResponseState {
        var outputTranscription = TranscriptionState.unavailable
        var hasPlayablePCM = false
        var transcriptDeadline: Duration?
    }

    private struct State {
        var generationID: UInt64?
        var responses = [UInt64: ResponseState]()
        var completedResponses = Set<UInt64>()
        var invalidPCMResponses = Set<UInt64>()
        var consecutiveResponsesWithoutAudio = 0
        var missingAudioIncidentEmitted = false
        var quietExpectedDuration = Duration.zero
        var silenceIncidentEmitted = false

        mutating func reset(for generationID: UInt64) {
            self = State(generationID: generationID)
        }
    }

    private let lock = NSLock()
    private var state = State()

    public init() {}

    public func observe(_ observation: AudioHealthObservation) -> [AudioHealthIncident] {
        lock.withLock {
            if state.generationID != observation.generationID {
                state.reset(for: observation.generationID)
            }
            switch observation {
            case .responseCompleted(
                _, let sequence, let transcription, let pcm, let timestamp
            ):
                var incidents = recordTranscription(
                    transcription,
                    sequence: sequence,
                    at: timestamp
                )
                if !pcm.isEmpty {
                    incidents += recordPCM(pcm, sequence: sequence)
                }
                incidents += completeResponse(sequence: sequence)
                return incidents
            case .outputTranscription(_, let sequence, let transcription, let timestamp):
                return recordTranscription(
                    transcription,
                    sequence: sequence,
                    at: timestamp
                )
            case .pcm(_, let sequence, let bytes, _):
                return recordPCM(bytes, sequence: sequence)
            case .timeAdvanced(_, let timestamp):
                return advanceTime(to: timestamp)
            case .expectedSpeechLevel(_, let transcription, let duration, let dbfs):
                return recordExpectedSpeech(
                    transcription: transcription,
                    duration: duration,
                    dbfs: dbfs
                )
            }
        }
    }

    func failure(for signal: HealthSignal) -> AudioHealthFailure? {
        switch signal {
        case .responsesWithoutPlayableAudio(let count):
            return count >= 3 ? AudioHealthFailure.threeResponsesWithoutAudio : nil
        case .transcriptWithoutPCM(let seconds):
            return seconds.isFinite && seconds >= 1.5
                ? AudioHealthFailure.transcriptWithoutPCM
                : nil
        case .pcmByteCount(let byteCount):
            return byteCount <= 0 || !byteCount.isMultiple(of: MemoryLayout<Int16>.size)
                ? AudioHealthFailure.invalidPCMByteCount(byteCount)
                : nil
        case .expectedOutputLevel(let seconds, let dbfs):
            guard seconds.isFinite, seconds >= 1,
                  !dbfs.isNaN, dbfs != .infinity
            else {
                return nil
            }
            return dbfs < -60 ? .silentExpectedOutput : nil
        }
    }

    private func recordTranscription(
        _ transcription: TranscriptionState,
        sequence: UInt64,
        at timestamp: Duration
    ) -> [AudioHealthIncident] {
        var response = state.responses[sequence] ?? ResponseState()
        response.outputTranscription = transcription
        response.transcriptDeadline = isValidChineseTranscript(transcription)
            && !response.hasPlayablePCM
            ? timestamp + .milliseconds(1_500)
            : nil
        state.responses[sequence] = response
        return []
    }

    private func recordPCM(
        _ pcm: Data,
        sequence: UInt64
    ) -> [AudioHealthIncident] {
        var response = state.responses[sequence] ?? ResponseState()
        let playable = !pcm.isEmpty
            && pcm.count.isMultiple(of: MemoryLayout<Int16>.size)
        if playable {
            response.hasPlayablePCM = true
            response.transcriptDeadline = nil
            state.responses[sequence] = response
            return []
        }
        state.responses[sequence] = response
        guard state.invalidPCMResponses.insert(sequence).inserted else {
            return []
        }
        return [incident(
            .invalidPCMByteCount(pcm.count),
            transcription: response.outputTranscription
        )]
    }

    private func completeResponse(sequence: UInt64) -> [AudioHealthIncident] {
        guard state.completedResponses.insert(sequence).inserted else { return [] }
        let response = state.responses[sequence] ?? ResponseState()
        if response.hasPlayablePCM {
            state.consecutiveResponsesWithoutAudio = 0
            state.missingAudioIncidentEmitted = false
            return []
        }
        state.consecutiveResponsesWithoutAudio += 1
        guard state.consecutiveResponsesWithoutAudio >= 3,
              !state.missingAudioIncidentEmitted
        else {
            return []
        }
        state.missingAudioIncidentEmitted = true
        return [incident(
            .threeResponsesWithoutAudio,
            transcription: response.outputTranscription
        )]
    }

    private func advanceTime(to timestamp: Duration) -> [AudioHealthIncident] {
        let expired = state.responses
            .filter { _, response in
                guard let deadline = response.transcriptDeadline else { return false }
                return !response.hasPlayablePCM && deadline <= timestamp
            }
            .map(\.key)
            .sorted()
        return expired.compactMap { sequence in
            guard var response = state.responses[sequence] else { return nil }
            response.transcriptDeadline = nil
            state.responses[sequence] = response
            return incident(
                .transcriptWithoutPCM,
                transcription: response.outputTranscription
            )
        }
    }

    private func recordExpectedSpeech(
        transcription: TranscriptionState,
        duration: Duration,
        dbfs: Double
    ) -> [AudioHealthIncident] {
        guard duration > .zero, !dbfs.isNaN, dbfs != .infinity else { return [] }
        if dbfs >= -60 {
            state.quietExpectedDuration = .zero
            state.silenceIncidentEmitted = false
            return []
        }
        state.quietExpectedDuration += duration
        guard state.quietExpectedDuration >= .seconds(1),
              !state.silenceIncidentEmitted
        else {
            return []
        }
        state.silenceIncidentEmitted = true
        return [incident(.silentExpectedOutput, transcription: transcription)]
    }

    private func incident(
        _ failure: AudioHealthFailure,
        transcription: TranscriptionState
    ) -> AudioHealthIncident {
        AudioHealthIncident(
            failure: failure,
            action: isValidChineseTranscript(transcription)
                ? .switchToStableVoice
                : .handleTranslationFailure
        )
    }
}

func isValidChineseTranscript(_ transcription: TranscriptionState) -> Bool {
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
