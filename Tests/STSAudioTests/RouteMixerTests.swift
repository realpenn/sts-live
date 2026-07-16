import Foundation
import STSMedia
import STSModels
@testable import STSAudio
import Testing

@Suite struct RouteMixerTests {
    @Test func mapsIINAVolumeToLinearGain() {
        let audible = PlayerGain(iinaVolume: 72, muted: false)
        let muted = PlayerGain(iinaVolume: 72, muted: true)
        let clipped = PlayerGain(iinaVolume: 125, muted: false)

        #expect(audible.iinaVolume == 72)
        #expect(abs(audible.linearGain - 0.72) < 0.000_001)
        #expect(muted.linearGain == 0)
        #expect(clipped.iinaVolume == 100)
        #expect(clipped.linearGain == 1)
    }

    @Test func dialogueMixUsesConfiguredResidual() throws {
        var mixer = try RouteMixer(residualDB: -24)
        let stems = try fixtureBlocks(frames: 480, accompaniment: 0.2, vocal: 0.2)
        let chinese = try fixtureBlock(frames: 480, value: 0.2)

        let output = try mixer.mix(
            kind: .dialogue,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: chinese
        )

        #expect(output.peak <= 1)
        #expect(abs(output.residualGain - pow(10, -24.0 / 20.0)) < 0.000_000_1)
        #expect(output.block.range == stems.vocal.range)
        #expect(output.block.generationID == stems.vocal.generationID)
    }

    @Test(arguments: [RouteKind.singing, .nonVocal, .uncertain])
    func preservedRoutesRecombineOriginalStems(kind: RouteKind) throws {
        var mixer = try RouteMixer(residualDB: -24)
        let stems = try fixtureBlocks(frames: 16, accompaniment: 0.2, vocal: 0.3)

        let output = try mixer.mix(
            kind: kind,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: nil
        )

        #expect(output.block.samples.allSatisfy { abs($0 - 0.5) < 0.000_001 })
    }

    @Test func routeTransitionsUseOneHundredMillisecondEqualPowerFade() throws {
        #expect(RouteMixer.routeCrossfadeFrames == 4_800)
        let midpoint = RouteMixer.equalPowerGains(frame: 2_400, totalFrames: 4_800)
        #expect(abs(midpoint.from * midpoint.from + midpoint.to * midpoint.to - 1) < 0.000_001)

        var mixer = try RouteMixer(residualDB: -24)
        let stems = try fixtureBlocks(frames: 4_800, accompaniment: 0, vocal: 0.5)
        let previous = try mixer.mix(
            kind: .singing,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: nil
        )
        let transitioned = try mixer.mix(
            kind: .dialogue,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: try fixtureBlock(frames: 4_800, value: 0)
        )

        #expect(abs(transitioned.block.samples[0] - (previous.block.samples.last ?? 0)) < 0.001)
        #expect(abs(transitioned.block.samples[0] - 0.5) < 0.001)
        #expect(transitioned.block.samples.suffix(2).allSatisfy {
            abs($0 - Float(0.5 * transitioned.residualGain)) < 0.001
        })
    }

    @Test func languageModeTransitionsUseTwoHundredFiftyMilliseconds() throws {
        #expect(RouteMixer.modeCrossfadeFrames == 12_000)
        var mixer = try RouteMixer(residualDB: -24)
        let stems = try fixtureBlocks(frames: 12_000, accompaniment: 0, vocal: 0.5)
        let chinese = try fixtureBlock(frames: 12_000, value: 0)

        let chineseMode = try mixer.mix(
            kind: .dialogue,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: chinese
        )
        let japaneseMode = try mixer.mix(
            kind: .dialogue,
            mode: .japanese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: chinese
        )

        #expect(abs(japaneseMode.block.samples[0] - (chineseMode.block.samples.last ?? 0)) < 0.001)
        #expect(japaneseMode.block.samples.suffix(2).allSatisfy { abs($0 - 0.5) < 0.001 })
    }

    @Test func rapidRouteRetargetKeepsTheBoundaryContinuous() throws {
        var mixer = try RouteMixer(residualDB: -24)
        let stems = try fixtureBlocks(frames: 2_400, accompaniment: 0, vocal: 0.5)
        let chinese = try fixtureBlock(frames: 2_400, value: 0)

        _ = try mixer.mix(
            kind: .singing,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: nil
        )
        let towardDialogue = try mixer.mix(
            kind: .dialogue,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: chinese
        )
        let retargeted = try mixer.mix(
            kind: .nonVocal,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: chinese
        )

        #expect(abs((towardDialogue.block.samples.last ?? 0) - retargeted.block.samples[0]) < 0.001)
    }

    @Test func leavingChineseDialogueDoesNotRequireChineseAudioInTheNextRoute() throws {
        var mixer = try RouteMixer(residualDB: -24)
        let stems = try fixtureBlocks(frames: 4_800, accompaniment: 0.1, vocal: 0.2)

        let dialogue = try mixer.mix(
            kind: .dialogue,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: try fixtureBlock(frames: 4_800, value: 0.3)
        )
        let singing = try mixer.mix(
            kind: .singing,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: nil
        )

        #expect(singing.block.samples.allSatisfy { $0.isFinite })
        #expect(abs((dialogue.block.samples.last ?? 0) - singing.block.samples[0]) < 0.001)
        #expect(singing.block.samples.suffix(2).allSatisfy { abs($0 - 0.3) < 0.001 })
    }

    @Test func outputIsFiniteAndClippedSafe() throws {
        var mixer = try RouteMixer(residualDB: -24)
        let stems = try fixtureBlocks(frames: 32, accompaniment: 1, vocal: 1)
        let chinese = try fixtureBlock(frames: 32, value: 1)

        let loud = try mixer.mix(
            kind: .dialogue,
            mode: .chinese,
            accompaniment: stems.accompaniment,
            vocal: stems.vocal,
            chinese: chinese
        )

        #expect(loud.block.samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
    }
}

private func fixtureBlocks(
    frames: Int,
    accompaniment: Float,
    vocal: Float
) throws -> (accompaniment: PCMBlock, vocal: PCMBlock) {
    (
        try fixtureBlock(frames: frames, value: accompaniment),
        try fixtureBlock(frames: frames, value: vocal)
    )
}

private func fixtureBlock(frames: Int, value: Float) throws -> PCMBlock {
    let duration = Double(frames) / 48_000
    return PCMBlock(
        samples: [Float](repeating: value, count: frames * 2),
        range: 0..<duration,
        generationID: 7
    )
}
