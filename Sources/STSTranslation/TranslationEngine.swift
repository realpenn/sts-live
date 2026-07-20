import Foundation

public protocol TranslationEngine: Sendable {
    func open(_ configuration: TranslationConfiguration) async throws
    func sendAudio(_ chunk: TranslationInput) async throws
    func events() -> AsyncThrowingStream<TranslationEvent, Error>
    func endStream() async throws
    func resume(handle: String) async throws
    func close() async
}

public struct TranslationConfiguration: Equatable, Sendable {
    public let sourceLanguageCode: String
    public let targetLanguageCode: String
    public let generationID: UInt64

    public init(
        sourceLanguageCode: String,
        targetLanguageCode: String,
        generationID: UInt64
    ) {
        self.sourceLanguageCode = sourceLanguageCode
        self.targetLanguageCode = targetLanguageCode
        self.generationID = generationID
    }

    public static func japaneseToSimplifiedChinese(
        generationID: UInt64
    ) -> TranslationConfiguration {
        TranslationConfiguration(
            sourceLanguageCode: "ja",
            targetLanguageCode: "zh-Hans",
            generationID: generationID
        )
    }
}

public struct TranslationInput: Equatable, Sendable {
    public let pcm: Data
    public let sampleRate: Int
    public let channelCount: Int
    public let bitsPerSample: Int
    public let mediaRange: Range<Double>
    public let segmentID: UInt64
    public let generationID: UInt64

    public init(
        pcm: Data,
        sampleRate: Int,
        channelCount: Int,
        bitsPerSample: Int,
        mediaRange: Range<Double>,
        segmentID: UInt64,
        generationID: UInt64
    ) {
        self.pcm = pcm
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitsPerSample = bitsPerSample
        self.mediaRange = mediaRange
        self.segmentID = segmentID
        self.generationID = generationID
    }

    public static func silence(
        milliseconds: Int = 100,
        sampleRate: Int = 16_000,
        mediaRange: Range<Double>,
        segmentID: UInt64,
        generationID: UInt64
    ) -> TranslationInput {
        let byteCount = milliseconds * sampleRate * MemoryLayout<Int16>.size / 1_000
        return TranslationInput(
            pcm: Data(repeating: 0, count: byteCount),
            sampleRate: sampleRate,
            channelCount: 1,
            bitsPerSample: 16,
            mediaRange: mediaRange,
            segmentID: segmentID,
            generationID: generationID
        )
    }
}

public enum TranscriptionState: Equatable, Sendable {
    case unavailable
    case partial(String)
    case final(String)
}

public struct TranslationOutput: Equatable, Sendable {
    public let generationID: UInt64
    public let sourceSegmentID: UInt64
    public let sourceMediaRange: Range<Double>
    public let responseSequence: UInt64
    public let pcm: Data
    public let sampleRate: Int
    public let channelCount: Int
    public let bitsPerSample: Int
    public let inputTranscription: TranscriptionState
    public let outputTranscription: TranscriptionState

    public init(
        generationID: UInt64,
        sourceSegmentID: UInt64,
        sourceMediaRange: Range<Double>,
        responseSequence: UInt64,
        pcm: Data,
        sampleRate: Int = 24_000,
        channelCount: Int = 1,
        bitsPerSample: Int = 16,
        inputTranscription: TranscriptionState,
        outputTranscription: TranscriptionState
    ) {
        self.generationID = generationID
        self.sourceSegmentID = sourceSegmentID
        self.sourceMediaRange = sourceMediaRange
        self.responseSequence = responseSequence
        self.pcm = pcm
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitsPerSample = bitsPerSample
        self.inputTranscription = inputTranscription
        self.outputTranscription = outputTranscription
    }
}

public enum TranslationSessionEvent: Equatable, Sendable {
    case setupComplete
    case resumableHandle(String)
    case goAway(timeLeft: Duration?)
    case recovery(TranslationRecoveryEvent)
    case closed
}

public enum TranslationFault: Equatable, Sendable {
    case disconnected
    case rateLimited
    case invalidOutputPCM(byteCount: Int)
    case protocolViolation
}

public enum TranslationResponseCompletionReason: Equatable, Sendable {
    case normal
    case interrupted
}

public enum TranslationEvent: Equatable, Sendable {
    case session(generationID: UInt64, TranslationSessionEvent)
    case output(TranslationOutput)
    /// A vendor-neutral strict final barrier for one response. Every output for the
    /// response is emitted first; `normal` maps to `turnComplete` or a bounded
    /// client-side end-of-stream quiet period, while `interrupted` maps to an
    /// explicit interruption. `generationComplete` alone is not this barrier
    /// because transcription updates may arrive later.
    case responseCompleted(
        generationID: UInt64,
        responseSequence: UInt64,
        reason: TranslationResponseCompletionReason
    )
    case fault(generationID: UInt64, TranslationFault)

    public var generationID: UInt64 {
        switch self {
        case let .session(generationID, _),
             let .responseCompleted(generationID, _, _),
             let .fault(generationID, _):
            generationID
        case let .output(output):
            output.generationID
        }
    }
}

public enum TranslationEngineError: Error, Equatable, Sendable {
    case invalidConfiguration
    case invalidInputPCM
    case generationMismatch
    case segmentContractViolation
    case notOpen
    case setupRejected
}
