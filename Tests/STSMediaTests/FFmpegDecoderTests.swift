import Foundation
import STSMedia
import Testing

@Suite("FFmpegDecoder")
struct FFmpegDecoderTests {
    @Test func decoderStartsAtRequestedMediaTime() async throws {
        let stream = FFmpegDecoder(blockFrames: 4_800).decode(
            file: mediaFixture("two-track.mkv"),
            trackID: 1,
            start: 12.5,
            generationID: 9
        )
        var blocks: [PCMBlock] = []
        for try await block in stream {
            blocks.append(block)
            if blocks.count == 2 { break }
        }

        #expect(blocks.count == 2)
        #expect(blocks.first?.range.lowerBound == 12.5)
        #expect(blocks[0].range.upperBound == blocks[1].range.lowerBound)
        #expect(blocks.allSatisfy {
            $0.format == .float32Stereo48k && $0.generationID == 9 && $0.frameCount == 4_800
        })
    }

    @Test func decoderSelectsTheRequestedTrack() async throws {
        let decoder = FFmpegDecoder(blockFrames: 4_800)
        let japanese = try await firstBlock(decoder.decode(
            file: mediaFixture("two-track.mkv"), trackID: 0, start: 1, generationID: 1
        ))
        let english = try await firstBlock(decoder.decode(
            file: mediaFixture("two-track.mkv"), trackID: 1, start: 1, generationID: 1
        ))

        #expect(japanese.samples != english.samples)
        #expect(japanese.range == english.range)
    }

    @Test func rejectsInvalidStartWithoutLaunchingFFmpeg() async {
        let generationID = UInt64.max
        let stream = FFmpegDecoder().decode(
            file: mediaFixture("two-track.mkv"),
            trackID: 0,
            start: -.infinity,
            generationID: generationID
        )
        await #expect(throws: MediaError.invalidStartTime) {
            for try await _ in stream {}
        }
    }

    private func firstBlock(
        _ stream: AsyncThrowingStream<PCMBlock, Error>
    ) async throws -> PCMBlock {
        for try await block in stream { return block }
        throw MediaTestError.missingBlock
    }
}

private enum MediaTestError: Error {
    case missingBlock
}
