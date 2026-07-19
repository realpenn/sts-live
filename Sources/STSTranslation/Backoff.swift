import Foundation

public struct ReconnectBackoff: Equatable, Sendable {
    public init() {}

    public func delay(_ retry: Int) -> Duration {
        let schedule: [Duration] = [
            .milliseconds(250),
            .milliseconds(500),
            .seconds(1),
            .seconds(2),
            .seconds(4),
        ]
        return schedule[min(max(0, retry), schedule.count - 1)]
    }
}
