import Foundation
import STSAudio
import STSMedia
import STSProtocol

public struct AudioPipelineRenderResult: Equatable, Sendable {
    public let block: PCMBlock
    public let chineseCoverageEnd: Double
    public let bedCoverageEnd: Double
    public let isDialogueGap: Bool

    public init(
        block: PCMBlock,
        chineseCoverageEnd: Double,
        bedCoverageEnd: Double,
        isDialogueGap: Bool
    ) {
        self.block = block
        self.chineseCoverageEnd = chineseCoverageEnd
        self.bedCoverageEnd = bedCoverageEnd
        self.isDialogueGap = isDialogueGap
    }
}

public struct AudioPipelineCoverage: Equatable, Sendable {
    public let generationID: UInt64
    public let playableStart: Double
    public let chineseEnd: Double
    public let bedEnd: Double
    public let isDialogueGap: Bool

    public var commonEnd: Double { min(chineseEnd, bedEnd) }

    public init(
        generationID: UInt64,
        playableStart: Double,
        chineseEnd: Double,
        bedEnd: Double,
        isDialogueGap: Bool
    ) {
        self.generationID = generationID
        self.playableStart = playableStart
        self.chineseEnd = chineseEnd
        self.bedEnd = bedEnd
        self.isDialogueGap = isDialogueGap
    }
}

public enum AudioPipelineEvent: Equatable, Sendable {
    case coverage(AudioPipelineCoverage)
    case failure(generationID: UInt64, StableError)
    case finished(generationID: UInt64)
}

public struct AudioPipelineStatistics: Equatable, Sendable {
    public let maximumDecodedQueueDepth: Int

    public init(maximumDecodedQueueDepth: Int) {
        self.maximumDecodedQueueDepth = maximumDecodedQueueDepth
    }
}

public struct AudioPipelineDependencies: Sendable {
    public typealias Decode = @Sendable (
        SessionOpen
    ) -> AsyncThrowingStream<PCMBlock, Error>
    public typealias Produce = @Sendable (
        _ request: SessionOpen,
        _ consume: @escaping @Sendable (PCMBlock) async -> Bool
    ) async throws -> Void
    public typealias ReadCached = @Sendable (
        _ shardIndex: Int,
        _ generationID: UInt64
    ) async throws -> PCMBlock?
    public typealias Render = @Sendable (
        _ decoded: PCMBlock,
        _ shardIndex: Int
    ) async throws -> AudioPipelineRenderResult?
    public typealias FinishRendering = @Sendable (
        _ generationID: UInt64
    ) async throws -> [AudioPipelineRenderResult]
    public typealias WriteCached = @Sendable (
        _ shardIndex: Int,
        _ rendered: PCMBlock
    ) async throws -> Void
    public typealias Play = @Sendable (PCMBlock) async throws -> Void
    public typealias CancelGeneration = @Sendable (UInt64) async -> Void
    public typealias SetDubbingMode = @Sendable (DubbingMode) async -> Void
    public typealias OutputControl = @Sendable () async throws -> Void

    let decode: Decode?
    let produce: Produce?
    let readCached: ReadCached
    let render: Render
    let finishRendering: FinishRendering
    let writeCached: WriteCached
    let play: Play
    let cancelGeneration: CancelGeneration
    let setDubbingMode: SetDubbingMode
    let pauseOutput: OutputControl
    let resumeOutput: OutputControl

    public init(
        decode: Decode? = nil,
        produce: Produce? = nil,
        readCached: @escaping ReadCached,
        render: @escaping Render,
        finishRendering: @escaping FinishRendering = { _ in [] },
        writeCached: @escaping WriteCached,
        play: @escaping Play,
        cancelGeneration: @escaping CancelGeneration,
        setDubbingMode: @escaping SetDubbingMode,
        pauseOutput: @escaping OutputControl = {},
        resumeOutput: @escaping OutputControl = {}
    ) {
        precondition(decode != nil || produce != nil)
        self.decode = decode
        self.produce = produce
        self.readCached = readCached
        self.render = render
        self.finishRendering = finishRendering
        self.writeCached = writeCached
        self.play = play
        self.cancelGeneration = cancelGeneration
        self.setDubbingMode = setDubbingMode
        self.pauseOutput = pauseOutput
        self.resumeOutput = resumeOutput
    }
}

public enum AudioPipelineError: Error, Equatable, Sendable {
    case invalidSession
    case notRunning
    case nonIncreasingGeneration
    case invalidRenderedBlock
}

public actor AudioPipeline {
    public nonisolated let events: AsyncStream<AudioPipelineEvent>

    private struct DecodedWork: Sendable {
        let shardIndex: Int
        let block: PCMBlock
    }

    private struct Run {
        let request: SessionOpen
        let queue: BoundedPipelineQueue<DecodedWork>
        var producer: Task<Void, Never>?
        var consumer: Task<Void, Never>?
    }

    private let dependencies: AudioPipelineDependencies
    private let queueCapacity: Int
    private let continuation: AsyncStream<AudioPipelineEvent>.Continuation
    private var run: Run?
    private var lastRequest: SessionOpen?
    private var maximumDecodedQueueDepth = 0
    private var chineseCoverageEnd = 0.0
    private var bedCoverageEnd = 0.0
    private var servedCachedShardIndexes: Set<Int> = []
    private var knownCacheMissShardIndexes: Set<Int> = []

    public init(
        dependencies: AudioPipelineDependencies,
        queueCapacity: Int = 100
    ) {
        precondition(queueCapacity > 0)
        self.dependencies = dependencies
        self.queueCapacity = queueCapacity
        let pair = AsyncStream.makeStream(of: AudioPipelineEvent.self)
        events = pair.stream
        continuation = pair.continuation
    }

    deinit {
        continuation.finish()
    }

    public func start(_ request: SessionOpen) async throws {
        guard
            request.generationID > 0,
            request.trackID >= 0,
            request.mediaTime.isFinite,
            request.mediaTime >= 0,
            !request.filePath.isEmpty,
            request.targetLanguage == .simplifiedChinese
        else {
            throw AudioPipelineError.invalidSession
        }
        if let current = run?.request.generationID,
           request.generationID <= current
        {
            throw AudioPipelineError.nonIncreasingGeneration
        }

        await cancelActiveRun()
        lastRequest = request
        chineseCoverageEnd = request.mediaTime
        bedCoverageEnd = request.mediaTime
        maximumDecodedQueueDepth = 0
        servedCachedShardIndexes.removeAll(keepingCapacity: true)
        knownCacheMissShardIndexes.removeAll(keepingCapacity: true)
        await dependencies.setDubbingMode(.chinese)

        let queue = BoundedPipelineQueue<DecodedWork>(capacity: queueCapacity)
        run = Run(
            request: request,
            queue: queue,
            producer: nil,
            consumer: nil
        )
        let dependencies = self.dependencies
        let producer = Task { [weak self] in
            do {
                if let produce = dependencies.produce {
                    try await produce(request) { block in
                        guard !Task.isCancelled else { return false }
                        guard block.generationID == request.generationID else {
                            return true
                        }
                        return await queue.send(Self.decodedWork(for: block))
                    }
                } else if let decode = dependencies.decode {
                    for try await block in decode(request) {
                        guard !Task.isCancelled else { break }
                        guard block.generationID == request.generationID else {
                            continue
                        }
                        let enqueued = await queue.send(
                            Self.decodedWork(for: block)
                        )
                        guard enqueued else { break }
                    }
                }
            } catch {
                await self?.recordFailure(
                    generationID: request.generationID,
                    error: .decodeFailed
                )
            }
            await queue.finish()
        }
        let consumer = Task { [weak self] in
            while !Task.isCancelled, let work = await queue.next() {
                await self?.process(work, generationID: request.generationID)
            }
            if !Task.isCancelled {
                await self?.finishRendering(generationID: request.generationID)
            }
            let depth = await queue.maximumObservedDepth()
            await self?.recordQueueDepth(depth, generationID: request.generationID)
            await self?.recordFinished(generationID: request.generationID)
        }
        run?.producer = producer
        run?.consumer = consumer
    }

    private nonisolated static func decodedWork(
        for block: PCMBlock
    ) -> DecodedWork {
        let shardIndex = max(
            0,
            Int(floor(
                block.range.lowerBound / AudioCache.shardDurationSeconds
            ))
        )
        return DecodedWork(shardIndex: shardIndex, block: block)
    }

    public func seek(_ anchor: MediaAnchor) async throws {
        guard let previous = lastRequest else {
            throw AudioPipelineError.notRunning
        }
        guard anchor.generationID > previous.generationID else {
            throw AudioPipelineError.nonIncreasingGeneration
        }
        try await start(SessionOpen(
            filePath: previous.filePath,
            trackID: previous.trackID,
            mediaTime: anchor.mediaTime,
            targetLanguage: previous.targetLanguage,
            generationID: anchor.generationID
        ))
    }

    public func pause() async throws {
        guard run != nil else { throw AudioPipelineError.notRunning }
        try await dependencies.pauseOutput()
    }

    public func resume() async throws {
        guard run != nil else { throw AudioPipelineError.notRunning }
        try await dependencies.resumeOutput()
    }

    public func setDubbingMode(_ mode: DubbingMode) async {
        await dependencies.setDubbingMode(mode)
    }

    public func stop() async {
        await cancelActiveRun()
        lastRequest = nil
    }

    public func statistics() async -> AudioPipelineStatistics {
        if let queue = run?.queue {
            maximumDecodedQueueDepth = max(
                maximumDecodedQueueDepth,
                await queue.maximumObservedDepth()
            )
        }
        return AudioPipelineStatistics(
            maximumDecodedQueueDepth: maximumDecodedQueueDepth
        )
    }

    private func cancelActiveRun() async {
        guard let run else { return }
        self.run = nil
        run.producer?.cancel()
        run.consumer?.cancel()
        await run.queue.cancel()
        await dependencies.cancelGeneration(run.request.generationID)
        maximumDecodedQueueDepth = max(
            maximumDecodedQueueDepth,
            await run.queue.maximumObservedDepth()
        )
    }

    private func process(_ work: DecodedWork, generationID: UInt64) async {
        guard isCurrent(generationID) else { return }
        if servedCachedShardIndexes.contains(work.shardIndex) {
            return
        }
        if !knownCacheMissShardIndexes.contains(work.shardIndex) {
            do {
                if let cached = try await dependencies.readCached(
                    work.shardIndex,
                    generationID
                ),
                   let playable = playableCachedBlock(
                    cached,
                    decoded: work.block
                   )
                {
                    guard isCurrent(generationID) else { return }
                    servedCachedShardIndexes.insert(work.shardIndex)
                    try await commit(
                        playable,
                        shardIndex: work.shardIndex,
                        rendered: nil,
                        generationID: generationID
                    )
                    return
                }
                knownCacheMissShardIndexes.insert(work.shardIndex)
            } catch {
                knownCacheMissShardIndexes.insert(work.shardIndex)
                guard isCurrent(generationID) else { return }
            }
        }

        do {
            guard let rendered = try await dependencies.render(
                work.block,
                work.shardIndex
            ) else { return }
            guard isCurrent(generationID) else { return }
            try await persistAndCommit(
                rendered,
                generationID: generationID
            )
        } catch is CancellationError {
            return
        } catch {
            recordFailure(generationID: generationID, error: .translationUnavailable)
        }
    }

    private func finishRendering(generationID: UInt64) async {
        guard isCurrent(generationID) else { return }
        do {
            let rendered = try await dependencies.finishRendering(generationID)
            for result in rendered {
                guard isCurrent(generationID) else { return }
                try await persistAndCommit(result, generationID: generationID)
            }
        } catch is CancellationError {
            return
        } catch {
            recordFailure(generationID: generationID, error: .translationUnavailable)
        }
    }

    private func persistAndCommit(
        _ rendered: AudioPipelineRenderResult,
        generationID: UInt64
    ) async throws {
        try validate(rendered, generationID: generationID)
        let shardIndex = max(
            0,
            Int(floor(
                rendered.block.range.lowerBound / AudioCache.shardDurationSeconds
            ))
        )
        do {
            try await dependencies.writeCached(shardIndex, rendered.block)
        } catch {
            // Cache failures invalidate only the affected shard. Playback and
            // translation health remain independent.
        }
        guard isCurrent(generationID) else { return }
        try await commit(
            rendered.block,
            shardIndex: shardIndex,
            rendered: rendered,
            generationID: generationID
        )
    }

    private func playableCachedBlock(
        _ cached: PCMBlock,
        decoded: PCMBlock
    ) -> PCMBlock? {
        guard
            let request = run?.request,
            cached.generationID == request.generationID,
            cached.range.lowerBound <= decoded.range.lowerBound,
            cached.range.upperBound > decoded.range.lowerBound
        else { return nil }
        let playableStart = max(request.mediaTime, cached.range.lowerBound)
        guard playableStart < cached.range.upperBound else { return nil }
        if playableStart == cached.range.lowerBound {
            return cached
        }
        let frameOffset = Int(
            ((playableStart - cached.range.lowerBound) * 48_000).rounded()
        )
        guard
            frameOffset >= 0,
            frameOffset < cached.frameCount,
            cached.samples.count == cached.frameCount * 2
        else { return nil }
        let exactStart = cached.range.lowerBound + Double(frameOffset) / 48_000
        return PCMBlock(
            samples: Array(cached.samples[(frameOffset * 2)...]),
            range: exactStart..<cached.range.upperBound,
            generationID: cached.generationID
        )
    }

    private func commit(
        _ block: PCMBlock,
        shardIndex: Int,
        rendered: AudioPipelineRenderResult?,
        generationID: UInt64
    ) async throws {
        guard isCurrent(generationID), block.generationID == generationID else {
            return
        }
        try await dependencies.play(block)
        guard isCurrent(generationID) else { return }

        let nextChineseEnd = rendered?.chineseCoverageEnd ?? block.range.upperBound
        let nextBedEnd = rendered?.bedCoverageEnd ?? block.range.upperBound
        chineseCoverageEnd = max(chineseCoverageEnd, nextChineseEnd)
        bedCoverageEnd = max(bedCoverageEnd, nextBedEnd)
        guard let request = run?.request else { return }
        continuation.yield(.coverage(.init(
            generationID: generationID,
            playableStart: request.mediaTime,
            chineseEnd: chineseCoverageEnd,
            bedEnd: bedCoverageEnd,
            isDialogueGap: rendered?.isDialogueGap ?? false
        )))
    }

    private func validate(
        _ rendered: AudioPipelineRenderResult,
        generationID: UInt64
    ) throws {
        guard
            rendered.block.generationID == generationID,
            rendered.block.range.lowerBound.isFinite,
            rendered.block.range.upperBound.isFinite,
            rendered.block.range.upperBound > rendered.block.range.lowerBound,
            rendered.chineseCoverageEnd.isFinite,
            rendered.bedCoverageEnd.isFinite,
            rendered.chineseCoverageEnd >= rendered.block.range.lowerBound,
            rendered.bedCoverageEnd >= rendered.block.range.lowerBound
        else {
            throw AudioPipelineError.invalidRenderedBlock
        }
    }

    private func isCurrent(_ generationID: UInt64) -> Bool {
        run?.request.generationID == generationID
    }

    private func recordFailure(generationID: UInt64, error: StableError) {
        guard isCurrent(generationID) else { return }
        continuation.yield(.failure(generationID: generationID, error))
    }

    private func recordFinished(generationID: UInt64) {
        guard isCurrent(generationID) else { return }
        continuation.yield(.finished(generationID: generationID))
    }

    private func recordQueueDepth(_ depth: Int, generationID: UInt64) {
        guard isCurrent(generationID) else { return }
        maximumDecodedQueueDepth = max(maximumDecodedQueueDepth, depth)
    }
}

private actor BoundedPipelineQueue<Element: Sendable> {
    private struct PendingSend {
        let element: Element
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let capacity: Int
    private var values: [Element] = []
    private var pendingSends: [PendingSend] = []
    private var pendingReceives: [CheckedContinuation<Element?, Never>] = []
    private var isFinished = false
    private var maximumDepth = 0

    init(capacity: Int) {
        self.capacity = capacity
    }

    func send(_ element: Element) async -> Bool {
        guard !isFinished else { return false }
        if let receive = pendingReceives.first {
            pendingReceives.removeFirst()
            receive.resume(returning: element)
            return true
        }
        if values.count < capacity {
            values.append(element)
            maximumDepth = max(maximumDepth, values.count)
            return true
        }
        return await withCheckedContinuation {
            pendingSends.append(.init(element: element, continuation: $0))
        }
    }

    func next() async -> Element? {
        if !values.isEmpty {
            let value = values.removeFirst()
            admitPendingSend()
            return value
        }
        if isFinished { return nil }
        return await withCheckedContinuation { pendingReceives.append($0) }
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        pendingSends.forEach { $0.continuation.resume(returning: false) }
        pendingSends.removeAll()
        if values.isEmpty {
            pendingReceives.forEach { $0.resume(returning: nil) }
            pendingReceives.removeAll()
        }
    }

    func cancel() {
        isFinished = true
        values.removeAll()
        pendingSends.forEach { $0.continuation.resume(returning: false) }
        pendingSends.removeAll()
        pendingReceives.forEach { $0.resume(returning: nil) }
        pendingReceives.removeAll()
    }

    func maximumObservedDepth() -> Int {
        maximumDepth
    }

    private func admitPendingSend() {
        guard !pendingSends.isEmpty, !isFinished else {
            if isFinished, values.isEmpty {
                pendingReceives.forEach { $0.resume(returning: nil) }
                pendingReceives.removeAll()
            }
            return
        }
        let pending = pendingSends.removeFirst()
        values.append(pending.element)
        maximumDepth = max(maximumDepth, values.count)
        pending.continuation.resume(returning: true)
    }
}
