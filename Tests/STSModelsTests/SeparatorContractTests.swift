import Foundation
import STSMedia
import STSModels
import Testing

@Suite("Separator backend contract")
struct SeparatorContractTests {
    @Test func separatorPreservesBlockContract() async throws {
        let input = PCMBlock.sineFixture(duration: 1, generationID: 4)
        let output = try await ContractSeparatorBackend().separate(input)

        #expect(output.vocalCandidate.frameCount == input.frameCount)
        #expect(output.accompaniment.frameCount == input.frameCount)
        #expect(output.range == input.range)
        #expect(output.generationID == 4)
        #expect(output.reconstructedSamples == input.samples)
    }

    @Test(arguments: [
        SeparatorQualification(
            realtimeFactor: 0.5,
            medianDialogueAttenuationDB: 18,
            p90DialogueAttenuationDB: 12,
            subjectiveCasesPassed: 6
        ),
        SeparatorQualification(
            realtimeFactor: 0.49,
            medianDialogueAttenuationDB: 19,
            p90DialogueAttenuationDB: 13,
            subjectiveCasesPassed: 6
        ),
    ]) func acceptsOnlyAtTheWrittenThresholds(qualification: SeparatorQualification) {
        #expect(qualification.accepted)
    }

    @Test(arguments: [
        SeparatorQualification(
            realtimeFactor: 0.501,
            medianDialogueAttenuationDB: 18,
            p90DialogueAttenuationDB: 12,
            subjectiveCasesPassed: 6
        ),
        SeparatorQualification(
            realtimeFactor: 0.5,
            medianDialogueAttenuationDB: 17.99,
            p90DialogueAttenuationDB: 12,
            subjectiveCasesPassed: 6
        ),
        SeparatorQualification(
            realtimeFactor: 0.5,
            medianDialogueAttenuationDB: 18,
            p90DialogueAttenuationDB: 11.99,
            subjectiveCasesPassed: 6
        ),
        SeparatorQualification(
            realtimeFactor: 0.5,
            medianDialogueAttenuationDB: 18,
            p90DialogueAttenuationDB: 12,
            subjectiveCasesPassed: 5
        ),
    ]) func rejectsAnyMissedThreshold(qualification: SeparatorQualification) {
        #expect(!qualification.accepted)
    }

    @Test func unavailableToolchainProducesMachineReadableBlocker() {
        let status = ModelToolchainStatus.detect(environment: [
            "DEVELOPER_DIR": "/Library/Developer/CommandLineTools"
        ])

        #expect(!status.available)
        #expect(status.blockers.contains(.xcodeUnavailable))
        #expect(status.blockers.contains(.metalCompilerUnavailable))
        #expect(status.blockers.contains(.coreMLCompilerUnavailable))
    }
}

private struct ContractSeparatorBackend: SeparatorBackend {
    let identifier = "contract-fixture"
    let modelVersion = "1"

    func separate(_ input: PCMBlock) async throws -> SeparatedBlock {
        let zeros = [Float](repeating: 0, count: input.samples.count)
        return try SeparatedBlock(
            vocalCandidate: PCMBlock(
                samples: zeros,
                range: input.range,
                generationID: input.generationID
            ),
            accompaniment: input
        )
    }
}

private extension PCMBlock {
    static func sineFixture(duration: Double, generationID: Int) -> PCMBlock {
        let frames = Int(duration * 48_000)
        let samples = (0..<frames).flatMap { frame -> [Float] in
            let sample = Float(sin(2 * .pi * 440 * Double(frame) / 48_000)) * 0.1
            return [sample, sample]
        }
        return PCMBlock(samples: samples, range: 0..<duration, generationID: generationID)
    }
}
