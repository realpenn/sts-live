@testable import STSTranslation
import Testing

@Suite struct AudioHealthMonitorTests {
    @Test(arguments: [
        HealthSignal.responsesWithoutPlayableAudio(count: 3),
        .transcriptWithoutPCM(seconds: 1.5),
        .pcmByteCount(3),
        .expectedOutputLevel(seconds: 1, dbfs: -61),
    ])
    func objectiveSignalsTriggerStableVoice(signal: HealthSignal) {
        #expect(AudioHealthMonitor().action(
            for: signal,
            transcript: "这是有效的中文转写"
        ) == .switchToStableVoice)
    }

    @Test(arguments: [
        HealthSignal.responsesWithoutPlayableAudio(count: 2),
        .transcriptWithoutPCM(seconds: 1.499),
        .pcmByteCount(4),
        .expectedOutputLevel(seconds: 0.999, dbfs: -61),
        .expectedOutputLevel(seconds: 1, dbfs: -60),
    ])
    func valuesInsideHealthyBoundaryDoNotTriggerFallback(signal: HealthSignal) {
        #expect(AudioHealthMonitor().action(
            for: signal,
            transcript: "中文"
        ) == .continueCharacterizedAudio)
    }

    @Test func pcmRequiresANonemptySixteenBitAlignedByteCount() {
        let monitor = AudioHealthMonitor()

        #expect(monitor.failure(for: .pcmByteCount(0)) == .invalidPCMByteCount(0))
        #expect(monitor.failure(for: .pcmByteCount(1)) == .invalidPCMByteCount(1))
        #expect(monitor.failure(for: .pcmByteCount(2)) == nil)
    }

    @Test func thresholdAndMoreSevereSilenceTrigger() {
        let monitor = AudioHealthMonitor()

        #expect(monitor.failure(
            for: .expectedOutputLevel(seconds: 1, dbfs: -60.001)
        ) == .silentExpectedOutput)
        #expect(monitor.failure(
            for: .expectedOutputLevel(seconds: 1.2, dbfs: -80)
        ) == .silentExpectedOutput)
    }

    @Test(arguments: [nil, "", "   \n", "hello", "123"])
    func invalidOrNonChineseTranscriptUsesTranslationFailureHandling(
        transcript: String?
    ) {
        #expect(AudioHealthMonitor().action(
            for: .responsesWithoutPlayableAudio(count: 3),
            transcript: transcript
        ) == .handleTranslationFailure)
    }

    @Test func legacyValidatedTranscriptFlagStillRequiresAnObjectiveFailure() {
        let monitor = AudioHealthMonitor()

        #expect(monitor.action(
            for: .threeResponsesWithoutAudio,
            hasTranscript: true
        ) == .switchToStableVoice)
        #expect(monitor.action(
            for: .responsesWithoutPlayableAudio(count: 2),
            hasTranscript: true
        ) == .continueCharacterizedAudio)
    }
}
