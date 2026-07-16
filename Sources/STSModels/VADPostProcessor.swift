import Foundation

public struct SpeechSegment: Codable, Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let generationID: UInt64

    public init(start: Double, end: Double, generationID: UInt64) {
        self.start = start
        self.end = end
        self.generationID = generationID
    }
}

public struct VADPostProcessor: Sendable {
    public let frameSeconds: Double
    public let startThreshold: Double
    public let endThreshold: Double
    public let startFrames: Int
    public let endFrames: Int
    public let paddingSeconds: Double
    public let mergeGapSeconds: Double

    private var generationID: UInt64?
    private var lastFrameIndex: Int?
    private var startStreak = 0
    private var startCandidateFrame: Int?
    private var activeStartFrame: Int?
    private var endStreak = 0

    public init(
        frameSeconds: Double,
        startThreshold: Double = 0.60,
        endThreshold: Double = 0.35,
        startFrames: Int = 3,
        endFrames: Int = 8,
        paddingSeconds: Double = 0.120,
        mergeGapSeconds: Double = 0.180
    ) {
        self.frameSeconds = frameSeconds
        self.startThreshold = startThreshold
        self.endThreshold = endThreshold
        self.startFrames = startFrames
        self.endFrames = endFrames
        self.paddingSeconds = paddingSeconds
        self.mergeGapSeconds = mergeGapSeconds
    }

    public mutating func consume(
        probability: Double,
        frameIndex: Int,
        generationID: UInt64
    ) -> [SpeechSegment] {
        guard probability.isFinite, frameIndex >= 0 else { return [] }
        if self.generationID != generationID
            || (lastFrameIndex.map { frameIndex <= $0 } ?? false)
        {
            reset(generationID: generationID)
        }
        lastFrameIndex = frameIndex

        guard let activeStartFrame else {
            if probability >= startThreshold {
                if startStreak == 0 {
                    startCandidateFrame = frameIndex
                }
                startStreak += 1
                if startStreak >= startFrames {
                    self.activeStartFrame = startCandidateFrame ?? frameIndex
                    startStreak = 0
                    startCandidateFrame = nil
                }
            } else {
                startStreak = 0
                startCandidateFrame = nil
            }
            return []
        }

        if probability <= endThreshold {
            endStreak += 1
        } else {
            endStreak = 0
        }
        guard endStreak >= endFrames else { return [] }

        let firstLowFrame = frameIndex - endFrames + 1
        let segment = paddedSegment(
            startFrame: activeStartFrame,
            rawEndSeconds: Double(max(activeStartFrame, firstLowFrame)) * frameSeconds,
            generationID: generationID
        )
        self.activeStartFrame = nil
        endStreak = 0
        startStreak = 0
        startCandidateFrame = nil
        return [segment]
    }

    public mutating func flush(generationID: UInt64) -> [SpeechSegment] {
        guard self.generationID == generationID,
              let activeStartFrame,
              let lastFrameIndex
        else {
            reset(generationID: nil)
            return []
        }
        let segment = paddedSegment(
            startFrame: activeStartFrame,
            rawEndSeconds: Double(lastFrameIndex + 1) * frameSeconds,
            generationID: generationID
        )
        reset(generationID: nil)
        return [segment]
    }

    public mutating func reset(generationID: UInt64? = nil) {
        self.generationID = generationID
        lastFrameIndex = nil
        startStreak = 0
        startCandidateFrame = nil
        activeStartFrame = nil
        endStreak = 0
    }

    public static func merge(
        _ segments: [SpeechSegment],
        maximumGapSeconds: Double = 0.180
    ) -> [SpeechSegment] {
        guard let first = segments.first else { return [] }
        var output: [SpeechSegment] = []
        var current = first
        for segment in segments.dropFirst() {
            if segment.generationID == current.generationID,
               segment.start - current.end <= maximumGapSeconds
            {
                current = SpeechSegment(
                    start: current.start,
                    end: max(current.end, segment.end),
                    generationID: current.generationID
                )
            } else {
                output.append(current)
                current = segment
            }
        }
        output.append(current)
        return output
    }

    private func paddedSegment(
        startFrame: Int,
        rawEndSeconds: Double,
        generationID: UInt64
    ) -> SpeechSegment {
        SpeechSegment(
            start: max(0, Double(startFrame) * frameSeconds - paddingSeconds),
            end: rawEndSeconds + paddingSeconds,
            generationID: generationID
        )
    }
}

public struct SileroParityQualification: Codable, Equatable, Sendable {
    public let recall: Double
    public let p90StartErrorSeconds: Double
    public let p90EndErrorSeconds: Double
    public let realtimeFactor: Double
    public let maximumFrameError: Int

    public init(
        recall: Double,
        p90StartErrorSeconds: Double,
        p90EndErrorSeconds: Double,
        realtimeFactor: Double,
        maximumFrameError: Int
    ) {
        self.recall = recall
        self.p90StartErrorSeconds = p90StartErrorSeconds
        self.p90EndErrorSeconds = p90EndErrorSeconds
        self.realtimeFactor = realtimeFactor
        self.maximumFrameError = maximumFrameError
    }

    public var accepted: Bool {
        recall >= 0.97
            && p90StartErrorSeconds <= 0.160
            && p90EndErrorSeconds <= 0.320
            && realtimeFactor <= 0.05
            && maximumFrameError <= 1
    }
}
