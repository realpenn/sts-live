import Foundation
@testable import STSAudio
import Testing

@Suite struct ResamplerTests {
    @Test(arguments: [16_000, 24_000, 48_000])
    func convertsWrittenInputRatesToStereo48k(sampleRate: Int) throws {
        let frameCount = sampleRate / 10
        let input = try AudioSamples(
            samples: (0..<frameCount).map {
                Float(sin(2 * .pi * 440 * Double($0) / Double(sampleRate))) * 0.25
            },
            sampleRate: sampleRate,
            channelCount: 1
        )

        let output = try AudioResampler().convert(
            input,
            sampleRate: 48_000,
            channelCount: 2
        )

        #expect(output.sampleRate == 48_000)
        #expect(output.channelCount == 2)
        #expect(output.frameCount == 4_800)
        #expect(output.samples.allSatisfy { $0.isFinite })
        #expect(rootMeanSquare(output.samples) > 0.05)
        #expect(stride(from: 0, to: output.samples.count, by: 2).allSatisfy {
            output.samples[$0] == output.samples[$0 + 1]
        })
        #expect(trailingRepeatedFrames(output) <= 2)
    }

    @Test func rejectsUnsupportedRatesAndMalformedSamples() {
        #expect(throws: AudioError.unsupportedSampleRate(44_100)) {
            _ = try AudioSamples(samples: [0], sampleRate: 44_100, channelCount: 1)
        }
        #expect(throws: AudioError.malformedSamples) {
            _ = try AudioSamples(samples: [0, 1, 2], sampleRate: 48_000, channelCount: 2)
        }
        #expect(throws: AudioError.nonFiniteSample) {
            _ = try AudioSamples(samples: [.nan], sampleRate: 24_000, channelCount: 1)
        }
    }
}

private func rootMeanSquare(_ samples: [Float]) -> Double {
    sqrt(samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(samples.count))
}

private func trailingRepeatedFrames(_ audio: AudioSamples) -> Int {
    guard audio.frameCount > 0 else { return 0 }
    let last = Array(audio.samples.suffix(audio.channelCount))
    var count = 0
    for frame in stride(from: audio.frameCount - 1, through: 0, by: -1) {
        let start = frame * audio.channelCount
        guard Array(audio.samples[start..<(start + audio.channelCount)]) == last else { break }
        count += 1
    }
    return count
}
