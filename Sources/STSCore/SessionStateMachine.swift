public struct BufferCoverage: Equatable, Sendable {
    public let chinese: Double
    public let bed: Double

    public var common: Double { min(chinese, bed) }

    public init(chinese: Double, bed: Double) {
        self.chinese = chinese
        self.bed = bed
    }
}

public enum SessionState: Equatable, Sendable {
    case off
    case connecting
    case prebuffering
    case synchronized
    case userPaused
    case relocating
    case protectionPaused
    case originalFallback
}

public enum SessionEvent: Equatable, Sendable {
    case enable
    case connected
    case coverage(BufferCoverage)
    case protectionElapsed(seconds: Double)
}

public enum SessionTransition: Equatable, Sendable {
    case none
    case enter(SessionState)
    case ready
    case requestPause
    case degradeToOriginal
}

public enum SessionStateMachineError: Error, Equatable, Sendable {
    case invalidTransition(from: SessionState, event: SessionEvent)
}

public struct SessionStateMachine: Sendable {
    public private(set) var state: SessionState
    public let targetSeconds: Double
    public let lowSeconds: Double

    public init(
        targetSeconds: Double,
        lowSeconds: Double,
        initialState: SessionState = .off
    ) {
        self.targetSeconds = targetSeconds
        self.lowSeconds = lowSeconds
        state = initialState
    }

    public mutating func handle(_ event: SessionEvent) throws -> SessionTransition {
        switch (state, event) {
        case (.off, .enable):
            return enter(.connecting)

        case (.connecting, .connected):
            return enter(.prebuffering)

        case let (.prebuffering, .coverage(coverage)):
            guard coverage.common >= targetSeconds else { return .none }
            state = .synchronized
            return .ready

        case let (.synchronized, .coverage(coverage)):
            guard coverage.common < lowSeconds else { return .none }
            state = .protectionPaused
            return .requestPause

        case let (.protectionPaused, .coverage(coverage)):
            guard coverage.common >= targetSeconds else { return .none }
            state = .synchronized
            return .ready

        case let (.protectionPaused, .protectionElapsed(seconds)):
            guard seconds >= 15 else { return .none }
            state = .originalFallback
            return .degradeToOriginal

        default:
            throw SessionStateMachineError.invalidTransition(from: state, event: event)
        }
    }

    private mutating func enter(_ newState: SessionState) -> SessionTransition {
        state = newState
        return .enter(newState)
    }
}
