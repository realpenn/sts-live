import Foundation
@testable import STSTranslation
import Testing

@Suite struct AudioHealthMonitorTests {
    @Test func explicitMonotonicGenerationActivationDropsInactiveAndStaleObservations() {
        let monitor = AudioHealthMonitor()

        #expect(monitor.observe(complete(1, generationID: 8)) == [])
        #expect(monitor.observe(.generationStarted(generationID: 8, firstResponseSequence: 10)) == [])
        #expect(monitor.observe(complete(10, generationID: 8)) == [])
        #expect(monitor.observe(.generationStarted(generationID: 8, firstResponseSequence: 1)) == [])
        #expect(monitor.observe(complete(11, generationID: 8)) == [])
        #expect(monitor.observe(.generationStarted(generationID: 7, firstResponseSequence: 1)) == [])
        #expect(monitor.observe(complete(12, generationID: 7)) == [])
        #expect(monitor.observe(complete(12, generationID: 8)) == [incident(
            .threeResponsesWithoutAudio,
            .handleTranslationFailure
        )])

        #expect(monitor.observe(.generationStarted(generationID: 9, firstResponseSequence: 40)) == [])
        #expect(monitor.observe(complete(13, generationID: 8)) == [])
        #expect(monitor.observe(complete(40, generationID: 9)) == [])
    }

    @Test func completionsFoldByWatermarkInsteadOfArrivalOrder() {
        let monitor = startedMonitor()
        _ = monitor.observe(.pcm(generationID: 1, responseSequence: 2, pcm: playablePCM()))

        #expect(monitor.observe(complete(2)) == [])
        #expect(monitor.observe(complete(1)) == [])
        #expect(monitor.observe(complete(3)) == [])
        #expect(monitor.observe(complete(4)) == [])
        #expect(monitor.observe(complete(5)) == [incident(
            .threeResponsesWithoutAudio,
            .handleTranslationFailure
        )])

        let triple = startedMonitor()
        #expect(triple.observe(complete(3)) == [])
        #expect(triple.observe(complete(1)) == [])
        #expect(triple.observe(complete(2)) == [incident(
            .threeResponsesWithoutAudio,
            .handleTranslationFailure
        )])
        #expect(triple.observe(complete(2)) == [])
    }

    @Test func pcmRequiresExactGeminiFormatAndCompletionDoesNotInventPCM() {
        let cases: [(PCMObservation, AudioHealthFailure)] = [
            (PCMObservation(bytes: pcm16(), sampleRate: 16_000, channelCount: 1, bitsPerSample: 16, at: .zero),
             .invalidPCMFormat(sampleRate: 16_000, channelCount: 1, bitsPerSample: 16)),
            (PCMObservation(bytes: pcm16(), sampleRate: 24_000, channelCount: 2, bitsPerSample: 16, at: .zero),
             .invalidPCMFormat(sampleRate: 24_000, channelCount: 2, bitsPerSample: 16)),
            (PCMObservation(bytes: pcm16(), sampleRate: 24_000, channelCount: 1, bitsPerSample: 8, at: .zero),
             .invalidPCMFormat(sampleRate: 24_000, channelCount: 1, bitsPerSample: 8)),
            (PCMObservation(bytes: Data(repeating: 0, count: 3), sampleRate: 24_000, channelCount: 1, bitsPerSample: 16, at: .zero),
             .invalidPCMByteCount(3)),
            (PCMObservation(bytes: Data(), sampleRate: 24_000, channelCount: 1, bitsPerSample: 16, at: .zero),
             .invalidPCMByteCount(0)),
        ]
        for (pcm, failure) in cases {
            let monitor = startedMonitor()
            #expect(monitor.observe(.pcm(generationID: 1, responseSequence: 1, pcm: pcm)) == [])
            #expect(monitor.observe(complete(1)) == [incident(
                failure,
                .handleTranslationFailure
            )])
        }
    }

    @Test func malformedPCMDefersThenUsesLaterFinalChineseOnSameResponse() {
        let monitor = startedMonitor()
        #expect(monitor.observe(.pcm(
            generationID: 1,
            responseSequence: 1,
            pcm: malformedPCM()
        )) == [])
        #expect(monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 1,
            state: .partial("中文"),
            at: .milliseconds(100)
        )) == [])
        #expect(monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 1,
            state: .final("中文"),
            at: .milliseconds(200)
        )) == [incident(.invalidPCMByteCount(3), .switchToStableVoice)])
        #expect(monitor.observe(complete(1, at: .milliseconds(300))) == [])
    }

    @Test func firstMalformedPCMFactSurvivesLaterMalformedAndPlayableChunks() {
        let monitor = startedMonitor()
        _ = monitor.observe(.pcm(
            generationID: 1,
            responseSequence: 1,
            pcm: malformedPCM()
        ))
        _ = monitor.observe(.pcm(
            generationID: 1,
            responseSequence: 1,
            pcm: PCMObservation(
                bytes: Data(repeating: 0, count: 5),
                sampleRate: 24_000,
                channelCount: 1,
                bitsPerSample: 16,
                at: .milliseconds(10)
            )
        ))
        _ = monitor.observe(.pcm(
            generationID: 1,
            responseSequence: 1,
            pcm: playablePCM(at: .milliseconds(20))
        ))

        #expect(monitor.observe(final(1, at: .milliseconds(30))) == [
            incident(.invalidPCMByteCount(3), .switchToStableVoice),
        ])
        #expect(monitor.observe(complete(1, at: .milliseconds(40))) == [])
    }

    @Test func firstChinesePartialAnchorsDeadlineAndLaterTranscriptsDoNotRefreshIt() {
        let monitor = startedMonitor()
        #expect(monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 1,
            state: .partial("中文"),
            at: .zero
        )) == [])
        #expect(monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 1,
            state: .partial("中文继续"),
            at: .seconds(1)
        )) == [])
        #expect(monitor.observe(.timeAdvanced(generationID: 1, to: .milliseconds(1_500))) == [])
        #expect(monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 1,
            state: .final("中文"),
            at: .milliseconds(1_500)
        )) == [
            incident(.transcriptWithoutPCM, .switchToStableVoice),
        ])
    }

    @Test func timerBeforeLatePartialAndFinalUsesMonotonicCurrentTime() {
        let monitor = startedMonitor()
        #expect(monitor.observe(.timeAdvanced(generationID: 1, to: .seconds(2))) == [])
        #expect(monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 1,
            state: .partial("中文"),
            at: .zero
        )) == [])
        #expect(monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 1,
            state: .final("中文"),
            at: .zero
        )) == [incident(.transcriptWithoutPCM, .switchToStableVoice)])
    }

    @Test func completionBeforeFuturePartialDeadlineClassifiesOnlyWhenItExpires() {
        let monitor = startedMonitor()
        _ = monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 1,
            state: .partial("中文"),
            at: .zero
        ))
        #expect(monitor.observe(complete(1, at: .seconds(1))) == [])
        #expect(monitor.observe(.timeAdvanced(
            generationID: 1,
            to: .milliseconds(1_500)
        )) == [incident(.transcriptWithoutPCM, .handleTranslationFailure)])
    }

    @Test func pcmAtDeadlineSettlesFaultBeforeAudioAndEarlierPCMCancels() {
        let late = startedMonitor()
        _ = late.observe(final(1, at: .zero))
        #expect(late.observe(.pcm(
            generationID: 1,
            responseSequence: 1,
            pcm: playablePCM(at: .milliseconds(1_500))
        )) == [incident(.transcriptWithoutPCM, .switchToStableVoice)])
        #expect(late.observe(.timeAdvanced(generationID: 1, to: .seconds(2))) == [])

        let early = startedMonitor()
        _ = early.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 1,
            state: .partial("中文"),
            at: .zero
        ))
        _ = early.observe(.timeAdvanced(generationID: 1, to: .seconds(2)))
        #expect(early.observe(.pcm(
            generationID: 1,
            responseSequence: 1,
            pcm: playablePCM(at: .milliseconds(1_499))
        )) == [])
        #expect(early.observe(final(1, at: .seconds(2))) == [])
    }

    @Test func missingAudioRunCanUpgradeTranslationFailureButNeverRepeatsStableSwitch() {
        let monitor = startedMonitor()
        _ = monitor.observe(complete(1))
        _ = monitor.observe(complete(2))
        #expect(monitor.observe(complete(3)) == [incident(
            .threeResponsesWithoutAudio,
            .handleTranslationFailure
        )])
        _ = monitor.observe(final(4, at: .seconds(100)))
        #expect(monitor.observe(complete(4)) == [incident(
            .threeResponsesWithoutAudio,
            .switchToStableVoice
        )])
        _ = monitor.observe(final(5, at: .seconds(100)))
        #expect(monitor.observe(complete(5)) == [])

        _ = monitor.observe(.pcm(generationID: 1, responseSequence: 6, pcm: playablePCM()))
        #expect(monitor.observe(complete(6)) == [])
        #expect(monitor.observe(complete(7)) == [])
    }

    @Test func lateFinalFromResetMissingRunCannotUpgradeCurrentRun() {
        let monitor = startedMonitor()
        _ = monitor.observe(complete(1))
        _ = monitor.observe(complete(2))
        _ = monitor.observe(complete(3))
        _ = monitor.observe(.pcm(generationID: 1, responseSequence: 4, pcm: playablePCM()))
        _ = monitor.observe(complete(4))
        _ = monitor.observe(complete(5))
        _ = monitor.observe(complete(6))
        #expect(monitor.observe(complete(7)) == [incident(
            .threeResponsesWithoutAudio,
            .handleTranslationFailure
        )])

        #expect(monitor.observe(final(1, at: .seconds(100))) == [])
        _ = monitor.observe(final(8, at: .seconds(100)))
        #expect(monitor.observe(complete(8)) == [incident(
            .threeResponsesWithoutAudio,
            .switchToStableVoice
        )])
    }

    @Test func silenceRequiresContiguousIdentityAndResetsOnGapOverlapVadAndResponseChange() {
        let monitor = startedMonitor()
        _ = monitor.observe(.pcm(
            generationID: 1,
            responseSequence: 1,
            pcm: playablePCM()
        ))
        #expect(monitor.observe(level(response: 1, segment: 9, start: 0, duration: 400)) == [])
        #expect(monitor.observe(level(response: 1, segment: 9, start: 400, duration: 600)) == [
            incident(.silentExpectedOutput, .switchToStableVoice),
        ])
        #expect(monitor.observe(level(response: 1, segment: 9, start: 1_000, duration: 500)) == [])

        _ = monitor.observe(.expectedSpeechGap(generationID: 1))
        #expect(monitor.observe(level(response: 1, segment: 9, start: 1_500, duration: 600)) == [])
        #expect(monitor.observe(level(response: 1, segment: 9, start: 2_200, duration: 500)) == [])
        #expect(monitor.observe(level(response: 1, segment: 9, start: 2_700, duration: 500)) == [
            incident(.silentExpectedOutput, .switchToStableVoice),
        ])

        _ = monitor.observe(.pcm(
            generationID: 1,
            responseSequence: 2,
            pcm: playablePCM()
        ))
        #expect(monitor.observe(level(response: 2, segment: 9, start: 0, duration: 600)) == [])
        #expect(monitor.observe(level(response: 2, segment: 10, start: 600, duration: 500)) == [])
        #expect(monitor.observe(level(response: 2, segment: 10, start: 1_100, duration: 500, dbfs: -60)) == [])
        #expect(monitor.observe(level(response: 2, segment: 10, start: 1_600, duration: 600)) == [])
    }

    @Test func silenceUsesFinalOnlyAndHandlesInfinityAndInvalidSamples() {
        let monitor = startedMonitor()
        #expect(monitor.observe(level(
            response: 1,
            segment: 1,
            start: 0,
            duration: 1_000,
            transcript: .partial("中文")
        )) == [])
        #expect(monitor.observe(final(1, at: .seconds(1))) == [
            incident(.silentExpectedOutput, .switchToStableVoice),
        ])

        let invalid = startedMonitor()
        for (duration, dbfs): (Int64, Double) in [
            (0, -80), (-1, -80), (500, .nan), (500, .infinity),
        ] {
            #expect(invalid.observe(level(
                response: 1, segment: 1, start: 0, duration: duration, dbfs: dbfs
            )) == [])
        }
        #expect(invalid.observe(level(
            response: 1, segment: 1, start: 0, duration: 1_000, dbfs: -.infinity
        )) == [incident(.silentExpectedOutput, .switchToStableVoice)])
    }

    @Test func responseStateIsBoundedAcrossLongSessions() {
        let monitor = startedMonitor()
        for sequence in UInt64(1)...2_000 {
            _ = monitor.observe(.pcm(
                generationID: 1,
                responseSequence: sequence,
                pcm: playablePCM()
            ))
            _ = monitor.observe(complete(sequence))
        }
        #expect(monitor.debugTrackedResponseCount <= 256)
    }

    @Test func strictCompletionBarrierRejectsLatePCMBeforeAndAfterWatermarkFold() {
        let folded = startedMonitor()
        _ = folded.observe(complete(1))
        #expect(folded.observe(.pcm(
            generationID: 1,
            responseSequence: 1,
            pcm: playablePCM(at: .zero)
        )) == [])
        _ = folded.observe(complete(2))
        #expect(folded.observe(complete(3)) == [incident(
            .threeResponsesWithoutAudio,
            .handleTranslationFailure
        )])

        let buffered = startedMonitor()
        _ = buffered.observe(complete(2))
        #expect(buffered.observe(.pcm(
            generationID: 1,
            responseSequence: 2,
            pcm: playablePCM(at: .zero)
        )) == [])
        _ = buffered.observe(complete(1))
        #expect(buffered.observe(complete(3)) == [incident(
            .threeResponsesWithoutAudio,
            .handleTranslationFailure
        )])
    }

    @Test func futureWindowOverflowIsObservableAndRebasesWatermark() {
        let monitor = startedMonitor()
        #expect(monitor.observe(complete(256, at: .zero)) == [])
        #expect(monitor.observe(complete(257, at: .zero)) == [incident(
            .observationWindowOverflow,
            .handleTranslationFailure
        )])
        #expect(monitor.observe(complete(258, at: .zero)) == [])
        #expect(monitor.observe(complete(259, at: .zero)) == [incident(
            .threeResponsesWithoutAudio,
            .handleTranslationFailure
        )])
        #expect(monitor.debugTrackedResponseCount <= 256)
    }

    @Test func unresolvedDeadlineSurvivesMoreThanTwoHundredFiftySixCompletions() {
        let monitor = startedMonitor()
        _ = monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 1,
            state: .partial("中文"),
            at: .seconds(1_000)
        ))
        for sequence in UInt64(1)...257 {
            _ = monitor.observe(complete(sequence, at: .zero))
        }
        #expect(monitor.debugTrackedResponseCount <= 256)
        #expect(monitor.observe(.timeAdvanced(
            generationID: 1,
            to: .milliseconds(1_001_500)
        )) == [incident(.transcriptWithoutPCM, .handleTranslationFailure)])
    }

    @Test func totalResponseCapacityOverflowIsObservable() {
        let monitor = startedMonitor()
        for sequence in UInt64(1)...128 {
            _ = monitor.observe(.outputTranscription(
                generationID: 1,
                responseSequence: sequence,
                state: .partial("中文"),
                at: .seconds(1_000)
            ))
            _ = monitor.observe(complete(sequence, at: .zero))
        }
        for sequence in UInt64(129)...256 {
            _ = monitor.observe(.outputTranscription(
                generationID: 1,
                responseSequence: sequence,
                state: .partial("中文"),
                at: .seconds(1_000)
            ))
        }
        #expect(monitor.debugTrackedResponseCount == 256)
        #expect(monitor.observe(.outputTranscription(
            generationID: 1,
            responseSequence: 257,
            state: .partial("中文"),
            at: .seconds(1_000)
        )) == [incident(.observationWindowOverflow, .handleTranslationFailure)])
        #expect(monitor.debugTrackedResponseCount <= 256)
    }

    @Test func pureThresholdHelperHandlesObjectiveNumericEdges() {
        let monitor = AudioHealthMonitor()
        #expect(monitor.failure(for: .transcriptWithoutPCM(seconds: 1.499)) == nil)
        #expect(monitor.failure(for: .transcriptWithoutPCM(seconds: 1.5)) == .transcriptWithoutPCM)
        #expect(monitor.failure(for: .expectedOutputLevel(seconds: 1, dbfs: -60)) == nil)
        #expect(monitor.failure(for: .expectedOutputLevel(seconds: 1, dbfs: -.infinity)) == .silentExpectedOutput)
    }
}

private func startedMonitor() -> AudioHealthMonitor {
    let monitor = AudioHealthMonitor()
    _ = monitor.observe(.generationStarted(generationID: 1, firstResponseSequence: 1))
    return monitor
}

private func complete(
    _ sequence: UInt64,
    generationID: UInt64 = 1,
    at: Duration? = nil
) -> AudioHealthObservation {
    .responseCompleted(
        generationID: generationID,
        responseSequence: sequence,
        at: at ?? .seconds(Int64(sequence))
    )
}

private func final(_ sequence: UInt64, at: Duration) -> AudioHealthObservation {
    .outputTranscription(
        generationID: 1,
        responseSequence: sequence,
        state: .final("中文"),
        at: at
    )
}

private func pcm16() -> Data { Data([0, 0, 1, 0]) }

private func playablePCM(at: Duration = .zero) -> PCMObservation {
    PCMObservation(
        bytes: pcm16(), sampleRate: 24_000, channelCount: 1, bitsPerSample: 16, at: at
    )
}

private func malformedPCM(at: Duration = .zero) -> PCMObservation {
    PCMObservation(
        bytes: Data(repeating: 0, count: 3),
        sampleRate: 24_000,
        channelCount: 1,
        bitsPerSample: 16,
        at: at
    )
}

private func level(
    response: UInt64,
    segment: UInt64,
    start: Int64,
    duration: Int64,
    transcript: TranscriptionState = .final("中文"),
    dbfs: Double = -80
) -> AudioHealthObservation {
    .expectedSpeechLevel(
        generationID: 1,
        responseSequence: response,
        segmentID: segment,
        start: .milliseconds(start),
        duration: .milliseconds(duration),
        outputTranscription: transcript,
        dbfs: dbfs
    )
}

private func incident(
    _ failure: AudioHealthFailure,
    _ action: AudioHealthAction
) -> AudioHealthIncident {
    AudioHealthIncident(failure: failure, action: action)
}
