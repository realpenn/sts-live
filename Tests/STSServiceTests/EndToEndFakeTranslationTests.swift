import Foundation
import STSAudio
import STSMedia
import STSProtocol
@testable import STSService
import Testing

@Suite("EndToEndFakeTranslationTests")
struct EndToEndFakeTranslationTests {
    @Test
    func seekCancelsEveryOldGenerationStage() async throws {
        let streams = ControlledDecodeStreams()
        let recorder = PipelineRecorder()
        let renderer = ControlledRenderer(blockedGenerationID: 1)
        let pipeline = AudioPipeline(
            dependencies: dependencies(
                streams: streams,
                recorder: recorder,
                renderer: renderer
            ),
            queueCapacity: 2
        )

        try await pipeline.start(open(generationID: 1, mediaTime: 0))
        await streams.waitUntilOpened(generationID: 1)
        streams.yield(block(generationID: 1, range: 0..<1), generationID: 1)
        await renderer.waitUntilBlockedRenderStarts()

        try await pipeline.seek(.init(mediaTime: 300, generationID: 2))
        await streams.waitUntilOpened(generationID: 2)
        streams.yield(block(generationID: 2, range: 300..<301), generationID: 2)
        streams.finish(generationID: 2)
        await recorder.waitForPlayedCount(1)

        await renderer.releaseBlockedRender()
        await renderer.waitUntilBlockedRenderReturns()

        #expect(await recorder.playedGenerations == [2])
        #expect(await recorder.cachedGenerations == [2])
        #expect(await recorder.cancelledGenerations == [1])
        await pipeline.stop()
    }

    @Test
    func cacheHitSkipsEveryDecodedBlockInShardAndPlaysOnce() async throws {
        let streams = ControlledDecodeStreams()
        let recorder = PipelineRecorder()
        await recorder.setCacheHit(block(generationID: 7, range: 12..<20))
        let pipeline = AudioPipeline(
            dependencies: dependencies(
                streams: streams,
                recorder: recorder,
                renderer: ControlledRenderer()
            )
        )

        try await pipeline.start(open(generationID: 7, mediaTime: 12))
        var events = pipeline.events.makeAsyncIterator()
        await streams.waitUntilOpened(generationID: 7)
        streams.yield(block(generationID: 7, range: 12..<12.1), generationID: 7)
        streams.yield(block(generationID: 7, range: 12.1..<12.2), generationID: 7)
        streams.yield(block(generationID: 7, range: 12.2..<12.3), generationID: 7)
        streams.finish(generationID: 7)
        while let event = await events.next() {
            if event == .finished(generationID: 7) { break }
        }

        #expect(await recorder.renderCount == 0)
        #expect(await recorder.cacheWriteCount == 0)
        #expect(await recorder.playedGenerations == [7])
        await pipeline.stop()
    }

    @Test
    func decodedQueueNeverExceedsConfiguredCapacity() async throws {
        let streams = ControlledDecodeStreams()
        let recorder = PipelineRecorder()
        let pipeline = AudioPipeline(
            dependencies: dependencies(
                streams: streams,
                recorder: recorder,
                renderer: ControlledRenderer()
            ),
            queueCapacity: 2
        )

        try await pipeline.start(open(generationID: 9, mediaTime: 0))
        await streams.waitUntilOpened(generationID: 9)
        for index in 0..<8 {
            streams.yield(
                block(
                    generationID: 9,
                    range: Double(index)..<Double(index + 1)
                ),
                generationID: 9
            )
        }
        streams.finish(generationID: 9)
        await recorder.waitForPlayedCount(8)

        let statistics = await pipeline.statistics()
        #expect(statistics.maximumDecodedQueueDepth <= 2)
        #expect(statistics.maximumDecodedQueueDepth > 0)
        await pipeline.stop()
    }

    @Test
    func directProducerWaitsWhenDecodedQueueReachesCapacity() async throws {
        let probe = DirectProducerProbe(blockCount: 8)
        let recorder = PipelineRecorder()
        let renderer = ControlledRenderer(blockedGenerationID: 11)
        let pipeline = AudioPipeline(
            dependencies: AudioPipelineDependencies(
                produce: { request, consume in
                    await probe.run(request: request, consume: consume)
                },
                readCached: { _, generationID in
                    await recorder.readCache(generationID: generationID)
                },
                render: { decoded, shardIndex in
                    await recorder.recordRender()
                    return try await renderer.render(
                        decoded,
                        shardIndex: shardIndex
                    )
                },
                writeCached: { _, rendered in
                    await recorder.recordCached(rendered)
                },
                play: { rendered in
                    await recorder.recordPlayed(rendered)
                },
                cancelGeneration: { generationID in
                    await recorder.recordCancelled(generationID)
                },
                setDubbingMode: { mode in
                    await recorder.recordMode(mode)
                }
            ),
            queueCapacity: 2
        )

        try await pipeline.start(open(generationID: 11, mediaTime: 0))
        await renderer.waitUntilBlockedRenderStarts()
        await probe.waitForAttemptCount(4)

        #expect(await probe.acceptedCount == 3)
        #expect(await pipeline.statistics().maximumDecodedQueueDepth == 2)

        await pipeline.stop()
        await probe.waitUntilFinished()
        await renderer.releaseBlockedRender()
    }

    @Test
    func defaultQueueBudgetTracksTargetPlusTwoSeconds() {
        let container = DependencyContainer(
            pipelineDependencies: dependencies(
                streams: ControlledDecodeStreams(),
                recorder: PipelineRecorder(),
                renderer: ControlledRenderer()
            ),
            targetBufferSeconds: 12
        )

        #expect(container.queueCapacity == 140)
    }

    private func dependencies(
        streams: ControlledDecodeStreams,
        recorder: PipelineRecorder,
        renderer: ControlledRenderer
    ) -> AudioPipelineDependencies {
        AudioPipelineDependencies(
            decode: { request in
                streams.stream(generationID: request.generationID)
            },
            readCached: { _, generationID in
                await recorder.readCache(generationID: generationID)
            },
            render: { decoded, shardIndex in
                await recorder.recordRender()
                return try await renderer.render(decoded, shardIndex: shardIndex)
            },
            writeCached: { _, rendered in
                await recorder.recordCached(rendered)
            },
            play: { rendered in
                await recorder.recordPlayed(rendered)
            },
            cancelGeneration: { generationID in
                await recorder.recordCancelled(generationID)
            },
            setDubbingMode: { mode in
                await recorder.recordMode(mode)
            }
        )
    }
}

private actor DirectProducerProbe {
    private let blockCount: Int
    private var attempts = 0
    private(set) var acceptedCount = 0
    private var attemptWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var isFinished = false

    init(blockCount: Int) {
        self.blockCount = blockCount
    }

    func run(
        request: SessionOpen,
        consume: @escaping @Sendable (PCMBlock) async -> Bool
    ) async {
        for index in 0..<blockCount {
            attempts += 1
            resumeAttemptWaiters()
            let accepted = await consume(block(
                generationID: request.generationID,
                range: Double(index)..<Double(index + 1)
            ))
            guard accepted else { break }
            acceptedCount += 1
        }
        isFinished = true
        let waiters = finishWaiters
        finishWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitForAttemptCount(_ count: Int) async {
        guard attempts < count else { return }
        await withCheckedContinuation { continuation in
            attemptWaiters.append((count, continuation))
        }
    }

    func waitUntilFinished() async {
        guard !isFinished else { return }
        await withCheckedContinuation { finishWaiters.append($0) }
    }

    private func resumeAttemptWaiters() {
        var pending: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in attemptWaiters {
            if attempts >= waiter.0 {
                waiter.1.resume()
            } else {
                pending.append(waiter)
            }
        }
        attemptWaiters = pending
    }
}

func open(generationID: UInt64, mediaTime: Double) -> SessionOpen {
    SessionOpen(
        filePath: "/tmp/movie.mkv",
        trackID: 1,
        mediaTime: mediaTime,
        targetLanguage: .simplifiedChinese,
        generationID: generationID
    )
}

func block(generationID: UInt64, range: Range<Double>) -> PCMBlock {
    PCMBlock(
        samples: [0, 0],
        range: range,
        generationID: generationID
    )
}

final class ControlledDecodeStreams: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [
        UInt64: AsyncThrowingStream<PCMBlock, Error>.Continuation
    ] = [:]
    private var openWaiters: [
        UInt64: [CheckedContinuation<Void, Never>]
    ] = [:]

    func stream(generationID: UInt64) -> AsyncThrowingStream<PCMBlock, Error> {
        let pair = AsyncThrowingStream.makeStream(of: PCMBlock.self)
        let waiters = lock.withLock {
            continuations[generationID] = pair.continuation
            return openWaiters.removeValue(forKey: generationID) ?? []
        }
        waiters.forEach { $0.resume() }
        return pair.stream
    }

    func waitUntilOpened(generationID: UInt64) async {
        if lock.withLock({ continuations[generationID] != nil }) {
            return
        }
        await withCheckedContinuation { continuation in
            let shouldResume = lock.withLock {
                if continuations[generationID] != nil {
                    return true
                }
                openWaiters[generationID, default: []].append(continuation)
                return false
            }
            if shouldResume { continuation.resume() }
        }
    }

    func yield(_ block: PCMBlock, generationID: UInt64) {
        lock.withLock { continuations[generationID] }?.yield(block)
    }

    func finish(generationID: UInt64) {
        lock.withLock { continuations[generationID] }?.finish()
    }

    func fail(generationID: UInt64) {
        lock.withLock { continuations[generationID] }?.finish(
            throwing: FakePipelineFailure()
        )
    }
}

private struct FakePipelineFailure: Error {}

actor ControlledRenderer {
    private let blockedGenerationID: UInt64?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var returnWaiters: [CheckedContinuation<Void, Never>] = []
    private var blockedStarted = false
    private var blockedReturned = false

    init(blockedGenerationID: UInt64? = nil) {
        self.blockedGenerationID = blockedGenerationID
    }

    func render(
        _ decoded: PCMBlock,
        shardIndex: Int
    ) async throws -> AudioPipelineRenderResult {
        if decoded.generationID == blockedGenerationID {
            blockedStarted = true
            let waiters = startWaiters
            startWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
            blockedReturned = true
            let completedWaiters = returnWaiters
            returnWaiters.removeAll()
            completedWaiters.forEach { $0.resume() }
        }
        return AudioPipelineRenderResult(
            block: decoded,
            chineseCoverageEnd: decoded.range.upperBound,
            bedCoverageEnd: decoded.range.upperBound,
            isDialogueGap: decoded.range.lowerBound >= 14
        )
    }

    func waitUntilBlockedRenderStarts() async {
        guard !blockedStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseBlockedRender() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    func waitUntilBlockedRenderReturns() async {
        guard !blockedReturned else { return }
        await withCheckedContinuation { returnWaiters.append($0) }
    }
}

actor PipelineRecorder {
    private(set) var playedGenerations: [UInt64] = []
    private(set) var cachedGenerations: [UInt64] = []
    private(set) var cancelledGenerations: [UInt64] = []
    private(set) var modes: [DubbingMode] = []
    private(set) var renderCount = 0
    private(set) var cacheWriteCount = 0
    private var cacheHit: PCMBlock?
    private var playedWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func setCacheHit(_ block: PCMBlock) {
        cacheHit = block
    }

    func readCache(generationID: UInt64) -> PCMBlock? {
        guard let cacheHit else { return nil }
        return PCMBlock(
            samples: cacheHit.samples,
            range: cacheHit.range,
            generationID: generationID
        )
    }

    func recordRender() {
        renderCount += 1
    }

    func recordCached(_ block: PCMBlock) {
        cacheWriteCount += 1
        cachedGenerations.append(block.generationID)
    }

    func recordPlayed(_ block: PCMBlock) {
        playedGenerations.append(block.generationID)
        let ready = playedWaiters.filter { playedGenerations.count >= $0.0 }
        playedWaiters.removeAll { playedGenerations.count >= $0.0 }
        ready.forEach { $0.1.resume() }
    }

    func recordCancelled(_ generationID: UInt64) {
        cancelledGenerations.append(generationID)
    }

    func recordMode(_ mode: DubbingMode) {
        modes.append(mode)
    }

    func waitForPlayedCount(_ count: Int) async {
        guard playedGenerations.count < count else { return }
        await withCheckedContinuation { playedWaiters.append((count, $0)) }
    }
}
