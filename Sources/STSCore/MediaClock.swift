import STSProtocol

public enum DriftAction: Equatable, Sendable {
    case none
    case smooth
    case relocate
}

public struct MediaClock: Sendable {
    private struct SampleAnchor: Sendable {
        let mediaTime: Double
        let sampleCursor: Int64
        let generationID: UInt64
    }

    private var sampleAnchor: SampleAnchor?
    private var consecutiveLargeDrifts = 0

    public init() {}

    @discardableResult
    public mutating func anchor(_ anchor: MediaAnchor, sampleCursor: Int64) -> Bool {
        guard
            anchor.mediaTime.isFinite,
            sampleAnchor.map({ anchor.generationID >= $0.generationID }) ?? true
        else {
            return false
        }
        sampleAnchor = SampleAnchor(
            mediaTime: anchor.mediaTime,
            sampleCursor: sampleCursor,
            generationID: anchor.generationID
        )
        consecutiveLargeDrifts = 0
        return true
    }

    public func mediaTime(
        at sampleCursor: Int64,
        sampleRate: Double,
        generationID: UInt64
    ) -> Double? {
        guard
            let sampleAnchor,
            sampleAnchor.generationID == generationID,
            sampleRate.isFinite,
            sampleRate > 0
        else {
            return nil
        }
        let elapsedFrames = Double(sampleCursor) - Double(sampleAnchor.sampleCursor)
        return sampleAnchor.mediaTime + elapsedFrames / sampleRate
    }

    public mutating func observe(deltaSeconds: Double) -> DriftAction {
        let magnitude = abs(deltaSeconds)

        if magnitude > 0.5 {
            consecutiveLargeDrifts = 0
            return .relocate
        }

        if magnitude > 0.25 {
            consecutiveLargeDrifts += 1
            if consecutiveLargeDrifts >= 2 {
                consecutiveLargeDrifts = 0
                return .relocate
            }
            return .smooth
        }

        consecutiveLargeDrifts = 0
        return magnitude < 0.08 ? .none : .smooth
    }
}
