import Foundation
import STSMedia
import STSModels
import Testing

@Suite("Separator backend contract")
struct SeparatorContractTests {
    @Test func audioGenerationIdentifierUsesFullWireRange() async throws {
        let input = PCMBlock(
            samples: [0, 0],
            range: 0..<(1.0 / 48_000),
            generationID: UInt64.max
        )

        let output = try await ContractSeparatorBackend().separate(input)

        #expect(output.generationID == UInt64.max)
    }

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

    @Test func fullXcodeToolchainLayoutIsAccepted() throws {
        let developerDirectory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString)
            .appending(path: "Xcode.app/Contents/Developer")
        let executables = [
            developerDirectory.appending(path: "usr/bin/xcodebuild"),
            developerDirectory.appending(
                path: "Toolchains/XcodeDefault.xctoolchain/usr/bin/metal"
            ),
            developerDirectory.appending(
                path: "Toolchains/XcodeDefault.xctoolchain/usr/bin/coremlcompiler"
            ),
        ]
        defer {
            try? FileManager.default.removeItem(
                at: developerDirectory.deletingLastPathComponent().deletingLastPathComponent()
            )
        }
        for executable in executables {
            try FileManager.default.createDirectory(
                at: executable.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            #expect(FileManager.default.createFile(atPath: executable.path, contents: Data()))
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: executable.path
            )
        }

        let status = ModelToolchainStatus.detect(environment: [
            "DEVELOPER_DIR": developerDirectory.path
        ])

        #expect(status.available)
        #expect(status.blockers.isEmpty)
    }

    @Test func demucsAdapterPreservesInterleavedStereoLength() throws {
        let input = PCMBlock.sineFixture(duration: 0.01, generationID: 7)
        let channelMajor = HTDemucsSampleAdapter.channelMajor(from: input)
        let interleaved = HTDemucsSampleAdapter.interleaved(
            channelMajor: channelMajor,
            channels: 2,
            sourceFrames: input.frameCount,
            targetFrames: input.frameCount
        )

        #expect(interleaved == input.samples)
    }

    @Test func demucsAdapterResamplesBackToTheInputFrameCount() {
        let sourceFrames = 441
        let targetFrames = 480
        let left = (0..<sourceFrames).map { Float($0) / Float(sourceFrames) }
        let right = left.map { -$0 }

        let result = HTDemucsSampleAdapter.interleaved(
            channelMajor: left + right,
            channels: 2,
            sourceFrames: sourceFrames,
            targetFrames: targetFrames
        )

        #expect(result.count == targetFrames * 2)
        #expect(result[0] == 0)
        #expect(result[1] == 0)
        #expect(result[result.count - 2] > 0.99)
        #expect(result[result.count - 1] < -0.99)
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
    static func sineFixture(duration: Double, generationID: UInt64) -> PCMBlock {
        let frames = Int(duration * 48_000)
        let samples = (0..<frames).flatMap { frame -> [Float] in
            let sample = Float(sin(2 * .pi * 440 * Double(frame) / 48_000)) * 0.1
            return [sample, sample]
        }
        return PCMBlock(samples: samples, range: 0..<duration, generationID: generationID)
    }
}
