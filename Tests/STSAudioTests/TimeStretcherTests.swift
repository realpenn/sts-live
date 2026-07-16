import Foundation
@testable import STSAudio
import Testing

@Suite struct TimeStretcherTests {
    @Test(arguments: [0.85, 1.0, 1.15])
    func acceptsOnlyWrittenRates(rate: Double) throws {
        let input = try sineAudio(sampleRate: 24_000, duration: 0.2)

        let output = try TimeStretcher().stretch(input, rate: rate)

        let expectedFrames = Int((Double(input.frameCount) / rate).rounded())
        #expect(output.frameCount == expectedFrames)
        #expect(output.sampleRate == input.sampleRate)
        #expect(output.channelCount == input.channelCount)
        #expect(output.samples.allSatisfy { $0.isFinite })
        #expect(output.peak <= 1)
        #expect(stretchedRootMeanSquare(output.samples) > 0.01)
        #expect(stretchedTrailingRepeatedFrames(output) <= 2)
    }

    @Test(arguments: [0.849, 1.151, 0, -.infinity, .infinity])
    func rejectsRatesOutsideWrittenBounds(rate: Double) throws {
        let input = try sineAudio(sampleRate: 24_000, duration: 0.1)

        #expect(throws: AudioError.invalidStretchRate(rate)) {
            _ = try TimeStretcher().stretch(input, rate: rate)
        }
    }

    @Test func identityStretchPreservesSamplesExactly() throws {
        let input = try sineAudio(sampleRate: 48_000, duration: 0.05, channelCount: 2)

        #expect(try TimeStretcher().stretch(input, rate: 1) == input)
    }
}

private func stretchedRootMeanSquare(_ samples: [Float]) -> Double {
    sqrt(samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(samples.count))
}

private func stretchedTrailingRepeatedFrames(_ audio: AudioSamples) -> Int {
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

private func sineAudio(
    sampleRate: Int,
    duration: Double,
    channelCount: Int = 1
) throws -> AudioSamples {
    let frames = Int(Double(sampleRate) * duration)
    let samples = (0..<frames).flatMap { frame -> [Float] in
        let sample = Float(sin(2 * .pi * 330 * Double(frame) / Double(sampleRate))) * 0.2
        return Array(repeating: sample, count: channelCount)
    }
    return try AudioSamples(
        samples: samples,
        sampleRate: sampleRate,
        channelCount: channelCount
    )
}
