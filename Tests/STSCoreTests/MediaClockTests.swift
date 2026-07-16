import STSCore
import STSProtocol
import Testing

@Suite("MediaClockTests")
struct MediaClockTests {
    @Test(arguments: [
        (0.079, DriftAction.none),
        (0.080, DriftAction.smooth),
        (0.250, DriftAction.smooth),
        (0.501, DriftAction.relocate),
        (-0.501, DriftAction.relocate),
    ])
    func driftThresholds(delta: Double, expected: DriftAction) {
        var clock = MediaClock()

        #expect(clock.observe(deltaSeconds: delta) == expected)
    }

    @Test func twoConsecutiveLargeDriftsRelocate() {
        var clock = MediaClock()

        #expect(clock.observe(deltaSeconds: 0.251) == .smooth)
        #expect(clock.observe(deltaSeconds: 0.251) == .relocate)
    }

    @Test func smallObservationBreaksLargeDriftSequence() {
        var clock = MediaClock()

        #expect(clock.observe(deltaSeconds: 0.251) == .smooth)
        #expect(clock.observe(deltaSeconds: 0.020) == .none)
        #expect(clock.observe(deltaSeconds: 0.251) == .smooth)
    }

    @Test func sampleCursorAdvancesFromExternalMediaAnchor() throws {
        var clock = MediaClock()
        clock.anchor(
            MediaAnchor(mediaTime: 12.5, generationID: 7),
            sampleCursor: 48_000
        )

        let mediaTime = try #require(clock.mediaTime(
            at: 96_000,
            sampleRate: 48_000,
            generationID: 7
        ))
        #expect(mediaTime == 13.5)
        #expect(clock.mediaTime(
            at: 96_000,
            sampleRate: 48_000,
            generationID: 6
        ) == nil)
    }

    @Test func lateGenerationCannotReplaceCurrentAnchor() throws {
        var clock = MediaClock()
        let acceptedCurrent = clock.anchor(
            MediaAnchor(mediaTime: 20, generationID: 8),
            sampleCursor: 48_000
        )
        let acceptedLate = clock.anchor(
            MediaAnchor(mediaTime: 5, generationID: 7),
            sampleCursor: 48_000
        )
        #expect(acceptedCurrent)
        #expect(!acceptedLate)

        let mediaTime = try #require(clock.mediaTime(
            at: 96_000,
            sampleRate: 48_000,
            generationID: 8
        ))
        #expect(mediaTime == 21)
    }
}
