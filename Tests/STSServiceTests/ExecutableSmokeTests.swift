import STSCore
import STSProtocol
import Testing

@Test func moduleVersionsAreStable() {
    #expect(STSProtocolVersion.current == 1)
    #expect(STSCoreVersion.current == 1)
}
