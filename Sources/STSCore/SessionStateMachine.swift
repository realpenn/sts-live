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
    case disable
    case connected
    case coverage(BufferCoverage)
    case userPause
    case userResume
    case seek
    case relocationPrepared
    case serviceFailure
    case protectionElapsed(seconds: Double)
    case fallbackRecovery(coverage: BufferCoverage, isSafeGap: Bool)
}

public enum SessionTransition: Equatable, Sendable {
    case none
    case enter(SessionState)
    case ready
    case requestPause
    case requestResume
    case relocate
    case degradeToOriginal
    case restoreDubbing
    case disableDubbing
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
        case (.off, .disable):
            return .none

        case (_, .disable):
            state = .off
            return .disableDubbing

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

        case (.connecting, .serviceFailure),
             (.prebuffering, .serviceFailure),
             (.synchronized, .serviceFailure),
             (.userPaused, .serviceFailure):
            state = .protectionPaused
            return .requestPause

        case (.protectionPaused, .serviceFailure),
             (.originalFallback, .serviceFailure):
            return .none

        case let (.protectionPaused, .protectionElapsed(seconds)):
            guard seconds >= 15 else { return .none }
            state = .originalFallback
            return .degradeToOriginal

        case (.synchronized, .userPause):
            return enter(.userPaused)

        case (.userPaused, .userResume):
            state = .synchronized
            return .requestResume

        case (.off, .seek):
            throw SessionStateMachineError.invalidTransition(from: state, event: event)

        case (_, .seek):
            state = .relocating
            return .relocate

        case (.relocating, .relocationPrepared):
            return enter(.prebuffering)

        case let (.originalFallback, .fallbackRecovery(coverage, isSafeGap)):
            guard isSafeGap, coverage.common >= targetSeconds else { return .none }
            state = .synchronized
            return .restoreDubbing

        default:
            throw SessionStateMachineError.invalidTransition(from: state, event: event)
        }
    }

    private mutating func enter(_ newState: SessionState) -> SessionTransition {
        state = newState
        return .enter(newState)
    }
}
