import Foundation
import STSAudio
@testable import STSTranslation
import Testing

@Suite struct SystemVoiceRendererTests {
    @Test func fixedVoiceIdentifierMapsToStableCacheMode() {
        #expect(!SystemVoiceRenderer.stableVoiceIdentifier.isEmpty)
        #expect(SystemVoiceRenderer.cacheVoiceMode == .stableSystem(
            identifier: SystemVoiceRenderer.stableVoiceIdentifier
        ))
    }

    @Test func twentyTwoKMonoMultipleBuffersDrainAtLegalEOSAndConvertTo48KStereo() throws {
        let collector = SpeechAudioCollector()
        let source = sineSamples(frameCount: 11_916, sampleRate: 22_050)

        #expect(collector.receive(.audio(SpeechAudioChunk(
            samples: Array(source[..<6_000]),
            sampleRate: 22_050,
            channelCount: 1
        ))) == nil)
        #expect(collector.receive(.audio(SpeechAudioChunk(
            samples: Array(source[6_000...]),
            sampleRate: 22_050,
            channelCount: 1
        ))) == nil)
        let native = try #require(collector.receive(.completed)).get()
        #expect((12_969...12_970).contains(native.frameCount))
        #expect(native.sampleRate == 24_000)
        #expect(native.channelCount == 1)
        #expect(native.samples.allSatisfy { $0.isFinite })

        let output = try AudioResampler().convert(
            native,
            sampleRate: 48_000,
            channelCount: 2
        )
        #expect(output.sampleRate == 48_000)
        #expect(output.channelCount == 2)
        #expect(output.samples.count.isMultiple(of: 2))
        #expect(output.samples.allSatisfy { $0.isFinite })
    }

    @Test func duplicateCompletionIsIgnoredAfterExactlyOneResult() throws {
        let collector = SpeechAudioCollector()
        _ = collector.receive(.audio(SpeechAudioChunk(
            samples: sineSamples(frameCount: 2_205, sampleRate: 22_050),
            sampleRate: 22_050,
            channelCount: 1
        )))

        #expect(collector.receive(.completed) != nil)
        #expect(collector.receive(.completed) == nil)
    }

    @Test func emptyOutputAndFormatMismatchFailExactlyOnce() {
        let empty = SpeechAudioCollector()
        #expect(empty.receive(.completed) == .failure(.invalidSynthesizedAudio))
        #expect(empty.receive(.completed) == nil)

        let mismatch = SpeechAudioCollector()
        _ = mismatch.receive(.audio(SpeechAudioChunk(
            samples: [0.1, 0.2], sampleRate: 22_050, channelCount: 1
        )))
        #expect(mismatch.receive(.audio(SpeechAudioChunk(
            samples: [0.1, 0.2], sampleRate: 24_000, channelCount: 1
        ))) == .failure(.invalidSynthesizedAudio))
        #expect(mismatch.receive(.completed) == nil)
    }

    @Test func timeoutStopsNoCallbackDriverWithoutSleeping() async {
        let driver = ScriptedSpeechDriver()
        let scheduler = ManualSpeechTimeoutScheduler()
        let session = SpeechSynthesisSession(
            driver: driver,
            timeoutScheduler: scheduler,
            timeout: .seconds(5)
        )
        let task = Task {
            try await session.synthesize(SpeechSynthesisRequest(
                text: "你好",
                voiceIdentifier: SystemVoiceRenderer.stableVoiceIdentifier
            ))
        }
        await driver.waitUntilStarted()

        scheduler.fire()

        await #expect(throws: SystemVoiceRendererError.synthesisTimedOut) {
            try await task.value
        }
        #expect(await driver.stopCount == 1)
    }

    @Test func cancellationStopsDriverAndCompletesExactlyOnce() async {
        let driver = ScriptedSpeechDriver()
        let scheduler = ManualSpeechTimeoutScheduler()
        let session = SpeechSynthesisSession(
            driver: driver,
            timeoutScheduler: scheduler,
            timeout: .seconds(5)
        )
        let task = Task {
            try await session.synthesize(SpeechSynthesisRequest(
                text: "你好",
                voiceIdentifier: SystemVoiceRenderer.stableVoiceIdentifier
            ))
        }
        await driver.waitUntilStarted()

        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await driver.stopCount == 1)
        scheduler.fire()
        #expect(await driver.stopCount == 1)
    }

    @Test func synchronousTimeoutPreventsDriverStart() async {
        let driver = ScriptedSpeechDriver()
        let session = SpeechSynthesisSession(
            driver: driver,
            timeoutScheduler: ImmediateSpeechTimeoutScheduler(),
            timeout: .zero
        )

        await #expect(throws: SystemVoiceRendererError.synthesisTimedOut) {
            try await session.synthesize(request())
        }
        #expect(await driver.startCount == 0)
        #expect(await driver.stopCount == 0)
    }

    @Test func cancellationBeforeLaunchAuthorizationDoesNotStartOrStopDriver() async {
        let driver = ScriptedSpeechDriver()
        let scheduler = ScheduleBarrierSpeechTimeoutScheduler()
        let session = SpeechSynthesisSession(
            driver: driver,
            timeoutScheduler: scheduler,
            timeout: .seconds(5)
        )
        let task = Task { try await session.synthesize(request()) }
        defer { scheduler.releaseSchedule() }
        await scheduler.waitUntilScheduled()
        task.cancel()
        scheduler.releaseSchedule()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await driver.startCount == 0)
        #expect(await driver.stopCount == 0)
    }

    @Test func cancellationAtStartBarrierStopsOnlyAfterStartReturns() async {
        let driver = BarrierSpeechDriver()
        let scheduler = ManualSpeechTimeoutScheduler()
        let completion = CompletionProbe()
        let session = SpeechSynthesisSession(
            driver: driver,
            timeoutScheduler: scheduler,
            timeout: .seconds(5)
        )
        let task = Task { try await session.synthesize(request()) }
        let observer = Task {
            _ = try? await task.value
            await completion.markCompleted()
        }
        await driver.waitUntilStartEntered()

        task.cancel()
        await completion.waitForCompletion()
        #expect(await driver.stopCount == 0)
        await driver.releaseStart()
        await driver.waitUntilStopped()

        await #expect(throws: CancellationError.self) { try await task.value }
        await observer.value
        #expect(await driver.startCount == 1)
        #expect(await driver.stopCount == 1)
        #expect(await !driver.stoppedBeforeStartReturned)
        #expect(await driver.startTaskWasCancelled)
    }

    @Test func timeoutAtBlockedStartCompletesCallerBeforeCleanupRelease() async {
        let driver = BarrierSpeechDriver()
        let scheduler = ManualSpeechTimeoutScheduler()
        let completion = CompletionProbe()
        let session = SpeechSynthesisSession(
            driver: driver,
            timeoutScheduler: scheduler,
            timeout: .seconds(5)
        )
        let task = Task { try await session.synthesize(request()) }
        let observer = Task {
            _ = try? await task.value
            await completion.markCompleted()
        }
        await driver.waitUntilStartEntered()

        scheduler.fire()
        await completion.waitForCompletion()
        #expect(await driver.stopCount == 0)
        await driver.releaseStart()
        await driver.waitUntilStopped()

        await #expect(throws: SystemVoiceRendererError.synthesisTimedOut) {
            try await task.value
        }
        await observer.value
        #expect(await driver.stopCount == 1)
        #expect(await !driver.stoppedBeforeStartReturned)
        #expect(await driver.startTaskWasCancelled)
    }

    @Test func rendererAcceptsOnlyFinalChineseTranscript() async throws {
        let backend = RecordingSpeechBackend()
        let renderer = SystemVoiceRenderer(backend: backend)

        await #expect(throws: SystemVoiceRendererError.validChineseTranscriptRequired) {
            try await renderer.render(outputTranscription: .partial("中文"))
        }
        let output = try await renderer.render(outputTranscription: .final("中文"))
        #expect(await backend.requests.count == 1)
        #expect(output.sampleRate == 48_000)
        #expect(output.channelCount == 2)
        #expect(output.samples.allSatisfy { $0.isFinite })
    }

    @Test(arguments: ["zh-CN", "zh_CN"])
    func simplifiedChineseVoiceLanguagesAreAccepted(language: String) {
        #expect(isSimplifiedChineseVoiceLanguage(language))
        #expect(!isSimplifiedChineseVoiceLanguage("en-US"))
        #expect(!isSimplifiedChineseVoiceLanguage("zh-TW"))
    }
}

private actor RecordingSpeechBackend: SystemSpeechSynthesisBackend {
    private(set) var requests = [SpeechSynthesisRequest]()

    func synthesize(_ request: SpeechSynthesisRequest) async throws -> AudioSamples {
        requests.append(request)
        return try AudioSamples(
            samples: sineSamples(frameCount: 2_400, sampleRate: 24_000),
            sampleRate: 24_000,
            channelCount: 1
        )
    }
}

private actor ScriptedSpeechDriver: SpeechSynthesisDriver {
    private var started = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    private(set) var stopCount = 0
    private(set) var startCount = 0

    func start(
        _ request: SpeechSynthesisRequest,
        onEvent: @escaping @Sendable (SpeechSynthesisEvent) -> Void
    ) async throws {
        startCount += 1
        started = true
        let current = waiters
        waiters.removeAll()
        current.forEach { $0.resume() }
    }

    func stop() async {
        stopCount += 1
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor BarrierSpeechDriver: SpeechSynthesisDriver {
    private var entered = false
    private var returned = false
    private var enteredWaiters = [CheckedContinuation<Void, Never>]()
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var stopWaiters = [CheckedContinuation<Void, Never>]()
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var stoppedBeforeStartReturned = false
    private(set) var startTaskWasCancelled = false

    func start(
        _ request: SpeechSynthesisRequest,
        onEvent: @escaping @Sendable (SpeechSynthesisEvent) -> Void
    ) async throws {
        startCount += 1
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { releaseContinuation = $0 }
        startTaskWasCancelled = Task.isCancelled
        returned = true
    }

    func stop() async {
        stopCount += 1
        stoppedBeforeStartReturned = !returned
        let waiters = stopWaiters
        stopWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitUntilStartEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func releaseStart() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    func waitUntilStopped() async {
        if stopCount > 0 { return }
        await withCheckedContinuation { stopWaiters.append($0) }
    }
}

private actor CompletionProbe {
    private var completed = false
    private var waiters = [CheckedContinuation<Void, Never>]()

    func markCompleted() {
        guard !completed else { return }
        completed = true
        let current = waiters
        waiters.removeAll()
        current.forEach { $0.resume() }
    }

    func waitForCompletion() async {
        if completed { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private final class ScheduleBarrierSpeechTimeoutScheduler: SpeechTimeoutScheduling, @unchecked Sendable {
    private let condition = NSCondition()
    private var action: (@Sendable () -> Void)?
    private var scheduled = false
    private var released = false
    private var scheduledWaiters = [CheckedContinuation<Void, Never>]()

    func schedule(
        after duration: Duration,
        action: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void {
        condition.lock()
        self.action = action
        scheduled = true
        let waiters = scheduledWaiters
        scheduledWaiters.removeAll()
        condition.unlock()
        waiters.forEach { $0.resume() }

        condition.lock()
        while !released {
            condition.wait()
        }
        condition.unlock()

        return { [weak self] in self?.cancel() }
    }

    func waitUntilScheduled() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if scheduled {
                condition.unlock()
                continuation.resume()
            } else {
                scheduledWaiters.append(continuation)
                condition.unlock()
            }
        }
    }

    func releaseSchedule() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }

    private func cancel() {
        condition.lock()
        action = nil
        condition.unlock()
    }
}

private final class ManualSpeechTimeoutScheduler: SpeechTimeoutScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?

    func schedule(
        after duration: Duration,
        action: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void {
        lock.withLock { self.action = action }
        return { [weak self] in self?.lock.withLock { self?.action = nil } }
    }

    func fire() {
        let current = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { action = nil }
            return action
        }
        current?()
    }
}

private struct ImmediateSpeechTimeoutScheduler: SpeechTimeoutScheduling {
    func schedule(
        after duration: Duration,
        action: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void {
        action()
        return {}
    }
}

private func request() -> SpeechSynthesisRequest {
    SpeechSynthesisRequest(
        text: "你好",
        voiceIdentifier: SystemVoiceRenderer.stableVoiceIdentifier
    )
}

private func sineSamples(frameCount: Int, sampleRate: Int) -> [Float] {
    (0..<frameCount).map {
        Float(sin(2 * .pi * 440 * Double($0) / Double(sampleRate))) * 0.25
    }
}
