import STSCore
import Testing

@Suite("GenerationGateTests")
struct GenerationGateTests {
    @Test func rejectsLateGeneration() {
        var gate = GenerationGate(initial: 4)

        #expect(gate.accept(GenerationStamped(generationID: 4, value: "current")))
        gate.advance(to: 5)
        #expect(!gate.accept(GenerationStamped(generationID: 4, value: "late")))
        #expect(gate.accept(GenerationStamped(generationID: 5, value: "current")))
    }

    @Test func generationNeverMovesBackward() {
        var gate = GenerationGate(initial: 4)

        gate.advance(to: 6)
        gate.advance(to: 5)

        #expect(gate.currentGenerationID == 6)
        #expect(!gate.accept(GenerationStamped(generationID: 5, value: "stale")))
    }
}
