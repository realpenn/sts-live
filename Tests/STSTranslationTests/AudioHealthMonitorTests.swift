import Foundation
@testable import STSTranslation
import Testing

@Suite struct AudioHealthMonitorTests {
    @Test func threeConsecutiveCompleteResponsesWithoutPlayablePCMTriggerAndPlayableResets() {
        let monitor = AudioHealthMonitor()

        #expect(monitor.observe(response(1, pcm: Data())) == [])
        #expect(monitor.observe(response(2, pcm: Data())) == [])
        #expect(monitor.observe(response(3, pcm: Data())) == [incident(
            .threeResponsesWithoutAudio,
            .switchToStableVoice
        )])
        #expect(monitor.observe(response(4, pcm: pcm16())) == [])
        #expect(monitor.observe(response(5, pcm: Data())) == [])
        #expect(monitor.observe(response(6, pcm: Data())) == [])
        #expect(monitor.observe(response(7, pcm: Data())) == [incident(
            .threeResponsesWithoutAudio,
            .switchToStableVoice
        )])
    }

    @Test func transcriptDeadlineIsAssociatedWithTheSameResponseAndUsesExactBoundary() {
        let monitor = AudioHealthMonitor()

        #expect(monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 10,
            state: .final("中文"),
            at: .zero
        )) == [])
        #expect(monitor.observe(.timeAdvanced(
            generationID: 1,
            to: .milliseconds(1_499)
        )) == [])
        #expect(monitor.observe(.pcm(
            generationID: 1,
            responseSequence: 11,
            bytes: pcm16(),
            at: .milliseconds(1_499)
        )) == [])
        #expect(monitor.observe(.timeAdvanced(
            generationID: 1,
            to: .milliseconds(1_500)
        )) == [incident(.transcriptWithoutPCM, .switchToStableVoice)])
    }

    @Test func sameResponsePCMBeforeDeadlineCancelsTranscriptFault() {
        let monitor = AudioHealthMonitor()

        _ = monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 9,
            state: .final("中文"),
            at: .zero
        ))
        _ = monitor.observe(.pcm(
            generationID: 1,
            responseSequence: 9,
            bytes: pcm16(),
            at: .seconds(1)
        ))
        #expect(monitor.observe(.timeAdvanced(
            generationID: 1,
            to: .seconds(2)
        )) == [])
    }

    @Test func oddPCMIsRejectedOnceAndUsesSameResponseTranscript() {
        let monitor = AudioHealthMonitor()
        _ = monitor.observe(.outputTranscription(
            generationID: 2,
            responseSequence: 4,
            state: .final("中文"),
            at: .zero
        ))

        #expect(monitor.observe(.pcm(
            generationID: 2,
            responseSequence: 4,
            bytes: Data(repeating: 0, count: 3),
            at: .zero
        )) == [incident(.invalidPCMByteCount(3), .switchToStableVoice)])
        #expect(monitor.observe(.pcm(
            generationID: 2,
            responseSequence: 4,
            bytes: Data(repeating: 0, count: 3),
            at: .zero
        )) == [])
    }

    @Test func silenceAccumulatesResetsAtMinusSixtyAndAcceptsNegativeInfinity() {
        let monitor = AudioHealthMonitor()
        let transcript = TranscriptionState.final("中文")

        #expect(monitor.observe(.expectedSpeechLevel(
            generationID: 3,
            outputTranscription: transcript,
            duration: .milliseconds(400),
            dbfs: -61
        )) == [])
        #expect(monitor.observe(.expectedSpeechLevel(
            generationID: 3,
            outputTranscription: transcript,
            duration: .milliseconds(600),
            dbfs: -61
        )) == [incident(.silentExpectedOutput, .switchToStableVoice)])
        #expect(monitor.observe(.expectedSpeechLevel(
            generationID: 3,
            outputTranscription: transcript,
            duration: .seconds(1),
            dbfs: -80
        )) == [])
        #expect(monitor.observe(.expectedSpeechLevel(
            generationID: 3,
            outputTranscription: transcript,
            duration: .milliseconds(1),
            dbfs: -60
        )) == [])
        #expect(monitor.observe(.expectedSpeechLevel(
            generationID: 3,
            outputTranscription: transcript,
            duration: .seconds(1),
            dbfs: -.infinity
        )) == [incident(.silentExpectedOutput, .switchToStableVoice)])
    }

    @Test func invalidLevelsAndDurationsDoNotCreateHealthFaults() {
        let monitor = AudioHealthMonitor()
        let transcript = TranscriptionState.final("中文")

        for (duration, dbfs) in [
            (Duration.zero, -80.0),
            (Duration.milliseconds(-1), -80.0),
            (Duration.seconds(2), Double.nan),
            (Duration.seconds(2), Double.infinity),
        ] {
            #expect(monitor.observe(.expectedSpeechLevel(
                generationID: 4,
                outputTranscription: transcript,
                duration: duration,
                dbfs: dbfs
            )) == [])
        }
    }

    @Test func generationChangeResetsCountersDeadlinesAndDeduplication() {
        let monitor = AudioHealthMonitor()
        _ = monitor.observe(response(1, generationID: 7, pcm: Data()))
        _ = monitor.observe(response(2, generationID: 7, pcm: Data()))
        _ = monitor.observe(.outputTranscription(
            generationID: 7,
            responseSequence: 8,
            state: .final("中文"),
            at: .zero
        ))

        #expect(monitor.observe(response(1, generationID: 8, pcm: Data())) == [])
        #expect(monitor.observe(.timeAdvanced(
            generationID: 8,
            to: .seconds(2)
        )) == [])
        #expect(monitor.observe(response(2, generationID: 8, pcm: Data())) == [])
        #expect(monitor.observe(response(3, generationID: 8, pcm: Data())) == [incident(
            .threeResponsesWithoutAudio,
            .switchToStableVoice
        )])
    }

    @Test func invalidChineseTranscriptReturnsTranslationFailureAction() {
        let monitor = AudioHealthMonitor()

        #expect(monitor.observe(response(
            1,
            transcript: .final("only latin"),
            pcm: Data(repeating: 0, count: 3)
        )) == [incident(.invalidPCMByteCount(3), .handleTranslationFailure)])
    }

    @Test func pureThresholdHelperHandlesObjectiveNumericEdges() {
        let monitor = AudioHealthMonitor()

        #expect(monitor.failure(for: .transcriptWithoutPCM(seconds: 1.499)) == nil)
        #expect(monitor.failure(for: .transcriptWithoutPCM(seconds: 1.5))
            == .transcriptWithoutPCM)
        #expect(monitor.failure(for: .expectedOutputLevel(seconds: 1, dbfs: -60)) == nil)
        #expect(monitor.failure(for: .expectedOutputLevel(seconds: 1, dbfs: -.infinity))
            == .silentExpectedOutput)
        #expect(monitor.failure(for: .expectedOutputLevel(seconds: .nan, dbfs: -80)) == nil)
        #expect(monitor.failure(for: .expectedOutputLevel(seconds: 1, dbfs: .infinity)) == nil)
    }
}

private func response(
    _ sequence: UInt64,
    generationID: UInt64 = 1,
    transcript: TranscriptionState = .final("中文"),
    pcm: Data
) -> AudioHealthObservation {
    .responseCompleted(
        generationID: generationID,
        responseSequence: sequence,
        outputTranscription: transcript,
        pcm: pcm,
        at: .seconds(Int64(sequence))
    )
}

private func pcm16() -> Data {
    Data([0, 0, 1, 0])
}

private func incident(
    _ failure: AudioHealthFailure,
    _ action: AudioHealthAction
) -> AudioHealthIncident {
    AudioHealthIncident(failure: failure, action: action)
}
