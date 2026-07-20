@testable import STSRealAPIAcceptance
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
    #expect(report.checks["response_completion_observed"] == true)
    #expect(report.metrics.outputCount == 1)
    #expect(report.metrics.completedResponseCount == 1)
}
