import Foundation
import STSModels
import Testing

@Suite struct SeparatorBenchmarkTests {
    @Test func dialogueProjectionReportsTwentyDecibelsForTenPercentResidual() {
        let reference = (0..<96_000).map { index in
            Float(sin(Double(index) * 0.013)) * 0.4
        }
        let residual = reference.map { $0 * 0.1 }

        let values = SeparatorBenchmarkMetrics.dialogueAttenuationsDB(
            accompaniment: residual,
            dialogueReference: reference,
            framesPerWindow: 48_000
        )

        #expect(values.count == 1)
        #expect(abs((values.first ?? 0) - 20) < 0.001)
    }

    @Test func silenceWindowsAreExcludedFromDialogueAttenuation() {
        let silent = [Float](repeating: 0, count: 96_000)
        let reference = silent + [Float](repeating: 0.25, count: 96_000)
        let residual = silent + [Float](repeating: 0.025, count: 96_000)

        let values = SeparatorBenchmarkMetrics.dialogueAttenuationsDB(
            accompaniment: residual,
            dialogueReference: reference,
            framesPerWindow: 48_000
        )

        #expect(values.count == 1)
        #expect(abs((values.first ?? 0) - 20) < 0.001)
    }

    @Test func coverageFloorRepresentsNinetyPercentOfFragments() {
        let passing = [30.0, 25, 22, 20, 18, 16, 15, 14, 12, 10]
        let failing = [30.0, 25, 22, 20, 18, 16, 15, 12, 11, 10]

        #expect(SeparatorBenchmarkMetrics.coverageFloorDB(passing, fraction: 0.9) == 12)
        #expect(SeparatorBenchmarkMetrics.coverageFloorDB(failing, fraction: 0.9) == 11)
        #expect(SeparatorBenchmarkMetrics.medianDB(passing) == 17)
    }
}
