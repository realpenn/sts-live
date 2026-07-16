public struct SpeechSegment: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let generationID: UInt64

    public var duration: Double { end - start }

    public init(start: Double, end: Double, generationID: UInt64) {
        self.start = start
        self.end = end
        self.generationID = generationID
    }
}

public struct TranslatedAudio: Equatable, Sendable {
    public let duration: Double
    public let generationID: UInt64

    public init(duration: Double, generationID: UInt64) {
        self.duration = duration
        self.generationID = generationID
    }
}

public struct ScheduledAudio: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let rate: Double
    public let generationID: UInt64

    public init(start: Double, end: Double, rate: Double, generationID: UInt64) {
        self.start = start
        self.end = end
        self.rate = rate
        self.generationID = generationID
    }
}

public enum TimelineScheduleDecision: Equatable, Sendable {
    case scheduled(ScheduledAudio)
    case resynchronize(requiredStartCorrection: Double, generationID: UInt64)
}

public struct TimelineScheduler: Sendable {
    public private(set) var currentGenerationID: UInt64
    public let maximumCarrySeconds: Double
    public private(set) var carriedDelaySeconds: Double = 0
    private var pendingSegments: [SpeechSegment] = []
    private var lastEnqueuedEnd: Double?
    private var lastScheduledEnd: Double?

    public var pendingSegmentCount: Int { pendingSegments.count }

    public init(
        initialGenerationID: UInt64,
        maximumCarrySeconds: Double = 0.5
    ) {
        currentGenerationID = initialGenerationID
        self.maximumCarrySeconds = maximumCarrySeconds.isFinite
            ? max(0, maximumCarrySeconds)
            : 0.5
    }

    @discardableResult
    public mutating func enqueue(_ segment: SpeechSegment) -> Bool {
        guard
            segment.generationID == currentGenerationID,
            segment.start.isFinite,
            segment.end.isFinite,
            segment.start >= 0,
            segment.duration > 0,
            lastEnqueuedEnd.map({ segment.start >= $0 }) ?? true
        else {
            return false
        }

        pendingSegments.append(segment)
        lastEnqueuedEnd = segment.end
        return true
    }

    public mutating func schedule(
        _ translated: TranslatedAudio
    ) -> TimelineScheduleDecision? {
        guard
            translated.generationID == currentGenerationID,
            translated.duration.isFinite,
            translated.duration > 0,
            let segment = pendingSegments.first
        else {
            return nil
        }

        let unclampedRate = translated.duration / segment.duration
        let rate = min(1.15, max(0.85, unclampedRate))
        let renderedDuration = translated.duration / rate
        let start = max(segment.start, lastScheduledEnd ?? segment.start)
        let requiredStartCorrection = start - segment.start
        guard requiredStartCorrection <= maximumCarrySeconds else {
            carriedDelaySeconds = requiredStartCorrection
            return .resynchronize(
                requiredStartCorrection: requiredStartCorrection,
                generationID: currentGenerationID
            )
        }

        pendingSegments.removeFirst()
        let end = start + renderedDuration
        lastScheduledEnd = end
        carriedDelaySeconds = max(0, end - segment.end)

        return .scheduled(ScheduledAudio(
            start: start,
            end: end,
            rate: rate,
            generationID: currentGenerationID
        ))
    }

    public mutating func advanceGeneration(to generationID: UInt64) {
        guard generationID > currentGenerationID else { return }
        currentGenerationID = generationID
        pendingSegments.removeAll(keepingCapacity: true)
        lastEnqueuedEnd = nil
        lastScheduledEnd = nil
        carriedDelaySeconds = 0
    }
}
