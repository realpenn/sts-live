import STSModels
import Testing

@Suite struct ContentRouterTests {
    @Test(arguments: [
        (Score(speech: 0.8, singing: 0.56, humming: 0.1, music: 0.2), RouteKind.singing),
        (Score(speech: 0.8, singing: 0.2, humming: 0.1, music: 0.2), RouteKind.dialogue),
        (Score(speech: 0.49, singing: 0.2, humming: 0.1, music: 0.2), RouteKind.uncertain),
    ]) func exactRouteThresholds(score: Score, expected: RouteKind) {
        #expect(ContentRouter(calibration: .identity).route(vadActive: true, scores: [score]) == expected)
    }

    @Test func productionCalibrationIsFrozenFromTheDisjointDesignSet() {
        #expect(YAMNetVocalCalibration.production.kind == .linearClampWithMinimumHangover)
        #expect(YAMNetVocalCalibration.production.scale == 1.883_649_089_489_800_1)
        #expect(YAMNetVocalCalibration.production.singingHangoverWindows == 3)
        #expect(ContentRouter().requiredScoreCount == 5)
    }

    @Test func vocalCalibrationIsMonotonicClampedAndLeavesOtherScoresRaw() {
        let calibration = YAMNetVocalCalibration(scale: 0.001)
        let low = calibration.calibrated(
            Score(speech: 0.7, singing: 0.0002, humming: 0.0001, music: 0.8)
        )
        let high = calibration.calibrated(
            Score(speech: 0.7, singing: 0.0012, humming: 0.0004, music: 0.8)
        )

        #expect(low == Score(speech: 0.7, singing: 0.2, humming: 0.1, music: 0.8))
        #expect(high == Score(speech: 0.7, singing: 1.0, humming: 0.4, music: 0.8))
        #expect(low.singing < high.singing)
    }

    @Test func productionRouterAppliesCalibrationBeforeWrittenBoundaries() {
        let scale = YAMNetVocalCalibration.production.scale
        let singing = Score(speech: 0.9, singing: scale * 0.55, humming: 0, music: 0.1)
        let dialogue = Score(speech: 0.8, singing: scale * 0.34, humming: 0, music: 0.1)

        #expect(ContentRouter().route(vadActive: true, scores: [singing]) == .singing)
        #expect(ContentRouter().route(vadActive: true, scores: [dialogue]) == .dialogue)
        #expect(singing.singing == scale * 0.55)
    }

    @Test func singingHangoverBridgesOnlyTheConfiguredEvidenceDrop() {
        let router = ContentRouter(calibration: YAMNetVocalCalibration(
            scale: 1,
            singingHangoverWindows: 1
        ))
        let trigger = Score(speech: 0.1, singing: 0.6, humming: 0, music: 0.1)
        let drop = Score(speech: 0.8, singing: 0.1, humming: 0, music: 0.1)

        #expect(router.route(vadActive: true, scores: [trigger, drop]) == .singing)
        #expect(router.route(vadActive: true, scores: [trigger, drop, drop]) == .dialogue)
    }

    @Test func singingHasPriorityOverDialogue() {
        let score = Score(speech: 0.95, singing: 0.55, humming: 0, music: 0.1)

        #expect(ContentRouter(calibration: .identity).route(vadActive: true, scores: [score]) == .singing)
    }

    @Test func twoConsecutiveSingingStepsActivateAtPoint45() {
        let scores = [
            Score(speech: 0.9, singing: 0.45, humming: 0, music: 0.1),
            Score(speech: 0.9, singing: 0.2, humming: 0.45, music: 0.1),
        ]

        #expect(ContentRouter(calibration: .identity).route(vadActive: true, scores: scores) == .singing)
    }

    @Test func onePoint45SingingStepDoesNotActivate() {
        let score = Score(speech: 0.8, singing: 0.45, humming: 0.1, music: 0.1)

        #expect(ContentRouter(calibration: .identity).route(vadActive: true, scores: [score]) == .uncertain)
    }

    @Test func dialogueRequiresSingingAndHummingStrictlyBelowPoint35() {
        let score = Score(speech: 0.5, singing: 0.35, humming: 0.1, music: 0.1)

        #expect(ContentRouter(calibration: .identity).route(vadActive: true, scores: [score]) == .uncertain)
    }

    @Test func inactiveVADIsNonVocalUnlessSingingWins() {
        let nonVocal = Score(speech: 0.9, singing: 0.1, humming: 0.1, music: 0.8)
        let singing = Score(speech: 0.1, singing: 0.55, humming: 0.1, music: 0.8)

        let router = ContentRouter(calibration: .identity)
        #expect(router.route(vadActive: false, scores: [nonVocal]) == .nonVocal)
        #expect(router.route(vadActive: false, scores: [singing]) == .singing)
    }

    @Test func routedSegmentPreservesWrittenBoundaryAndGeneration() {
        let speech = SpeechSegment(start: 1.25, end: 2.5, generationID: UInt64.max)

        let routed = ContentRouter(calibration: .identity).route(
            segment: speech,
            scores: [Score(speech: 0.7, singing: 0.1, humming: 0.1, music: 0.1)]
        )

        #expect(routed == RoutedSegment(
            start: 1.25,
            end: 2.5,
            generationID: UInt64.max,
            kind: .dialogue
        ))
    }
}
