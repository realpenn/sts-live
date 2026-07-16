import Dispatch

public struct SystemMonotonicClock: Sendable {
    public init() {}

    public var now: Duration {
        .nanoseconds(Int64(clamping: DispatchTime.now().uptimeNanoseconds))
    }
}

public struct ClientLease: Equatable, Sendable {
    public let idleTimeout: Duration
    public private(set) var activeClientCount: Int
    public private(set) var activeSessionCount: Int
    private var idleSince: Duration?

    public init(idleTimeout: Duration = .seconds(60), now: Duration) {
        self.idleTimeout = idleTimeout
        activeClientCount = 0
        activeSessionCount = 0
        idleSince = now
    }

    public mutating func clientConnected(at now: Duration) {
        activeClientCount += 1
        idleSince = nil
    }

    public mutating func clientDisconnected(at now: Duration) {
        let wasActive = hasActiveWork
        activeClientCount = max(0, activeClientCount - 1)
        markIdleIfNeeded(wasActive: wasActive, at: now)
    }

    public mutating func sessionStarted(at now: Duration) {
        activeSessionCount += 1
        idleSince = nil
    }

    public mutating func sessionEnded(at now: Duration) {
        let wasActive = hasActiveWork
        activeSessionCount = max(0, activeSessionCount - 1)
        markIdleIfNeeded(wasActive: wasActive, at: now)
    }

    public mutating func recordActivity(at now: Duration) {
        if !hasActiveWork {
            idleSince = now
        }
    }

    public func shouldShutDown(at now: Duration) -> Bool {
        guard !hasActiveWork, let idleSince else { return false }
        return now - idleSince >= idleTimeout
    }

    private var hasActiveWork: Bool {
        activeClientCount > 0 || activeSessionCount > 0
    }

    private mutating func markIdleIfNeeded(wasActive: Bool, at now: Duration) {
        if wasActive, !hasActiveWork {
            idleSince = now
        }
    }
}
