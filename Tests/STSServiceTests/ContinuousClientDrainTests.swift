import Foundation
@testable import STSService
import STSTranslation
import Testing

@Suite("ContinuousClientDrainTests")
struct ContinuousClientDrainTests {
    private let policy = ContinuousClientDrainPolicy(
        firstOutputDeadline: .seconds(8),
        quietPeriod: .seconds(1),
        failureDeadline: .seconds(15)
    )

    @Test func delayedFirstOutputCannotBecomeAnEmptyCompletion() throws {
        var drain = ContinuousClientDrain(
            generationID: 7,
            segmentID: 701,
            startedAt: .zero,
            policy: policy
        )

        #expect(try drain.result(at: .milliseconds(751)) == nil)
        try drain.observe(output(pcm: Data([0, 0]), sequence: 1), at: .milliseconds(800))
        #expect(try drain.result(at: .milliseconds(801)) == nil)
        #expect(try drain.result(at: .milliseconds(1_800)) == Data([0, 0]))
    }

    @Test func everyRelevantOutputResetsTheClientQuietWindow() throws {
        var drain = ContinuousClientDrain(
            generationID: 7,
            segmentID: 701,
            startedAt: .zero,
            policy: policy
        )

        try drain.observe(output(pcm: Data([0, 0]), sequence: 1), at: .milliseconds(100))
        #expect(try drain.result(at: .milliseconds(851)) == nil)
        try drain.observe(output(pcm: Data(), sequence: 1), at: .milliseconds(900))
        #expect(try drain.result(at: .milliseconds(1_651)) == nil)
        #expect(try drain.result(at: .milliseconds(1_900)) == Data([0, 0]))
    }

    @Test func missingFirstOutputAndUnboundedStreamingFailWithinPolicy() throws {
        let missing = ContinuousClientDrain(
            generationID: 7,
            segmentID: 701,
            startedAt: .zero,
            policy: policy
        )
        #expect(throws: ProductionPipelineError.self) {
            _ = try missing.result(at: .seconds(8))
        }

        var streaming = ContinuousClientDrain(
            generationID: 7,
            segmentID: 701,
            startedAt: .zero,
            policy: policy
        )
        try streaming.observe(output(pcm: Data([0, 0]), sequence: 1), at: .seconds(1))
        try streaming.observe(output(pcm: Data([1, 0]), sequence: 1), at: .seconds(14.5))
        #expect(throws: ProductionPipelineError.self) {
            _ = try streaming.result(at: .seconds(15))
        }
    }

    @Test func outputsFromAnotherBindingAreRejected() throws {
        var drain = ContinuousClientDrain(
            generationID: 7,
            segmentID: 701,
            startedAt: .zero,
            policy: policy
        )

        #expect(throws: ProductionPipelineError.self) {
            try drain.observe(output(
                pcm: Data([0, 0]),
                sequence: 1,
                segmentID: 702
            ), at: .milliseconds(100))
        }
    }

    private func output(
        pcm: Data,
        sequence: UInt64,
        segmentID: UInt64 = 701
    ) -> TranslationEvent {
        .output(TranslationOutput(
            generationID: 7,
            sourceSegmentID: segmentID,
            sourceMediaRange: 1..<2,
            responseSequence: sequence,
            pcm: pcm,
            inputTranscription: .unavailable,
            outputTranscription: .unavailable
        ))
    }
}
