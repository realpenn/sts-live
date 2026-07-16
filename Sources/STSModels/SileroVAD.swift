import Foundation
import ONNXRuntimeBridge

private final class SileroVADSessionOwner: @unchecked Sendable {
    let pointer: OpaquePointer

    init(pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        sts_vad_destroy_session(pointer)
    }
}

public enum SileroVADError: Error, Equatable, LocalizedError, Sendable {
    case sessionCreationFailed(String)
    case invalidFrameSampleCount(Int)
    case invalidSampleRate(Int)
    case inferenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .sessionCreationFailed(let message):
            "Could not create Silero VAD session: \(message)"
        case .invalidFrameSampleCount(let count):
            "Silero VAD requires exactly 512 samples per frame, received \(count)"
        case .invalidSampleRate(let sampleRate):
            "Silero VAD requires 16000 Hz audio, received \(sampleRate) Hz"
        case .inferenceFailed(let message):
            "Silero VAD inference failed: \(message)"
        }
    }
}

public actor SileroVAD {
    public static let sampleRate = 16_000
    public static let frameSampleCount = 512
    public static let frameSeconds = Double(frameSampleCount) / Double(sampleRate)

    private static let contextSampleCount = 64
    private static let recurrentStateCount = 256
    private static let errorMessageCapacity = 1_024

    private let session: SileroVADSessionOwner
    private var recurrentState = Array(
        repeating: Float.zero,
        count: SileroVAD.recurrentStateCount
    )
    private var context = Array(
        repeating: Float.zero,
        count: SileroVAD.contextSampleCount
    )
    private var currentGenerationID: UInt64?
    private var lastFrameIndex: Int?
    private var postProcessor: VADPostProcessor

    public init(modelPath: String) throws {
        var errorMessage = Array(
            repeating: CChar.zero,
            count: Self.errorMessageCapacity
        )
        guard let session = modelPath.withCString({ modelPathPointer in
            sts_vad_create_session(
                modelPathPointer,
                &errorMessage,
                errorMessage.count
            )
        }) else {
            throw SileroVADError.sessionCreationFailed(Self.message(from: errorMessage))
        }
        self.session = SileroVADSessionOwner(pointer: session)
        postProcessor = VADPostProcessor(frameSeconds: Self.frameSeconds)
    }

    public func consume(
        samples: [Float],
        frameIndex: Int,
        generationID: UInt64,
        sampleRate: Int = SileroVAD.sampleRate
    ) throws -> [SpeechSegment] {
        let probability = try speechProbability(
            samples: samples,
            frameIndex: frameIndex,
            generationID: generationID,
            sampleRate: sampleRate
        )
        return postProcessor.consume(
            probability: Double(probability),
            frameIndex: frameIndex,
            generationID: generationID
        )
    }

    public func speechProbability(
        samples: [Float],
        frameIndex: Int,
        generationID: UInt64,
        sampleRate: Int = SileroVAD.sampleRate
    ) throws -> Float {
        guard samples.count == Self.frameSampleCount else {
            throw SileroVADError.invalidFrameSampleCount(samples.count)
        }
        guard sampleRate == Self.sampleRate else {
            throw SileroVADError.invalidSampleRate(sampleRate)
        }
        if currentGenerationID != generationID
            || (lastFrameIndex.map { frameIndex <= $0 } ?? false)
        {
            resetInferenceState(generationID: generationID)
        }

        var modelInput = context
        modelInput.append(contentsOf: samples)
        var nextState = Array(
            repeating: Float.zero,
            count: Self.recurrentStateCount
        )
        var probability = Float.zero
        var errorMessage = Array(
            repeating: CChar.zero,
            count: Self.errorMessageCapacity
        )

        let succeeded = modelInput.withUnsafeBufferPointer { inputBuffer in
            recurrentState.withUnsafeBufferPointer { stateBuffer in
                nextState.withUnsafeMutableBufferPointer { nextStateBuffer in
                    sts_vad_run_vad(
                        session.pointer,
                        inputBuffer.baseAddress,
                        inputBuffer.count,
                        stateBuffer.baseAddress,
                        stateBuffer.count,
                        Int64(sampleRate),
                        &probability,
                        nextStateBuffer.baseAddress,
                        nextStateBuffer.count,
                        &errorMessage,
                        errorMessage.count
                    )
                }
            }
        }
        guard succeeded == 1 else {
            throw SileroVADError.inferenceFailed(Self.message(from: errorMessage))
        }

        recurrentState = nextState
        context = Array(samples.suffix(Self.contextSampleCount))
        currentGenerationID = generationID
        lastFrameIndex = frameIndex
        return probability
    }

    public func flush(generationID: UInt64) -> [SpeechSegment] {
        postProcessor.flush(generationID: generationID)
    }

    public func reset(generationID: UInt64? = nil) {
        resetInferenceState(generationID: generationID)
    }

    private func resetInferenceState(generationID: UInt64?) {
        recurrentState = Array(repeating: 0, count: Self.recurrentStateCount)
        context = Array(repeating: 0, count: Self.contextSampleCount)
        currentGenerationID = generationID
        lastFrameIndex = nil
        postProcessor.reset(generationID: generationID)
    }

    private static func message(from buffer: [CChar]) -> String {
        buffer.withUnsafeBufferPointer { pointer in
            guard let baseAddress = pointer.baseAddress else {
                return "unknown ONNX Runtime error"
            }
            let message = String(cString: baseAddress)
            return message.isEmpty ? "unknown ONNX Runtime error" : message
        }
    }
}
