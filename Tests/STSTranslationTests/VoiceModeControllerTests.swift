import STSAudio
@testable import STSTranslation
import Testing

@Suite struct VoiceModeControllerTests {
    @Test(arguments: [
        (false, true),
        (true, false),
        (false, false),
    ])
    func stableVoiceRequiresBothTranscriptions(
        inputEnabled: Bool,
        outputEnabled: Bool
    ) {
        let controller = VoiceModeController(
            inputTranscriptionEnabled: inputEnabled,
            outputTranscriptionEnabled: outputEnabled
        )

        #expect(controller.select(.stable) == .rejected(.transcriptionRequired))
        #expect(controller.stableVoiceAvailability == .unavailable(
            reason: .transcriptionRequired
        ))
        #expect(!VoiceModeRejectionReason.transcriptionRequired.userMessage
            .localizedCaseInsensitiveContains("Gemini"))
        #expect(!VoiceModeRejectionReason.transcriptionRequired.userMessage
            .localizedCaseInsensitiveContains("IINA"))
    }

    @Test func convenienceTranscriptionSettingRejectsStableVoiceWhenDisabled() {
        #expect(VoiceModeController(transcriptionEnabled: false).select(.stable)
            == .rejected(.transcriptionRequired))
    }

    @Test func manualSwitchWaitsForTheNextLocalVADDialogueGap() {
        let controller = VoiceModeController(transcriptionEnabled: true)

        #expect(controller.select(.stable) == .queued(
            mode: .stable,
            reason: .userRequested
        ))
        #expect(controller.mode == .characterized)
        #expect(controller.pendingMode == .stable)
        #expect(controller.dialogueGapReached() == .applied(
            mode: .stable,
            reason: .userRequested
        ))
        #expect(controller.mode == .stable)
        #expect(controller.pendingMode == nil)
    }

    @Test func manualSwitchAtAnExistingDialogueGapAppliesImmediately() {
        let controller = VoiceModeController(transcriptionEnabled: true)

        #expect(controller.select(.stable, isDialogueGap: true) == .applied(
            mode: .stable,
            reason: .userRequested
        ))
        #expect(controller.mode == .stable)
    }

    @Test func objectiveFailureWithValidTranscriptSwitchesAndReportsExactReason() {
        let controller = VoiceModeController(transcriptionEnabled: true)

        #expect(controller.handle(
            .transcriptWithoutPCM(seconds: 1.5),
            transcript: "中文输出"
        ) == .switchedToStableVoice(reason: .transcriptWithoutPCM))
        #expect(controller.mode == .stable)
        #expect(controller.statusReason == .objectiveAudioFailure(.transcriptWithoutPCM))
    }

    @Test func objectiveFailureWithoutValidTranscriptReturnsTranslationFaultAction() {
        let controller = VoiceModeController(transcriptionEnabled: true)

        #expect(controller.handle(
            .pcmByteCount(3),
            transcript: ""
        ) == .handleTranslationFailure(reason: .invalidPCMByteCount(3)))
        #expect(controller.mode == .characterized)
        #expect(controller.statusReason == .translationFailure(.invalidPCMByteCount(3)))
    }

    @Test func disabledTranscriptionCannotBeBypassedByAnAutomaticSignal() {
        let controller = VoiceModeController(
            inputTranscriptionEnabled: false,
            outputTranscriptionEnabled: true
        )

        #expect(controller.handle(
            .expectedOutputLevel(seconds: 1, dbfs: -61),
            transcript: "中文"
        ) == .handleTranslationFailure(reason: .silentExpectedOutput))
        #expect(controller.mode == .characterized)
    }

    @Test func voiceModeMapsExactlyToExistingCacheVoiceModes() {
        let controller = VoiceModeController(transcriptionEnabled: true)

        #expect(controller.cacheVoiceMode == .geminiNative)
        _ = controller.select(.stable, isDialogueGap: true)
        #expect(controller.cacheVoiceMode == .stableSystem(
            identifier: SystemVoiceRenderer.stableVoiceIdentifier
        ))
        #expect(!SystemVoiceRenderer.stableVoiceIdentifier.isEmpty)
    }
}
