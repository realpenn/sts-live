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
    private var idleSince: Duration?

    public init(idleTimeout: Duration = .seconds(60), now: Duration) {
        self.idleTimeout = idleTimeout
        activeClientCount = 0
        idleSince = now
    }

    public mutating func clientConnected(at now: Duration) {
        activeClientCount += 1
        idleSince = nil
    }

    public mutating func clientDisconnected(at now: Duration) {
        activeClientCount = max(0, activeClientCount - 1)
        if activeClientCount == 0 {
            idleSince = now
        }
    }

    public mutating func recordActivity(at now: Duration) {
        if activeClientCount == 0 {
            idleSince = now
        }
    }

    public func shouldShutDown(at now: Duration) -> Bool {
        guard activeClientCount == 0, let idleSince else { return false }
        return now - idleSince >= idleTimeout
    }
}
