public struct GenerationStamped<Value: Sendable>: Sendable {
    public let generationID: UInt64
    public let value: Value

    public init(generationID: UInt64, value: Value) {
        self.generationID = generationID
        self.value = value
    }
}

extension GenerationStamped: Equatable where Value: Equatable {}

public struct GenerationGate: Equatable, Sendable {
    public private(set) var currentGenerationID: UInt64

    public init(initial: UInt64) {
        currentGenerationID = initial
    }

    public func accept<Value>(_ stamped: GenerationStamped<Value>) -> Bool {
        stamped.generationID == currentGenerationID
    }

    public mutating func advance(to generationID: UInt64) {
        currentGenerationID = max(currentGenerationID, generationID)
    }
}
