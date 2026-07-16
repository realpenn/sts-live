import STSCore
import Testing

@Suite("SessionStateMachineTests")
struct SessionStateMachineTests {
    @Test func lowWatermarkProtectsAndTimeoutDegrades() throws {
        var machine = SessionStateMachine(targetSeconds: 8, lowSeconds: 3)

        #expect(try machine.handle(.enable) == .enter(.connecting))
        #expect(try machine.handle(.connected) == .enter(.prebuffering))
        #expect(try machine.handle(.coverage(.init(chinese: 8, bed: 9))) == .ready)
        #expect(try machine.handle(.coverage(.init(chinese: 2.9, bed: 7))) == .requestPause)
        #expect(try machine.handle(.protectionElapsed(seconds: 15)) == .degradeToOriginal)
        #expect(machine.state == .originalFallback)
    }

    @Test func commonCoverageUsesTheLowerStream() throws {
        var machine = SessionStateMachine(targetSeconds: 8, lowSeconds: 3)
        _ = try machine.handle(.enable)
        _ = try machine.handle(.connected)

        #expect(try machine.handle(.coverage(.init(chinese: 9, bed: 7.9))) == .none)
        #expect(machine.state == .prebuffering)
        #expect(try machine.handle(.coverage(.init(chinese: 9, bed: 8))) == .ready)
    }

    @Test func protectionRequiresTargetWatermarkToResume() throws {
        var machine = SessionStateMachine(targetSeconds: 8, lowSeconds: 3)
        _ = try machine.handle(.enable)
        _ = try machine.handle(.connected)
        _ = try machine.handle(.coverage(.init(chinese: 8, bed: 8)))
        _ = try machine.handle(.coverage(.init(chinese: 2, bed: 8)))

        #expect(try machine.handle(.coverage(.init(chinese: 7.9, bed: 9))) == .none)
        #expect(machine.state == .protectionPaused)
        #expect(try machine.handle(.coverage(.init(chinese: 8, bed: 9))) == .ready)
        #expect(machine.state == .synchronized)
    }

    @Test func illegalTransitionReturnsStableError() {
        var machine = SessionStateMachine(targetSeconds: 8, lowSeconds: 3)

        do {
            _ = try machine.handle(.connected)
            Issue.record("Expected an invalid-transition error")
        } catch let error as SessionStateMachineError {
            #expect(error == .invalidTransition(from: .off, event: .connected))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
