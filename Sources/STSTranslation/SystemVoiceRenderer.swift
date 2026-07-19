@preconcurrency import AVFoundation
import Foundation
import STSAudio

public enum SystemVoiceRendererError: Error, Equatable, LocalizedError, Sendable {
    case validChineseTranscriptRequired
    case stableVoiceUnavailable(String)
    case invalidSynthesizedAudio
    case synthesisFailed(String)

    public var errorDescription: String? {
        switch self {
        case .validChineseTranscriptRequired:
            "A nonempty Chinese output transcript is required for stable voice."
        case .stableVoiceUnavailable(let identifier):
            "The configured stable system voice is unavailable: \(identifier)"
        case .invalidSynthesizedAudio:
            "The system voice produced invalid audio."
        case .synthesisFailed(let message):
            "System voice synthesis failed: \(message)"
        }
    }
}

struct SpeechSynthesisRequest: Equatable, Sendable {
    let text: String
    let voiceIdentifier: String
}

protocol SystemSpeechSynthesisBackend: Sendable {
    func synthesize(_ request: SpeechSynthesisRequest) async throws -> AudioSamples
}

public struct SystemVoiceRenderer: Sendable {
    public static let stableVoiceIdentifier = "com.apple.voice.compact.zh-CN.Tingting"
    public static let cacheVoiceMode = VoiceCacheMode.stableSystem(
        identifier: stableVoiceIdentifier
    )

    private let backend: any SystemSpeechSynthesisBackend
    private let resampler: AudioResampler

    public init() {
        self.init(backend: AVSpeechSystemBackend())
    }

    init(
        backend: any SystemSpeechSynthesisBackend,
        resampler: AudioResampler = AudioResampler()
    ) {
        self.backend = backend
        self.resampler = resampler
    }

    public func render(
        outputTranscription: TranscriptionState
    ) async throws -> AudioSamples {
        let transcript: String
        switch outputTranscription {
        case .unavailable:
            throw SystemVoiceRendererError.validChineseTranscriptRequired
        case .partial(let value), .final(let value):
            transcript = value
        }
        guard isValidChineseTranscript(transcript) else {
            throw SystemVoiceRendererError.validChineseTranscriptRequired
        }
        let synthesized = try await backend.synthesize(SpeechSynthesisRequest(
            text: transcript,
            voiceIdentifier: Self.stableVoiceIdentifier
        ))
        return try resampler.convert(
            synthesized,
            sampleRate: 48_000,
            channelCount: 2
        )
    }
}

private struct AVSpeechSystemBackend: SystemSpeechSynthesisBackend {
    func synthesize(_ request: SpeechSynthesisRequest) async throws -> AudioSamples {
        let session = AVSpeechSynthesisSession()
        return try await withTaskCancellationHandler {
            try await session.synthesize(request)
        } onCancel: {
            session.cancel()
        }
    }
}

private final class AVSpeechSynthesisSession: @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<AudioSamples, any Error>?
        var format: SpeechAudioFormat?
        var samples = [Float]()
        var cancelled = false
        var completed = false
    }

    private let lock = NSLock()
    private lazy var synthesizer = AVSpeechSynthesizer()
    private var state = State()

    func synthesize(_ request: SpeechSynthesisRequest) async throws -> AudioSamples {
        return try await withCheckedThrowingContinuation { continuation in
            let shouldStart = lock.withLock {
                guard !state.cancelled else { return false }
                state.continuation = continuation
                return true
            }
            guard shouldStart else {
                continuation.resume(throwing: CancellationError())
                return
            }
            Task { @MainActor [self] in
                guard lock.withLock({ !state.completed }) else { return }
                guard let voice = AVSpeechSynthesisVoice(
                    identifier: request.voiceIdentifier
                ) else {
                    finish(.failure(SystemVoiceRendererError.stableVoiceUnavailable(
                        request.voiceIdentifier
                    )))
                    return
                }
                let utterance = AVSpeechUtterance(string: request.text)
                utterance.voice = voice
                synthesizer.write(utterance) { [weak self] buffer in
                    self?.receive(buffer)
                }
            }
        }
    }

    func cancel() {
        finish(.failure(CancellationError()))
        Task { @MainActor [self] in
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    private func receive(_ buffer: AVAudioBuffer) {
        guard let pcm = buffer as? AVAudioPCMBuffer else {
            finish(.failure(SystemVoiceRendererError.invalidSynthesizedAudio))
            return
        }
        guard pcm.frameLength > 0 else {
            let captured = lock.withLock { (state.format, state.samples) }
            do {
                guard let format = captured.0, !captured.1.isEmpty else {
                    throw SystemVoiceRendererError.invalidSynthesizedAudio
                }
                finish(.success(try normalizedAudio(
                    samples: captured.1,
                    format: format
                )))
            } catch {
                finish(.failure(error))
            }
            return
        }

        do {
            let format = try SpeechAudioFormat(pcm.format)
            let samples = try interleavedFloatSamples(from: pcm, format: format)
            let accepted = lock.withLock {
                guard !state.completed, !state.cancelled else { return false }
                if let existing = state.format, existing != format {
                    return false
                }
                state.format = format
                state.samples.append(contentsOf: samples)
                return true
            }
            guard accepted else {
                finish(.failure(SystemVoiceRendererError.invalidSynthesizedAudio))
                return
            }
        } catch {
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<AudioSamples, any Error>) {
        let continuation: CheckedContinuation<AudioSamples, any Error>? = lock.withLock {
            guard !state.completed else { return nil }
            state.completed = true
            if case .failure(let error) = result, error is CancellationError {
                state.cancelled = true
            }
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        continuation?.resume(with: result)
    }
}

private struct SpeechAudioFormat: Equatable, Sendable {
    let sampleRate: Int
    let channelCount: Int
    let commonFormat: AVAudioCommonFormat
    let isInterleaved: Bool

    init(_ format: AVAudioFormat) throws {
        let roundedRate = format.sampleRate.rounded()
        guard format.sampleRate.isFinite,
              format.sampleRate > 0,
              abs(format.sampleRate - roundedRate) < 0.001,
              (1...2).contains(Int(format.channelCount))
        else {
            throw SystemVoiceRendererError.invalidSynthesizedAudio
        }
        sampleRate = Int(roundedRate)
        channelCount = Int(format.channelCount)
        commonFormat = format.commonFormat
        isInterleaved = format.isInterleaved
    }
}

private func interleavedFloatSamples(
    from buffer: AVAudioPCMBuffer,
    format: SpeechAudioFormat
) throws -> [Float] {
    let frameCount = Int(buffer.frameLength)
    let sampleCount = frameCount * format.channelCount
    var result = [Float]()
    result.reserveCapacity(sampleCount)

    switch format.commonFormat {
    case .pcmFormatFloat32:
        guard let channels = buffer.floatChannelData else {
            throw SystemVoiceRendererError.invalidSynthesizedAudio
        }
        appendSamples(
            to: &result,
            channels: channels,
            frameCount: frameCount,
            channelCount: format.channelCount,
            isInterleaved: format.isInterleaved,
            transform: { $0 }
        )
    case .pcmFormatInt16:
        guard let channels = buffer.int16ChannelData else {
            throw SystemVoiceRendererError.invalidSynthesizedAudio
        }
        appendSamples(
            to: &result,
            channels: channels,
            frameCount: frameCount,
            channelCount: format.channelCount,
            isInterleaved: format.isInterleaved,
            transform: { Float($0) / Float(Int16.max) }
        )
    case .pcmFormatInt32:
        guard let channels = buffer.int32ChannelData else {
            throw SystemVoiceRendererError.invalidSynthesizedAudio
        }
        appendSamples(
            to: &result,
            channels: channels,
            frameCount: frameCount,
            channelCount: format.channelCount,
            isInterleaved: format.isInterleaved,
            transform: { Float($0) / Float(Int32.max) }
        )
    default:
        throw SystemVoiceRendererError.invalidSynthesizedAudio
    }
    guard result.count == sampleCount, result.allSatisfy(\.isFinite) else {
        throw SystemVoiceRendererError.invalidSynthesizedAudio
    }
    return result
}

private func appendSamples<T>(
    to result: inout [Float],
    channels: UnsafePointer<UnsafeMutablePointer<T>>,
    frameCount: Int,
    channelCount: Int,
    isInterleaved: Bool,
    transform: (T) -> Float
) {
    for frame in 0..<frameCount {
        for channel in 0..<channelCount {
            let value = isInterleaved
                ? channels[0][frame * channelCount + channel]
                : channels[channel][frame]
            result.append(transform(value))
        }
    }
}

private func normalizedAudio(
    samples: [Float],
    format: SpeechAudioFormat
) throws -> AudioSamples {
    if AudioSamples.supportedSampleRates.contains(format.sampleRate) {
        let native = try AudioSamples(
            samples: samples,
            sampleRate: format.sampleRate,
            channelCount: format.channelCount
        )
        return try AudioResampler().convert(native, sampleRate: 24_000, channelCount: 1)
    }
    return try convertNativeSpeechTo24KMono(samples: samples, format: format)
}

private func convertNativeSpeechTo24KMono(
    samples: [Float],
    format: SpeechAudioFormat
) throws -> AudioSamples {
    guard let inputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(format.sampleRate),
        channels: AVAudioChannelCount(format.channelCount),
        interleaved: false
    ), let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 24_000,
        channels: 1,
        interleaved: false
    ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
        throw SystemVoiceRendererError.invalidSynthesizedAudio
    }
    let frameCount = samples.count / format.channelCount
    guard let inputBuffer = AVAudioPCMBuffer(
        pcmFormat: inputFormat,
        frameCapacity: AVAudioFrameCount(frameCount)
    ), let inputChannels = inputBuffer.floatChannelData else {
        throw SystemVoiceRendererError.invalidSynthesizedAudio
    }
    inputBuffer.frameLength = AVAudioFrameCount(frameCount)
    for frame in 0..<frameCount {
        for channel in 0..<format.channelCount {
            inputChannels[channel][frame] = samples[frame * format.channelCount + channel]
        }
    }

    let expectedFrames = max(
        1,
        Int((Double(frameCount) * 24_000 / Double(format.sampleRate)).rounded())
    )
    guard let outputBuffer = AVAudioPCMBuffer(
        pcmFormat: outputFormat,
        frameCapacity: AVAudioFrameCount(expectedFrames + 512)
    ) else {
        throw SystemVoiceRendererError.invalidSynthesizedAudio
    }
    let inputBox = SpeechConverterInputBox(buffer: inputBuffer)
    var output = [Float]()
    output.reserveCapacity(expectedFrames)
    var stalls = 0
    while output.count < expectedFrames {
        outputBuffer.frameLength = 0
        var error: NSError?
        let status = converter.convert(to: outputBuffer, error: &error) { _, status in
            inputBox.next(status: status)
        }
        guard status != .error, error == nil, let channel = outputBuffer.floatChannelData?[0] else {
            throw SystemVoiceRendererError.synthesisFailed(
                error?.localizedDescription ?? "audio conversion failed"
            )
        }
        let produced = Int(outputBuffer.frameLength)
        if produced == 0 {
            stalls += 1
        } else {
            output.append(contentsOf: UnsafeBufferPointer(
                start: channel,
                count: min(produced, expectedFrames - output.count)
            ))
            stalls = 0
        }
        if status == .endOfStream { break }
        guard stalls <= 8 else {
            throw SystemVoiceRendererError.invalidSynthesizedAudio
        }
    }
    guard output.count == expectedFrames, output.allSatisfy(\.isFinite) else {
        throw SystemVoiceRendererError.invalidSynthesizedAudio
    }
    return try AudioSamples(samples: output, sampleRate: 24_000, channelCount: 1)
}

private final class SpeechConverterInputBox: @unchecked Sendable {
    private let lock = NSLock()
    private let buffer: AVAudioPCMBuffer
    private var supplied = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func next(
        status: UnsafeMutablePointer<AVAudioConverterInputStatus>
    ) -> AVAudioBuffer? {
        lock.withLock {
            guard !supplied else {
                status.pointee = .endOfStream
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
    }
}
