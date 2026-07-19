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

public enum AudioHealthFailure: Equatable, Sendable {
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

public struct AudioHealthMonitor: Sendable {
    public init() {}

    public func failure(for signal: HealthSignal) -> AudioHealthFailure? {
        switch signal {
        case .responsesWithoutPlayableAudio(let count):
            count >= 3 ? .threeResponsesWithoutAudio : nil
        case .transcriptWithoutPCM(let seconds):
            seconds.isFinite && seconds >= 1.5 ? .transcriptWithoutPCM : nil
        case .pcmByteCount(let byteCount):
            byteCount <= 0 || !byteCount.isMultiple(of: MemoryLayout<Int16>.size)
                ? .invalidPCMByteCount(byteCount)
                : nil
        case .expectedOutputLevel(let seconds, let dbfs):
            seconds.isFinite && dbfs.isFinite && seconds >= 1 && dbfs < -60
                ? .silentExpectedOutput
                : nil
        }
    }

    public func action(
        for signal: HealthSignal,
        transcript: String?
    ) -> AudioHealthAction {
        guard failure(for: signal) != nil else {
            return .continueCharacterizedAudio
        }
        return isValidChineseTranscript(transcript)
            ? .switchToStableVoice
            : .handleTranslationFailure
    }

    public func action(
        for signal: HealthSignal,
        hasTranscript: Bool
    ) -> AudioHealthAction {
        guard failure(for: signal) != nil else {
            return .continueCharacterizedAudio
        }
        return hasTranscript ? .switchToStableVoice : .handleTranslationFailure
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
