import Foundation
import STSAudio
@testable import STSTranslation
import Testing

@Suite struct VoiceModeControllerTests {
    @Test(arguments: [(false, true), (true, false), (false, false)])
    func stableVoiceRequiresBothTranscriptions(input: Bool, output: Bool) {
        let controller = VoiceModeController(
            inputTranscriptionEnabled: input,
            outputTranscriptionEnabled: output
        )

        #expect(controller.select(.stable) == .rejected(.transcriptionRequired))
        #expect(controller.stableVoiceAvailability
            == .unavailable(reason: .transcriptionRequired))
        #expect(!VoiceModeRejectionReason.transcriptionRequired.userMessage
            .localizedCaseInsensitiveContains("Gemini"))
        #expect(!VoiceModeRejectionReason.transcriptionRequired.userMessage
            .localizedCaseInsensitiveContains("IINA"))
    }

    @Test func manualSwitchQueuesUntilDialogueGap() {
        let controller = VoiceModeController(transcriptionEnabled: true)

        #expect(controller.select(.stable) == .queued(
            mode: .stable,
            reason: .userRequested
        ))
        #expect(controller.mode == .characterized)
        #expect(controller.dialogueGapReached() == .applied(
            mode: .stable,
            reason: .userRequested
        ))
        #expect(controller.mode == .stable)
    }

    @Test func disablingTranscriptionCancelsPendingStableWithExplicitReason() {
        let controller = VoiceModeController(transcriptionEnabled: true)
        _ = controller.select(.stable)

        #expect(controller.updateTranscriptionSettings(
            inputEnabled: false,
            outputEnabled: true
        ) == .cancelled(mode: .stable, reason: .transcriptionUnavailable))
        #expect(controller.pendingMode == nil)
        #expect(controller.stableVoiceAvailability
            == .unavailable(reason: .transcriptionRequired))
        #expect(controller.statusReason == .transcriptionUnavailable)
    }

    @Test func disablingTranscriptionWhileStableQueuesCharacterizedUntilGap() {
        let controller = VoiceModeController(transcriptionEnabled: true)
        _ = controller.select(.stable, isDialogueGap: true)

        #expect(controller.updateTranscriptionSettings(
            inputEnabled: true,
            outputEnabled: false
        ) == .queued(mode: .characterized, reason: .transcriptionUnavailable))
        #expect(controller.mode == .stable)
        #expect(controller.pendingMode == .characterized)
        #expect(controller.cacheVoiceMode == SystemVoiceRenderer.cacheVoiceMode)
        #expect(controller.dialogueGapReached() == .applied(
            mode: .characterized,
            reason: .transcriptionUnavailable
        ))
        #expect(controller.mode == .characterized)
        #expect(controller.cacheVoiceMode == .geminiNative)
    }

    @Test func restoringTranscriptionCancelsOnlySystemCharacterizedFallback() {
        let controller = VoiceModeController(transcriptionEnabled: true)
        _ = controller.select(.stable, isDialogueGap: true)
        _ = controller.updateTranscriptionSettings(inputEnabled: false, outputEnabled: true)

        #expect(controller.updateTranscriptionSettings(
            inputEnabled: true,
            outputEnabled: true
        ) == .cancelled(mode: .characterized, reason: .transcriptionRestored))
        #expect(controller.pendingMode == nil)
        #expect(controller.mode == .stable)
        #expect(controller.statusReason == .transcriptionRestored)

        _ = controller.select(.characterized)
        _ = controller.updateTranscriptionSettings(inputEnabled: false, outputEnabled: true)
        #expect(controller.updateTranscriptionSettings(
            inputEnabled: true,
            outputEnabled: true
        ) == .unchanged(mode: .stable))
        #expect(controller.pendingMode == .characterized)
        #expect(controller.statusReason == .transcriptionRestored)
    }

    @Test func automaticFallbackConsumesRawObservationsOnlyFromCharacterized() {
        let controller = VoiceModeController(transcriptionEnabled: true)

        #expect(controller.handle(.generationStarted(
            generationID: 1,
            firstResponseSequence: 1
        )) == [])

        #expect(controller.handle(response(1)) == [])
        #expect(controller.handle(response(2)) == [])
        _ = controller.handle(.outputTranscription(
            generationID: 1,
            responseSequence: 3,
            state: .final("中文"),
            at: .seconds(3)
        ))
        #expect(controller.handle(response(3)) == [
            .switchedToStableVoice(reason: .threeResponsesWithoutAudio),
        ])
        #expect(controller.mode == .stable)
        #expect(controller.statusReason
            == .objectiveAudioFailure(.threeResponsesWithoutAudio))
    }

    @Test func automaticFallbackWhileStableDoesNotClearPendingCharacterized() {
        let controller = VoiceModeController(transcriptionEnabled: true)
        _ = controller.select(.stable, isDialogueGap: true)
        _ = controller.select(.characterized)

        _ = controller.handle(.generationStarted(generationID: 1, firstResponseSequence: 1))

        #expect(controller.handle(.pcm(
            generationID: 1,
            responseSequence: 1,
            pcm: malformedPCM()
        )) == [])
        #expect(controller.handle(response(1)) == [.handleTranslationFailure(
            reason: .invalidPCMByteCount(3)
        )])
        #expect(controller.handle(.pcm(
            generationID: 1,
            responseSequence: 2,
            pcm: malformedPCM()
        )) == [])
        #expect(controller.handle(.outputTranscription(
            generationID: 1,
            responseSequence: 2,
            state: .partial("中文"),
            at: .zero
        )) == [])
        #expect(controller.handle(.outputTranscription(
            generationID: 1,
            responseSequence: 2,
            state: .final("中文"),
            at: .zero
        )) == [.noChange])
        #expect(controller.mode == .stable)
        #expect(controller.pendingMode == .characterized)
    }

    @Test func disabledTranscriptionMakesObjectiveFaultUseTranslationFailure() {
        let controller = VoiceModeController(
            inputTranscriptionEnabled: false,
            outputTranscriptionEnabled: true
        )

        _ = controller.handle(.generationStarted(generationID: 1, firstResponseSequence: 1))
        _ = controller.handle(.pcm(
            generationID: 1,
            responseSequence: 1,
            pcm: malformedPCM()
        ))

        #expect(controller.handle(.responseCompleted(
            generationID: 1,
            responseSequence: 1,
            at: .zero
        )) == [.handleTranslationFailure(reason: .invalidPCMByteCount(3))])
        #expect(controller.mode == .characterized)
    }

    @Test func cacheModeUsesTheExactFixedIdentifier() {
        let controller = VoiceModeController(transcriptionEnabled: true)
        #expect(controller.cacheVoiceMode == .geminiNative)
        _ = controller.select(.stable, isDialogueGap: true)
        #expect(controller.cacheVoiceMode == .stableSystem(
            identifier: SystemVoiceRenderer.stableVoiceIdentifier
        ))
    }
}

private func response(_ sequence: UInt64) -> AudioHealthObservation {
    .responseCompleted(
        generationID: 1,
        responseSequence: sequence,
        at: .seconds(Int64(sequence))
    )
}

private func malformedPCM() -> PCMObservation {
    PCMObservation(
        bytes: Data(repeating: 0, count: 3),
        sampleRate: 24_000,
        channelCount: 1,
        bitsPerSample: 16,
        at: .zero
    )
}
