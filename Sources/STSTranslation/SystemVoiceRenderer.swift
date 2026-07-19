@preconcurrency import AVFoundation
import Foundation
import STSAudio

public enum SystemVoiceRendererError: Error, Equatable, LocalizedError, Sendable {
    case validChineseTranscriptRequired
    case stableVoiceUnavailable(String)
    case invalidSynthesizedAudio
    case synthesisFailed(String)
    case synthesisTimedOut

    public var errorDescription: String? {
        switch self {
        case .validChineseTranscriptRequired:
            "A final, nonempty Chinese output transcript is required for stable voice."
        case .stableVoiceUnavailable(let identifier):
            "The configured stable system voice is unavailable: \(identifier)"
        case .invalidSynthesizedAudio:
            "The system voice produced invalid audio."
        case .synthesisFailed(let message):
            "System voice synthesis failed: \(message)"
        case .synthesisTimedOut:
            "System voice synthesis timed out."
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
        guard case .final(let transcript) = outputTranscription,
              isValidChineseTranscript(transcript)
        else {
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

struct SpeechAudioChunk: Equatable, Sendable {
    let samples: [Float]
    let sampleRate: Int
    let channelCount: Int
}

enum SpeechSynthesisEvent: Equatable, Sendable {
    case audio(SpeechAudioChunk)
    case completed
    case failed(SystemVoiceRendererError)
}

final class SpeechAudioCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks = [SpeechAudioChunk]()
    private var completed = false

    func receive(
        _ event: SpeechSynthesisEvent
    ) -> Result<AudioSamples, SystemVoiceRendererError>? {
        lock.withLock {
            guard !completed else { return nil }
            switch event {
            case .audio(let chunk):
                guard valid(chunk), chunks.first.map({ sameFormat($0, chunk) }) ?? true else {
                    completed = true
                    return .failure(.invalidSynthesizedAudio)
                }
                chunks.append(chunk)
                return nil
            case .completed:
                completed = true
                guard !chunks.isEmpty else {
                    return .failure(.invalidSynthesizedAudio)
                }
                do {
                    return .success(try NativeSpeechAudioConverter().convert(chunks))
                } catch let error as SystemVoiceRendererError {
                    return .failure(error)
                } catch {
                    return .failure(.synthesisFailed(error.localizedDescription))
                }
            case .failed(let error):
                completed = true
                return .failure(error)
            }
        }
    }

    private func valid(_ chunk: SpeechAudioChunk) -> Bool {
        chunk.sampleRate > 0
            && (1...2).contains(chunk.channelCount)
            && !chunk.samples.isEmpty
            && chunk.samples.count.isMultiple(of: chunk.channelCount)
            && chunk.samples.allSatisfy(\.isFinite)
    }

    private func sameFormat(_ lhs: SpeechAudioChunk, _ rhs: SpeechAudioChunk) -> Bool {
        lhs.sampleRate == rhs.sampleRate && lhs.channelCount == rhs.channelCount
    }
}

struct NativeSpeechAudioConverter: Sendable {
    func convert(_ chunks: [SpeechAudioChunk]) throws -> AudioSamples {
        guard let first = chunks.first,
              chunks.allSatisfy({
                  $0.sampleRate == first.sampleRate
                      && $0.channelCount == first.channelCount
                      && !$0.samples.isEmpty
                      && $0.samples.count.isMultiple(of: $0.channelCount)
                      && $0.samples.allSatisfy(\.isFinite)
              })
        else {
            throw SystemVoiceRendererError.invalidSynthesizedAudio
        }
        let samples = chunks.flatMap(\.samples)
        if AudioSamples.supportedSampleRates.contains(first.sampleRate) {
            let native = try AudioSamples(
                samples: samples,
                sampleRate: first.sampleRate,
                channelCount: first.channelCount
            )
            return try AudioResampler().convert(
                native,
                sampleRate: 24_000,
                channelCount: 1
            )
        }
        return try convertUnsupportedRate(
            samples: samples,
            sampleRate: first.sampleRate,
            channelCount: first.channelCount
        )
    }

    private func convertUnsupportedRate(
        samples: [Float],
        sampleRate: Int,
        channelCount: Int
    ) throws -> AudioSamples {
        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: AVAudioChannelCount(channelCount),
            interleaved: false
        ), let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw SystemVoiceRendererError.invalidSynthesizedAudio
        }
        let frameCount = samples.count / channelCount
        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: inputFormat,
            frameCapacity: AVAudioFrameCount(frameCount)
        ), let inputChannels = inputBuffer.floatChannelData else {
            throw SystemVoiceRendererError.invalidSynthesizedAudio
        }
        inputBuffer.frameLength = AVAudioFrameCount(frameCount)
        for frame in 0..<frameCount {
            for channel in 0..<channelCount {
                inputChannels[channel][frame] = samples[frame * channelCount + channel]
            }
        }

        let idealFrames = Double(frameCount) * 24_000 / Double(sampleRate)
        let minimumFrames = max(1, Int(idealFrames.rounded(.down)))
        let maximumFrames = max(minimumFrames, Int(idealFrames.rounded(.up)))
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: AVAudioFrameCount(maximumFrames + 512)
        ) else {
            throw SystemVoiceRendererError.invalidSynthesizedAudio
        }
        let inputBox = SpeechConverterInputBox(buffer: inputBuffer)
        var output = [Float]()
        output.reserveCapacity(maximumFrames)
        var stalls = 0
        var reachedEndOfStream = false
        while !reachedEndOfStream {
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) {
                _, inputStatus in
                inputBox.next(status: inputStatus)
            }
            guard status != .error, conversionError == nil,
                  let channel = outputBuffer.floatChannelData?[0]
            else {
                throw SystemVoiceRendererError.synthesisFailed(
                    conversionError?.localizedDescription ?? "audio conversion failed"
                )
            }
            let produced = Int(outputBuffer.frameLength)
            if produced == 0 {
                stalls += 1
            } else {
                output.append(contentsOf: UnsafeBufferPointer(
                    start: channel,
                    count: produced
                ))
                stalls = 0
            }
            reachedEndOfStream = status == .endOfStream
            guard stalls <= 8 else {
                throw SystemVoiceRendererError.invalidSynthesizedAudio
            }
        }
        guard (minimumFrames...maximumFrames).contains(output.count),
              output.allSatisfy(\.isFinite)
        else {
            throw SystemVoiceRendererError.invalidSynthesizedAudio
        }
        return try AudioSamples(samples: output, sampleRate: 24_000, channelCount: 1)
    }
}

protocol SpeechSynthesisDriver: Sendable {
    func start(
        _ request: SpeechSynthesisRequest,
        onEvent: @escaping @Sendable (SpeechSynthesisEvent) -> Void
    ) async throws
    func stop() async
}

protocol SpeechTimeoutScheduling: Sendable {
    func schedule(
        after duration: Duration,
        action: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void
}

private struct ContinuousSpeechTimeoutScheduler: SpeechTimeoutScheduling {
    func schedule(
        after duration: Duration,
        action: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void {
        let task = Task {
            do {
                try await ContinuousClock().sleep(for: duration)
                action()
            } catch {}
        }
        return { task.cancel() }
    }
}

final class SpeechSynthesisSession: @unchecked Sendable {
    private enum StartPhase: Equatable {
        case pending
        case authorized
        case returned
    }

    private struct State {
        var continuation: CheckedContinuation<AudioSamples, any Error>?
        var cancelTimeout: (@Sendable () -> Void)?
        var completed = false
        var startPhase = StartPhase.pending
        var launchTask: Task<Void, Never>?
        var stopAfterStart = false
        var stopRequested = false
    }

    private let driver: any SpeechSynthesisDriver
    private let timeoutScheduler: any SpeechTimeoutScheduling
    private let timeout: Duration
    private let collector = SpeechAudioCollector()
    private let lock = NSLock()
    private var state = State()

    init(
        driver: any SpeechSynthesisDriver,
        timeoutScheduler: any SpeechTimeoutScheduling,
        timeout: Duration
    ) {
        self.driver = driver
        self.timeoutScheduler = timeoutScheduler
        self.timeout = timeout
    }

    func synthesize(_ request: SpeechSynthesisRequest) async throws -> AudioSamples {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart = lock.withLock {
                    guard !state.completed else { return false }
                    state.continuation = continuation
                    return true
                }
                guard shouldStart else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let cancelTimeout = timeoutScheduler.schedule(after: timeout) { [weak self] in
                    self?.finish(
                        .failure(SystemVoiceRendererError.synthesisTimedOut),
                        stopDriver: true
                    )
                }
                let cancelImmediately = lock.withLock {
                    if state.completed { return true }
                    state.cancelTimeout = cancelTimeout
                    return false
                }
                if cancelImmediately {
                    cancelTimeout()
                    return
                }

                let launchTask = Task { [weak self] in
                    guard let self else { return }
                    await self.launch(request)
                }
                let cancelLaunchImmediately = lock.withLock {
                    if state.completed { return true }
                    if state.startPhase != .returned {
                        state.launchTask = launchTask
                    }
                    return false
                }
                if cancelLaunchImmediately { launchTask.cancel() }
            }
        } onCancel: {
            finishCancellation()
        }
    }

    private func launch(_ request: SpeechSynthesisRequest) async {
        let authorized = lock.withLock {
            guard !state.completed, state.startPhase == .pending else { return false }
            state.startPhase = .authorized
            return true
        }
        guard authorized else { return }

        do {
            try await driver.start(request) { [weak self] event in
                self?.receive(event)
            }
            startReturned(error: nil)
        } catch let error as SystemVoiceRendererError {
            startReturned(error: error)
        } catch {
            startReturned(error: .synthesisFailed(error.localizedDescription))
        }
    }

    private func receive(_ event: SpeechSynthesisEvent) {
        guard let result = collector.receive(event) else { return }
        finish(
            result.mapError { $0 as any Error },
            stopDriver: result.failure != nil
        )
    }

    private func finishCancellation() {
        finish(.failure(CancellationError()), stopDriver: true)
    }

    private func finish(
        _ result: Result<AudioSamples, any Error>,
        stopDriver: Bool
    ) {
        let continuation: CheckedContinuation<AudioSamples, any Error>?
        let cancelTimeout: (@Sendable () -> Void)?
        let shouldStop: Bool
        let launchTask: Task<Void, Never>?
        (continuation, cancelTimeout, shouldStop, launchTask) = lock.withLock {
            guard !state.completed else { return (nil, nil, false, nil) }
            state.completed = true
            let cancelTimeout = state.cancelTimeout
            state.cancelTimeout = nil
            let launchTask = stopDriver ? state.launchTask : nil
            if stopDriver { state.launchTask = nil }
            if state.startPhase == .authorized {
                state.stopAfterStart = stopDriver
                let continuation = state.continuation
                state.continuation = nil
                return (continuation, cancelTimeout, false, launchTask)
            }
            let shouldStop = stopDriver
                && state.startPhase == .returned
                && !state.stopRequested
            state.stopRequested = state.stopRequested || shouldStop
            let continuation = state.continuation
            state.continuation = nil
            return (continuation, cancelTimeout, shouldStop, launchTask)
        }
        cancelTimeout?()
        launchTask?.cancel()
        resume(continuation, with: result, afterStopping: shouldStop)
    }

    private func startReturned(error: SystemVoiceRendererError?) {
        let continuation: CheckedContinuation<AudioSamples, any Error>?
        let result: Result<AudioSamples, any Error>?
        let cancelTimeout: (@Sendable () -> Void)?
        let shouldStop: Bool
        (continuation, result, cancelTimeout, shouldStop) = lock.withLock {
            guard state.startPhase == .authorized else {
                return (nil, nil, nil, false)
            }
            state.startPhase = .returned
            state.launchTask = nil

            if state.completed {
                let shouldStop = state.stopAfterStart && !state.stopRequested
                state.stopRequested = state.stopRequested || shouldStop
                return (nil, nil, nil, shouldStop)
            }
            guard let error else { return (nil, nil, nil, false) }
            state.completed = true
            let continuation = state.continuation
            state.continuation = nil
            let cancelTimeout = state.cancelTimeout
            state.cancelTimeout = nil
            let shouldStop = !state.stopRequested
            state.stopRequested = true
            return (continuation, .failure(error), cancelTimeout, shouldStop)
        }
        cancelTimeout?()
        if shouldStop, result == nil {
            Task { [driver] in await driver.stop() }
            return
        }
        guard let result else { return }
        resume(continuation, with: result, afterStopping: shouldStop)
    }

    private func resume(
        _ continuation: CheckedContinuation<AudioSamples, any Error>?,
        with result: Result<AudioSamples, any Error>,
        afterStopping shouldStop: Bool
    ) {
        guard let continuation else { return }
        if shouldStop {
            Task { [driver] in
                await driver.stop()
                continuation.resume(with: result)
            }
        } else {
            continuation.resume(with: result)
        }
    }
}

private struct AVSpeechSystemBackend: SystemSpeechSynthesisBackend {
    func synthesize(_ request: SpeechSynthesisRequest) async throws -> AudioSamples {
        let driver = await AVSpeechDriver()
        let session = SpeechSynthesisSession(
            driver: driver,
            timeoutScheduler: ContinuousSpeechTimeoutScheduler(),
            timeout: .seconds(10)
        )
        return try await session.synthesize(request)
    }
}

@MainActor
private final class AVSpeechDriver: SpeechSynthesisDriver, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()

    func start(
        _ request: SpeechSynthesisRequest,
        onEvent: @escaping @Sendable (SpeechSynthesisEvent) -> Void
    ) async throws {
        guard let voice = AVSpeechSynthesisVoice(identifier: request.voiceIdentifier),
              isSimplifiedChineseVoiceLanguage(voice.language)
        else {
            throw SystemVoiceRendererError.stableVoiceUnavailable(request.voiceIdentifier)
        }
        let utterance = AVSpeechUtterance(string: request.text)
        utterance.voice = voice
        synthesizer.write(utterance) { buffer in
            do {
                onEvent(try speechEvent(from: buffer))
            } catch let error as SystemVoiceRendererError {
                onEvent(.failed(error))
            } catch {
                onEvent(.failed(.synthesisFailed(error.localizedDescription)))
            }
        }
    }

    func stop() async {
        synthesizer.stopSpeaking(at: .immediate)
    }
}

func isSimplifiedChineseVoiceLanguage(_ language: String) -> Bool {
    language.replacingOccurrences(of: "_", with: "-")
        .caseInsensitiveCompare("zh-CN") == .orderedSame
}

private func speechEvent(from buffer: AVAudioBuffer) throws -> SpeechSynthesisEvent {
    guard let pcm = buffer as? AVAudioPCMBuffer else {
        throw SystemVoiceRendererError.invalidSynthesizedAudio
    }
    guard pcm.frameLength > 0 else { return .completed }
    let format = try SpeechAudioFormat(pcm.format)
    return .audio(SpeechAudioChunk(
        samples: try interleavedFloatSamples(from: pcm, format: format),
        sampleRate: format.sampleRate,
        channelCount: format.channelCount
    ))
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
    var result = [Float]()
    result.reserveCapacity(frameCount * format.channelCount)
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
    guard result.allSatisfy(\.isFinite) else {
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

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
