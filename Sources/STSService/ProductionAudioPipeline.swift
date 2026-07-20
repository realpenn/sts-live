import Foundation
import STSAudio
import STSCore
import STSMedia
import STSModels
import STSProtocol
import STSSecurity
import STSTranslation

enum LiveDependencyFactory {
    static func make(dataRootURL: URL) throws -> DependencyContainer {
        let models = dataRootURL.appendingPathComponent("models", isDirectory: true)
        let credentialStore = DotEnvCredentialStore(
            fileURL: dataRootURL.appendingPathComponent(DotEnvCredentialStore.fileName)
        )
        let engineFactory = GeminiLiveEngineFactory(
            tokens: EphemeralTokenBroker(credentials: credentialStore)
        )
        let processor = LazyProductionDubbingProcessor(
            modelsURL: models,
            engineFactory: engineFactory
        )
        let cache = ProductionAudioCacheStore(
            rootURL: dataRootURL.appendingPathComponent("cache", isDirectory: true)
        )
        let output = try ProductionAudioOutput()
        let decoder = FFmpegDecoder(blockFrames: Int(
            DependencyContainer.decodedBlockDurationSeconds * 48_000
        ))

        return DependencyContainer(pipelineDependencies: .init(
            produce: { request, consume in
                try await cache.prepare(request)
                try await processor.prepare(
                    generationID: request.generationID
                )
                try await decoder.produce(
                    file: URL(fileURLWithPath: request.filePath),
                    trackID: request.trackID,
                    start: request.mediaTime,
                    generationID: request.generationID,
                    consume: consume
                )
            },
            readCached: { shardIndex, generationID in
                try await cache.read(
                    shardIndex: shardIndex,
                    generationID: generationID
                )
            },
            render: { block, _ in
                try await processor.render(block)
            },
            finishRendering: { generationID in
                try await processor.finish(generationID: generationID)
            },
            writeCached: { shardIndex, block in
                try await cache.write(shardIndex: shardIndex, block: block)
            },
            play: { block in
                try await output.play(block)
            },
            cancelGeneration: { generationID in
                await processor.cancel(generationID: generationID)
                await cache.cancel(generationID: generationID)
                await output.cancel(generationID: generationID)
            },
            setDubbingMode: { mode in
                await output.setMode(mode)
            },
            pauseOutput: {
                await output.pause()
            },
            resumeOutput: {
                try await output.resume()
            }
        ))
    }

    static func yamnetModelURL(in directory: URL) throws -> URL {
        let candidates = [
            directory.appendingPathComponent("YAMNet.mlmodelc", isDirectory: true),
            directory.appendingPathComponent("YAMNet.mlpackage", isDirectory: true),
        ]
        guard let model = candidates.first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }) else {
            throw ProductionPipelineError.modelUnavailable("YAMNet")
        }
        return model
    }
}

private actor LazyProductionDubbingProcessor {
    private let modelsURL: URL
    private let engineFactory: GeminiLiveEngineFactory
    private var processor: ProductionDubbingProcessor?

    init(modelsURL: URL, engineFactory: GeminiLiveEngineFactory) {
        self.modelsURL = modelsURL
        self.engineFactory = engineFactory
    }

    func prepare(generationID: UInt64) async throws {
        let processor: ProductionDubbingProcessor
        if let existing = self.processor {
            processor = existing
        } else {
            let created = try ProductionDubbingProcessor(
                separator: HTDemucsSeparatorBackend(modelDirectory: modelsURL),
                vad: SileroVAD(
                    modelPath: modelsURL
                        .appendingPathComponent("silero_vad.onnx")
                        .path
                ),
                classifier: YAMNetClassifier(
                    modelURL: try LiveDependencyFactory.yamnetModelURL(
                        in: modelsURL
                    )
                ),
                engineFactory: engineFactory
            )
            self.processor = created
            processor = created
        }
        try await processor.prepare(generationID: generationID)
    }

    func render(_ block: PCMBlock) async throws -> AudioPipelineRenderResult? {
        guard let processor else {
            throw ProductionPipelineError.modelUnavailable("audio pipeline")
        }
        return try await processor.render(block)
    }

    func finish(
        generationID: UInt64
    ) async throws -> [AudioPipelineRenderResult] {
        guard let processor else { return [] }
        return try await processor.finish(generationID: generationID)
    }

    func cancel(generationID: UInt64) async {
        await processor?.cancel(generationID: generationID)
    }
}

enum ProductionPipelineError: Error, Sendable {
    case modelUnavailable(String)
    case invalidSeparatedAudio
    case translationEnded
    case translationFault
    case translationDrainTimedOut
    case scheduleFailed
}

struct ContinuousClientDrainPolicy: Sendable {
    let firstOutputDeadline: Duration
    let quietPeriod: Duration
    let failureDeadline: Duration

    static let production = ContinuousClientDrainPolicy(
        firstOutputDeadline: .seconds(8),
        quietPeriod: .seconds(1),
        failureDeadline: .seconds(15)
    )
}

struct ContinuousClientDrain: Sendable {
    private let generationID: UInt64
    private let segmentID: UInt64
    private let startedAt: Duration
    private let policy: ContinuousClientDrainPolicy
    private var output = Data()
    private var lastRelevantOutputAt: Duration?
    private var serverCompleted = false

    init(
        generationID: UInt64,
        segmentID: UInt64,
        startedAt: Duration,
        policy: ContinuousClientDrainPolicy
    ) {
        self.generationID = generationID
        self.segmentID = segmentID
        self.startedAt = startedAt
        self.policy = policy
    }

    var nextDeadline: Duration {
        min(
            (!output.isEmpty ? lastRelevantOutputAt : nil).map { $0 + policy.quietPeriod }
                ?? startedAt + policy.firstOutputDeadline,
            startedAt + policy.failureDeadline
        )
    }

    mutating func observe(_ event: TranslationEvent, at now: Duration) throws {
        switch event {
        case let .output(value):
            guard value.generationID == generationID,
                  value.sourceSegmentID == segmentID
            else {
                throw ProductionPipelineError.translationFault
            }
            lastRelevantOutputAt = now
            if !value.pcm.isEmpty { output.append(value.pcm) }

        case let .responseCompleted(eventGenerationID, _, _):
            guard eventGenerationID == generationID else { return }
            serverCompleted = true

        case let .fault(eventGenerationID, _) where eventGenerationID == generationID:
            throw ProductionPipelineError.translationFault

        default:
            break
        }
    }

    func result(at now: Duration) throws -> Data? {
        if serverCompleted, !output.isEmpty { return output }
        if now >= startedAt + policy.failureDeadline {
            throw ProductionPipelineError.translationDrainTimedOut
        }
        guard !output.isEmpty, let lastRelevantOutputAt else {
            if now >= startedAt + policy.firstOutputDeadline {
                throw ProductionPipelineError.translationDrainTimedOut
            }
            return nil
        }
        return now >= lastRelevantOutputAt + policy.quietPeriod ? output : nil
    }
}

private actor ProductionDubbingProcessor {
    private struct RoutedRange {
        let range: Range<Double>
        let kind: RouteKind
    }

    private struct ChinesePlacement {
        let range: Range<Double>
        let samples: [Float]
    }

    private let separator: any SeparatorBackend
    private let vad: SileroVAD
    private let classifier: YAMNetClassifier
    private let router = ContentRouter()
    private let resampler = AudioResampler()
    private let stretcher = TimeStretcher()
    private let engineFactory: GeminiLiveEngineFactory
    private var mixer: RouteMixer
    private var engine: ResilientTranslationSession?
    private var eventMailbox: TranslationEventMailbox?
    private var eventTask: Task<Void, Never>?
    private var generationID: UInt64?
    private var nextSegmentID: UInt64 = 0
    private var pendingDecodedBlocks: [PCMBlock] = []

    init(
        separator: any SeparatorBackend,
        vad: SileroVAD,
        classifier: YAMNetClassifier,
        engineFactory: GeminiLiveEngineFactory
    ) throws {
        self.separator = separator
        self.vad = vad
        self.classifier = classifier
        self.engineFactory = engineFactory
        mixer = try RouteMixer()
    }

    func prepare(generationID: UInt64) async throws {
        guard self.generationID != generationID else { return }
        if let engine {
            await engine.close()
        }
        eventTask?.cancel()
        eventTask = nil
        await eventMailbox?.finish()
        await vad.reset(generationID: generationID)
        mixer.reset()
        nextSegmentID = 0
        pendingDecodedBlocks.removeAll(keepingCapacity: true)
        engine = nil
        eventMailbox = nil
        self.generationID = generationID
    }

    func cancel(generationID: UInt64) async {
        guard self.generationID == generationID else { return }
        if let engine {
            await engine.close()
        }
        eventTask?.cancel()
        eventTask = nil
        await eventMailbox?.finish()
        engine = nil
        eventMailbox = nil
        self.generationID = nil
        nextSegmentID = 0
        pendingDecodedBlocks.removeAll(keepingCapacity: true)
        mixer.reset()
        await vad.reset()
    }

    func render(_ decoded: PCMBlock) async throws -> AudioPipelineRenderResult? {
        guard generationID == decoded.generationID else {
            throw TranslationEngineError.generationMismatch
        }
        if let first = pendingDecodedBlocks.first {
            let pendingShard = Int(
                floor(first.range.lowerBound / AudioCache.shardDurationSeconds)
            )
            let decodedShard = Int(
                floor(decoded.range.lowerBound / AudioCache.shardDurationSeconds)
            )
            if decodedShard != pendingShard {
                let shard = try combinePendingDecodedBlocks()
                pendingDecodedBlocks = [decoded]
                return try await renderShard(shard)
            }
        }
        pendingDecodedBlocks.append(decoded)
        guard
            let first = pendingDecodedBlocks.first,
            decoded.range.upperBound - first.range.lowerBound
                >= AudioCache.shardDurationSeconds - 1.0 / 48_000
        else {
            return nil
        }
        let shard = try combinePendingDecodedBlocks()
        pendingDecodedBlocks.removeAll(keepingCapacity: true)
        return try await renderShard(shard)
    }

    func finish(
        generationID: UInt64
    ) async throws -> [AudioPipelineRenderResult] {
        guard self.generationID == generationID,
              !pendingDecodedBlocks.isEmpty
        else { return [] }
        let shard = try combinePendingDecodedBlocks()
        pendingDecodedBlocks.removeAll(keepingCapacity: true)
        return [try await renderShard(shard)]
    }

    private func renderShard(
        _ decoded: PCMBlock
    ) async throws -> AudioPipelineRenderResult {
        let separated = try await separator.separate(decoded)
        guard
            separated.generationID == decoded.generationID,
            separated.range == decoded.range
        else {
            throw ProductionPipelineError.invalidSeparatedAudio
        }

        let mono = try resampler.convert(
            AudioSamples(
                samples: separated.vocalCandidate.samples,
                sampleRate: 48_000,
                channelCount: 2
            ),
            sampleRate: 16_000,
            channelCount: 1
        )
        let routed = try await routedRanges(
            monoSamples: mono.samples,
            blockRange: decoded.range,
            generationID: decoded.generationID
        )
        var scheduler = TimelineScheduler(
            initialGenerationID: decoded.generationID
        )
        var placements: [ChinesePlacement] = []
        for routedRange in routed where routedRange.kind == .dialogue {
            let localStart = max(
                0,
                Int(((routedRange.range.lowerBound - decoded.range.lowerBound) * 16_000).rounded())
            )
            let localEnd = min(
                mono.samples.count,
                Int(((routedRange.range.upperBound - decoded.range.lowerBound) * 16_000).rounded())
            )
            guard localEnd > localStart else { continue }
            let translated = try await translate(
                mono: Array(mono.samples[localStart..<localEnd]),
                mediaRange: routedRange.range,
                generationID: decoded.generationID
            )
            _ = scheduler.enqueue(STSCore.SpeechSegment(
                start: routedRange.range.lowerBound,
                end: routedRange.range.upperBound,
                generationID: decoded.generationID
            ))
            guard case let .scheduled(schedule)? = scheduler.schedule(.init(
                duration: translated.duration,
                generationID: decoded.generationID
            )) else {
                throw ProductionPipelineError.scheduleFailed
            }
            let stretched = try stretcher.stretch(
                translated,
                rate: schedule.rate
            )
            placements.append(.init(
                range: schedule.start..<(schedule.start + stretched.duration),
                samples: stretched.samples
            ))
        }

        return try mix(
            separated: separated,
            routed: routed,
            chinese: placements
        )
    }

    private func combinePendingDecodedBlocks() throws -> PCMBlock {
        guard let first = pendingDecodedBlocks.first,
              let last = pendingDecodedBlocks.last
        else {
            throw ProductionPipelineError.invalidSeparatedAudio
        }
        var previousEnd = first.range.lowerBound
        var samples: [Float] = []
        for block in pendingDecodedBlocks {
            guard
                block.generationID == first.generationID,
                abs(block.range.lowerBound - previousEnd) <= 1.0 / 48_000,
                block.samples.count == block.frameCount * 2
            else {
                throw ProductionPipelineError.invalidSeparatedAudio
            }
            samples.append(contentsOf: block.samples)
            previousEnd = block.range.upperBound
        }
        return PCMBlock(
            samples: samples,
            range: first.range.lowerBound..<last.range.upperBound,
            generationID: first.generationID
        )
    }

    private func routedRanges(
        monoSamples: [Float],
        blockRange: Range<Double>,
        generationID: UInt64
    ) async throws -> [RoutedRange] {
        await vad.reset(generationID: generationID)
        var segments: [STSModels.SpeechSegment] = []
        var frameIndex = 0
        var cursor = 0
        while cursor + SileroVAD.frameSampleCount <= monoSamples.count {
            segments.append(contentsOf: try await vad.consume(
                samples: Array(
                    monoSamples[cursor..<(cursor + SileroVAD.frameSampleCount)]
                ),
                frameIndex: frameIndex,
                generationID: generationID
            ))
            frameIndex += 1
            cursor += SileroVAD.frameSampleCount
        }
        segments.append(contentsOf: await vad.flush(generationID: generationID))
        let merged = VADPostProcessor.merge(segments)
        var result: [RoutedRange] = []
        for segment in merged {
            let start = max(
                blockRange.lowerBound,
                blockRange.lowerBound + segment.start
            )
            let end = min(
                blockRange.upperBound,
                blockRange.lowerBound + segment.end
            )
            guard end > start else { continue }
            let localStart = max(
                0,
                Int(((start - blockRange.lowerBound) * 16_000).rounded())
            )
            let localEnd = min(
                monoSamples.count,
                Int(((end - blockRange.lowerBound) * 16_000).rounded())
            )
            let scores = try await scores(
                Array(monoSamples[localStart..<localEnd])
            )
            let kind = router.route(vadActive: true, scores: scores)
            result.append(.init(range: start..<end, kind: kind))
        }
        return result
    }

    private func scores(_ samples: [Float]) async throws -> [Score] {
        guard !samples.isEmpty else { return [] }
        var result: [Score] = []
        var start = 0
        repeat {
            var window = Array(
                samples[start..<min(samples.count, start + YAMNetClassifier.windowSampleCount)]
            )
            if window.count < YAMNetClassifier.windowSampleCount {
                window.append(contentsOf: repeatElement(
                    0,
                    count: YAMNetClassifier.windowSampleCount - window.count
                ))
            }
            result.append(try await classifier.classify(samples: window))
            if start + YAMNetClassifier.windowSampleCount >= samples.count {
                break
            }
            start += YAMNetClassifier.hopSampleCount
        } while start < samples.count
        return result
    }

    private func translate(
        mono: [Float],
        mediaRange: Range<Double>,
        generationID: UInt64
    ) async throws -> AudioSamples {
        let engine = try await translationEngine(generationID: generationID)
        nextSegmentID &+= 1
        let segmentID = nextSegmentID
        var cursor = 0
        while cursor < mono.count {
            var chunk = Array(mono[cursor..<min(cursor + 1_600, mono.count)])
            if chunk.count < 1_600 {
                chunk.append(contentsOf: repeatElement(0, count: 1_600 - chunk.count))
            }
            try await engine.sendAudio(.init(
                pcm: Self.int16PCM(chunk),
                sampleRate: 16_000,
                channelCount: 1,
                bitsPerSample: 16,
                mediaRange: mediaRange,
                segmentID: segmentID,
                generationID: generationID
            ))
            cursor += 1_600
        }
        try await engine.endStream()

        let clock = ContinuousResilientSessionClock()
        var drain = ContinuousClientDrain(
            generationID: generationID,
            segmentID: segmentID,
            startedAt: clock.now,
            policy: .production
        )
        do {
            while true {
                let now = clock.now
                if let output = try drain.result(at: now) {
                    await isolateTranslationSession()
                    let samples = Self.floatSamples(output)
                    return try resampler.convert(
                        AudioSamples(
                            samples: samples,
                            sampleRate: 24_000,
                            channelCount: 1
                        ),
                        sampleRate: 48_000,
                        channelCount: 2
                    )
                }
                guard let event = await eventMailbox?.next(
                    until: drain.nextDeadline,
                    clock: clock
                ) else {
                    guard eventMailbox != nil else {
                        throw ProductionPipelineError.translationEnded
                    }
                    continue
                }
                try drain.observe(event, at: clock.now)
            }
        } catch {
            await isolateTranslationSession()
            throw error
        }
    }

    private func isolateTranslationSession() async {
        if let engine { await engine.close() }
        if let eventTask { await eventTask.value }
        self.engine = nil
        eventTask = nil
        eventMailbox = nil
    }

    private func translationEngine(
        generationID: UInt64
    ) async throws -> ResilientTranslationSession {
        guard self.generationID == generationID else {
            throw TranslationEngineError.generationMismatch
        }
        if let engine {
            return engine
        }
        let engine = ResilientTranslationSession(factory: engineFactory)
        try await engine.open(.japaneseToSimplifiedChinese(
            generationID: generationID
        ))
        let mailbox = TranslationEventMailbox()
        let events = engine.events()
        eventTask = Task {
            do {
                for try await event in events {
                    guard !Task.isCancelled else { break }
                    await mailbox.push(event)
                }
            } catch {
                // The resilient session exposes stable fault events before ending.
            }
            await mailbox.finish()
        }
        self.engine = engine
        eventMailbox = mailbox
        return engine
    }

    private func mix(
        separated: SeparatedBlock,
        routed: [RoutedRange],
        chinese placements: [ChinesePlacement]
    ) throws -> AudioPipelineRenderResult {
        let blockStart = separated.range.lowerBound
        var frameCount = separated.vocalCandidate.frameCount
        for placement in placements {
            frameCount = max(
                frameCount,
                Int(((placement.range.upperBound - blockStart) * 48_000).rounded())
            )
        }
        var vocal = separated.vocalCandidate.samples
        var bed = separated.accompaniment.samples
        vocal.append(contentsOf: repeatElement(0, count: max(0, frameCount * 2 - vocal.count)))
        bed.append(contentsOf: repeatElement(0, count: max(0, frameCount * 2 - bed.count)))
        var chinese = [Float](repeating: 0, count: frameCount * 2)
        for placement in placements {
            let startFrame = max(
                0,
                Int(((placement.range.lowerBound - blockStart) * 48_000).rounded())
            )
            let availableFrames = min(
                placement.samples.count / 2,
                frameCount - startFrame
            )
            guard availableFrames > 0 else { continue }
            chinese.replaceSubrange(
                (startFrame * 2)..<((startFrame + availableFrames) * 2),
                with: placement.samples.prefix(availableFrames * 2)
            )
        }

        let blockEnd = blockStart + Double(frameCount) / 48_000
        var boundaries = Set([blockStart, blockEnd])
        for route in routed {
            boundaries.insert(max(blockStart, min(blockEnd, route.range.lowerBound)))
            boundaries.insert(max(blockStart, min(blockEnd, route.range.upperBound)))
        }
        for placement in placements {
            boundaries.insert(max(blockStart, min(blockEnd, placement.range.lowerBound)))
            boundaries.insert(max(blockStart, min(blockEnd, placement.range.upperBound)))
        }
        let sorted = boundaries.sorted()
        var mixed: [Float] = []
        for index in 0..<(sorted.count - 1) {
            let range = sorted[index]..<sorted[index + 1]
            guard range.upperBound > range.lowerBound else { continue }
            let startFrame = max(
                0,
                Int(((range.lowerBound - blockStart) * 48_000).rounded())
            )
            let endFrame = min(
                frameCount,
                Int(((range.upperBound - blockStart) * 48_000).rounded())
            )
            guard endFrame > startFrame else { continue }
            let sampleRange = (startFrame * 2)..<(endFrame * 2)
            let exactRange = (
                blockStart + Double(startFrame) / 48_000
            )..<(
                blockStart + Double(endFrame) / 48_000
            )
            let kind = routeKind(
                at: (exactRange.lowerBound + exactRange.upperBound) / 2,
                routed: routed,
                placements: placements
            )
            let vocalBlock = PCMBlock(
                samples: Array(vocal[sampleRange]),
                range: exactRange,
                generationID: separated.generationID
            )
            let bedBlock = PCMBlock(
                samples: Array(bed[sampleRange]),
                range: exactRange,
                generationID: separated.generationID
            )
            let chineseBlock = PCMBlock(
                samples: Array(chinese[sampleRange]),
                range: exactRange,
                generationID: separated.generationID
            )
            let result = try mixer.mix(
                kind: kind,
                mode: .chinese,
                accompaniment: bedBlock,
                vocal: vocalBlock,
                chinese: kind == .dialogue ? chineseBlock : nil
            )
            mixed.append(contentsOf: result.block.samples)
        }
        let finalRange = blockStart..<(blockStart + Double(mixed.count / 2) / 48_000)
        let final = PCMBlock(
            samples: mixed,
            range: finalRange,
            generationID: separated.generationID
        )
        let lastKind = routeKind(
            at: max(blockStart, finalRange.upperBound - 1.0 / 48_000),
            routed: routed,
            placements: placements
        )
        return AudioPipelineRenderResult(
            block: final,
            chineseCoverageEnd: finalRange.upperBound,
            bedCoverageEnd: finalRange.upperBound,
            isDialogueGap: lastKind != .dialogue
        )
    }

    private func routeKind(
        at time: Double,
        routed: [RoutedRange],
        placements: [ChinesePlacement]
    ) -> RouteKind {
        if placements.contains(where: { $0.range.contains(time) }) {
            return .dialogue
        }
        return routed.first(where: { $0.range.contains(time) })?.kind ?? .nonVocal
    }

    private static func int16PCM(_ samples: [Float]) -> Data {
        var data = Data()
        data.reserveCapacity(samples.count * 2)
        for sample in samples {
            let scaled = Int16(
                (min(max(sample, -1), 1) * Float(Int16.max)).rounded()
            )
            let bits = UInt16(bitPattern: scaled).littleEndian
            data.append(UInt8(truncatingIfNeeded: bits))
            data.append(UInt8(truncatingIfNeeded: bits >> 8))
        }
        return data
    }

    private static func floatSamples(_ data: Data) -> [Float] {
        guard data.count.isMultiple(of: 2) else { return [] }
        var result: [Float] = []
        result.reserveCapacity(data.count / 2)
        var index = data.startIndex
        while index < data.endIndex {
            let next = data.index(after: index)
            let bits = UInt16(data[index]) | (UInt16(data[next]) << 8)
            result.append(Float(Int16(bitPattern: bits)) / 32_768)
            index = data.index(after: next)
        }
        return result
    }
}

private actor TranslationEventMailbox {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<TranslationEvent?, Never>
        let timeout: Task<Void, Never>
    }

    private var values: [TranslationEvent] = []
    private var waiters: [Waiter] = []
    private var isFinished = false

    func push(_ event: TranslationEvent) {
        guard !isFinished else { return }
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: event)
        } else {
            values.append(event)
        }
    }

    func next(
        until deadline: Duration,
        clock: any ResilientSessionClock
    ) async -> TranslationEvent? {
        if !values.isEmpty { return values.removeFirst() }
        if isFinished { return nil }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timeout = Task { [weak self] in
                    do {
                        try await clock.sleep(until: deadline)
                    } catch {
                        return
                    }
                    await self?.timeout(id: id)
                }
                waiters.append(Waiter(
                    id: id,
                    continuation: continuation,
                    timeout: timeout
                ))
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        waiters.forEach {
            $0.timeout.cancel()
            $0.continuation.resume(returning: nil)
        }
        waiters.removeAll()
    }

    private func timeout(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: nil)
    }

    private func cancel(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.timeout.cancel()
        waiter.continuation.resume(returning: nil)
    }
}

private actor ProductionAudioCacheStore {
    private let rootURL: URL
    private var cache: AudioCache?
    private var generationID: UInt64?
    private var mediaDuration: Double?

    init(rootURL: URL) {
        self.rootURL = rootURL
    }

    func prepare(_ request: SessionOpen) async throws {
        if generationID == request.generationID { return }
        let fileURL = URL(fileURLWithPath: request.filePath)
        let result = try await MediaProbe().probe(file: fileURL)
        guard let track = result.audioTracks.first(where: {
            $0.index == request.trackID
        }) else {
            throw MediaError.invalidTrackID
        }
        let key = CacheKey(
            file: try FileQuickFingerprint(fileURL: fileURL),
            track: .init(
                trackID: request.trackID,
                streamIndex: track.index,
                codecName: track.codecName,
                sampleRate: track.sampleRate,
                channelCount: track.channelCount,
                channelLayout: "\(track.channelCount)ch",
                language: track.language
            ),
            targetLanguage: request.targetLanguage.rawValue,
            separatorBackend: HTDemucsSeparatorBackend.backendIdentifier,
            separatorModelVersion: "d4519e24ddc2dd4a11d56a193092433d852c3961",
            vad: .init(
                modelVersion: "silero-vad-v6",
                ruleVersion: "vad-0.60-0.35-3-8",
                sampleRate: SileroVAD.sampleRate,
                frameSampleCount: SileroVAD.frameSampleCount,
                startThreshold: 0.60,
                endThreshold: 0.35,
                startFrames: 3,
                endFrames: 8,
                paddingSeconds: 0.120,
                mergeGapSeconds: 0.180
            ),
            classifierRouter: .init(
                modelVersion: "yamnet-2019-f32",
                projectionVersion: "985fb8b72f69d7a99edcef8a0362204dd2434d3f7615f0e72ff8b6dcc50320ec",
                windowSampleCount: YAMNetClassifier.windowSampleCount,
                hopSampleCount: YAMNetClassifier.hopSampleCount,
                calibrationScale: 1.883_649_089_489_800_1,
                singingHangoverWindows: 3,
                singingSingleWindowThreshold: 0.55,
                singingConsecutiveWindowThreshold: 0.45,
                speechThreshold: 0.50,
                maximumDialogueSinging: 0.35,
                maximumDialogueHumming: 0.35,
                routerRuleVersion: "router-v1"
            ),
            translationProvider: "gemini-live",
            translationModel: GeminiLiveEngine.model,
            voice: .geminiNative,
            mix: .init(
                outputSampleRate: 48_000,
                outputChannelCount: 2,
                residualDB: -24,
                routeCrossfadeMilliseconds: 100,
                modeCrossfadeMilliseconds: 250
            ),
            cacheModeVersion: "sts-live-cache-v1"
        )
        cache = try AudioCache(
            rootURL: rootURL,
            key: key,
            activeGenerationID: request.generationID
        )
        generationID = request.generationID
        mediaDuration = result.duration
    }

    func read(shardIndex: Int, generationID: UInt64) async throws -> PCMBlock? {
        guard self.generationID == generationID, let cache else { return nil }
        return try await cache.read(shard: shardIndex)
    }

    func write(shardIndex: Int, block: PCMBlock) async throws {
        guard generationID == block.generationID, let cache else {
            throw AudioCacheError.staleGeneration
        }
        let duration = block.range.upperBound - block.range.lowerBound
        let expectedStart = Double(shardIndex) * AudioCache.shardDurationSeconds
        let tolerance = 1.0 / 48_000
        guard abs(block.range.lowerBound - expectedStart) <= tolerance else {
            return
        }
        let extent: AudioCacheShardExtent =
            abs(duration - AudioCache.shardDurationSeconds) <= tolerance
                ? .fullWindow
                : .terminal
        if extent == .terminal {
            guard let mediaDuration,
                  abs(block.range.upperBound - mediaDuration) <= tolerance
            else { return }
        }
        try await cache.write(
            shard: shardIndex,
            block: block,
            extent: extent
        )
    }

    func cancel(generationID: UInt64) async {
        guard self.generationID == generationID else { return }
        cache = nil
        self.generationID = nil
        mediaDuration = nil
    }
}

private actor ProductionAudioOutput {
    private let output: CoreAudioOutput
    private var mode = DubbingMode.chinese

    init() throws {
        output = try CoreAudioOutput()
    }

    func play(_ block: PCMBlock) async throws {
        guard mode == .chinese else { return }
        try await output.start()
        try await output.schedule(block)
    }

    func setMode(_ mode: DubbingMode) async {
        self.mode = mode
        if mode == .japanese {
            await output.stop()
        }
    }

    func pause() async {
        await output.pause()
    }

    func resume() async throws {
        guard mode == .chinese else { return }
        try await output.resume()
    }

    func cancel(generationID: UInt64) async {
        await output.stop()
    }
}
