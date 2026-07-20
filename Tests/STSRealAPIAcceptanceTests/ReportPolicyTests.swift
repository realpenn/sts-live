@testable import STSRealAPIAcceptance
import Foundation
import STSTranslation
import Testing

@Test func forcedFailureReportRetainsChecksAndMetrics() {
    let snapshot = RealAPIObservationSnapshot(
        ephemeralTokenSucceeded: true,
        reconnectCount: 0,
        outputCount: 1,
        outputResponseSequences: [1],
        invalidSourceBindingCount: 0,
        invalidOutputFormatCount: 0,
        nonemptyInputTranscriptionCount: 1,
        nonemptyOutputTranscriptionCount: 1,
        completionSequences: [1],
        wrongGenerationCount: 0,
        faultCount: 0,
        disconnectedFaultCount: 0,
        rateLimitedFaultCount: 0,
        invalidOutputPCMFaultCount: 0,
        protocolViolationFaultCount: 0,
        streamFailed: false
    )

    let report = RealAPIAcceptanceReport(
        mode: .diagnostic,
        durationSeconds: 1,
        configuration: .japaneseToSimplifiedChinese(generationID: 1),
        snapshot: snapshot,
        forceFailure: true
    )

    #expect(report.status == "FAIL")
    #expect(report.checks.values.allSatisfy { $0 })
    #expect(report.checks["response_completion_observed"] == nil)
    #expect(report.metrics.outputCount == 1)
    #expect(report.metrics.completedResponseCount == 1)
}

@Test func continuousOutputPassesWithoutResponseCompletion() {
    let snapshot = RealAPIObservationSnapshot(
        ephemeralTokenSucceeded: true,
        reconnectCount: 0,
        outputCount: 3,
        outputResponseSequences: [1, 1, 2],
        invalidSourceBindingCount: 0,
        invalidOutputFormatCount: 0,
        nonemptyInputTranscriptionCount: 3,
        nonemptyOutputTranscriptionCount: 3,
        completionSequences: [],
        wrongGenerationCount: 0,
        faultCount: 0,
        disconnectedFaultCount: 0,
        rateLimitedFaultCount: 0,
        invalidOutputPCMFaultCount: 0,
        protocolViolationFaultCount: 0,
        streamFailed: false
    )

    let report = RealAPIAcceptanceReport(
        mode: .diagnostic,
        durationSeconds: 1,
        configuration: .japaneseToSimplifiedChinese(generationID: 1),
        snapshot: snapshot
    )

    #expect(report.status == "PASS")
    #expect(report.checks["sequence_integrity"] == true)
    #expect(report.checks["response_completion_observed"] == nil)
    #expect(report.metrics.completedResponseCount == 0)
}

@Test func failureHandlerWritesReportAndRethrowsOriginalError() async throws {
    let reportURL = FileManager.default.temporaryDirectory
        .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        .appending(path: "report.json")
    defer {
        try? FileManager.default.removeItem(at: reportURL.deletingLastPathComponent())
    }
    let sentinel = SentinelError()
    let observation = RealAPIObservation(
        generationID: 1,
        sourceSegmentID: 1,
        sourceMediaRange: 0..<1
    )

    do {
        try await STSRealAPIAcceptanceMain.withFailureReport(
            mode: .diagnostic,
            durationSeconds: 1,
            configuration: .japaneseToSimplifiedChinese(generationID: 1),
            observation: observation,
            reportURL: reportURL
        ) {
            throw sentinel
        }
        Issue.record("failure handler returned instead of rethrowing")
    } catch {
        #expect((error as? SentinelError) === sentinel)
    }

    let data = try Data(contentsOf: reportURL)
    let json = try #require(
        JSONSerialization.jsonObject(with: data) as? [String: Any]
    )
    let checks = try #require(json["checks"] as? [String: Any])
    let metrics = try #require(json["metrics"] as? [String: Any])
    #expect(json["status"] as? String == "FAIL")
    #expect(checks["response_completion_observed"] == nil)
    #expect(metrics["completed_response_count"] as? Int == 0)
}

private final class SentinelError: Error, @unchecked Sendable {}

@Test func sourceBindingsCoverTheRunWithThreeNonoverlappingRanges() {
    let bindings = RealAPISourceBinding.covering(durationSeconds: 180)

    #expect(bindings == [
        RealAPISourceBinding(segmentID: 1, mediaRange: 0..<60),
        RealAPISourceBinding(segmentID: 2, mediaRange: 60..<120),
        RealAPISourceBinding(segmentID: 3, mediaRange: 120..<180),
    ])
}

@Test func sourceBindingRequiresAllSubmittedSegmentsInOrder() async {
    let bindings = [
        RealAPISourceBinding(segmentID: 11, mediaRange: 0..<60),
        RealAPISourceBinding(segmentID: 12, mediaRange: 60..<120),
        RealAPISourceBinding(segmentID: 13, mediaRange: 120..<180),
    ]
    let observation = RealAPIObservation(generationID: 1, sourceBindings: bindings)

    await observation.record(outputEvent(binding: bindings[0], sequence: 1))
    await observation.record(outputEvent(binding: bindings[2], sequence: 2))
    await observation.record(outputEvent(binding: bindings[1], sequence: 3))

    let snapshot = await observation.snapshot()
    #expect(snapshot.invalidSourceBindingCount == 1)
    #expect(!snapshot.sourceBindingCoverageComplete)
    let report = RealAPIAcceptanceReport(
        mode: .diagnostic,
        durationSeconds: 180,
        configuration: .japaneseToSimplifiedChinese(generationID: 1),
        snapshot: snapshot
    )
    #expect(report.checks["source_binding_valid"] == false)
}

@Test func sourceBindingPassesOnlyAfterEverySubmittedSegmentIsObserved() async {
    let bindings = [
        RealAPISourceBinding(segmentID: 11, mediaRange: 0..<60),
        RealAPISourceBinding(segmentID: 12, mediaRange: 60..<120),
        RealAPISourceBinding(segmentID: 13, mediaRange: 120..<180),
    ]
    let observation = RealAPIObservation(generationID: 1, sourceBindings: bindings)
    for (index, binding) in bindings.enumerated() {
        await observation.record(outputEvent(
            binding: binding,
            sequence: UInt64(index + 1)
        ))
    }

    let snapshot = await observation.snapshot()
    #expect(snapshot.invalidSourceBindingCount == 0)
    #expect(snapshot.sourceBindingCoverageComplete)
    let report = RealAPIAcceptanceReport(
        mode: .diagnostic,
        durationSeconds: 180,
        configuration: .japaneseToSimplifiedChinese(generationID: 1),
        snapshot: snapshot
    )
    #expect(report.checks["source_binding_valid"] == true)
}

private func outputEvent(
    binding: RealAPISourceBinding,
    sequence: UInt64
) -> TranslationEvent {
    .output(TranslationOutput(
        generationID: 1,
        sourceSegmentID: binding.segmentID,
        sourceMediaRange: binding.mediaRange,
        responseSequence: sequence,
        pcm: Data([0, 0]),
        inputTranscription: .partial("input"),
        outputTranscription: .partial("output")
    ))
}
