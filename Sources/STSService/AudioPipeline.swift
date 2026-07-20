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
    public typealias ReadCached = @Sendable (
        _ shardIndex: Int,
        _ generationID: UInt64
    ) async throws -> PCMBlock?
    public typealias Render = @Sendable (
        _ decoded: PCMBlock,
        _ shardIndex: Int
    ) async throws -> AudioPipelineRenderResult
    public typealias WriteCached = @Sendable (
        _ shardIndex: Int,
        _ rendered: PCMBlock
    ) async throws -> Void
    public typealias Play = @Sendable (PCMBlock) async throws -> Void
    public typealias CancelGeneration = @Sendable (UInt64) async -> Void
    public typealias SetDubbingMode = @Sendable (DubbingMode) async -> Void
    public typealias OutputControl = @Sendable () async throws -> Void

    let decode: Decode
    let readCached: ReadCached
    let render: Render
    let writeCached: WriteCached
    let play: Play
    let cancelGeneration: CancelGeneration
    let setDubbingMode: SetDubbingMode
    let pauseOutput: OutputControl
    let resumeOutput: OutputControl

    public init(
        decode: @escaping Decode,
        readCached: @escaping ReadCached,
        render: @escaping Render,
        writeCached: @escaping WriteCached,
        play: @escaping Play,
        cancelGeneration: @escaping CancelGeneration,
        setDubbingMode: @escaping SetDubbingMode,
        pauseOutput: @escaping OutputControl = {},
        resumeOutput: @escaping OutputControl = {}
    ) {
        self.decode = decode
        self.readCached = readCached
        self.render = render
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

    public init(
        dependencies: AudioPipelineDependencies,
        queueCapacity: Int = 22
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
                for try await block in dependencies.decode(request) {
                    guard !Task.isCancelled else { break }
                    guard block.generationID == request.generationID else { continue }
                    let shardIndex = max(
                        0,
                        Int(floor(block.range.lowerBound / AudioCache.shardDurationSeconds))
                    )
                    let enqueued = await queue.send(.init(
                        shardIndex: shardIndex,
                        block: block
                    ))
                    guard enqueued else { break }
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
            let depth = await queue.maximumObservedDepth()
            await self?.recordQueueDepth(depth, generationID: request.generationID)
            await self?.recordFinished(generationID: request.generationID)
        }
        run?.producer = producer
        run?.consumer = consumer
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
        do {
            if let cached = try await dependencies.readCached(
                work.shardIndex,
                generationID
            ) {
                guard
                    isCurrent(generationID),
                    cached.generationID == generationID
                else { return }
                try await commit(
                    cached,
                    shardIndex: work.shardIndex,
                    rendered: nil,
                    generationID: generationID
                )
                return
            }
        } catch {
            guard isCurrent(generationID) else { return }
        }

        do {
            let rendered = try await dependencies.render(
                work.block,
                work.shardIndex
            )
            guard isCurrent(generationID) else { return }
            try validate(rendered, generationID: generationID)
            do {
                try await dependencies.writeCached(work.shardIndex, rendered.block)
            } catch {
                // Cache failures invalidate only the affected shard. Playback and
                // translation health remain independent.
            }
            guard isCurrent(generationID) else { return }
            try await commit(
                rendered.block,
                shardIndex: work.shardIndex,
                rendered: rendered,
                generationID: generationID
            )
        } catch is CancellationError {
            return
        } catch {
            recordFailure(generationID: generationID, error: .translationUnavailable)
        }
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
