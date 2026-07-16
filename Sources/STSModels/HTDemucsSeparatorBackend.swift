import DemucsMLX
import Foundation
import STSMedia

public actor HTDemucsSeparatorBackend: SeparatorBackend {
    public static let backendIdentifier = "htdemucs-mlx-f32"

    public nonisolated let identifier = backendIdentifier
    public nonisolated let modelVersion = "d4519e24ddc2dd4a11d56a193092433d852c3961"

    private let separator: DemucsSeparator

    public init(modelDirectory: URL) throws {
        do {
            separator = try DemucsSeparator(
                modelName: "htdemucs",
                parameters: DemucsSeparationParameters(
                    shifts: 1,
                    overlap: 0.25,
                    split: true,
                    segmentSeconds: 8,
                    batchSize: 1,
                    seed: 42
                ),
                modelDirectory: modelDirectory
            )
        } catch {
            throw SeparatorError.backendUnavailable
        }
    }

    public func separate(_ input: PCMBlock) async throws -> SeparatedBlock {
        guard input.format == .float32Stereo48k else {
            throw SeparatorError.contractViolation
        }

        do {
            let audio = try DemucsAudio(
                channelMajor: HTDemucsSampleAdapter.channelMajor(from: input),
                channels: input.format.channelCount,
                sampleRate: input.format.sampleRate
            )
            let result = try separator.separate(audio: audio)
            guard let vocalStem = result.stems["vocals"] else {
                throw SeparatorError.contractViolation
            }
            let vocalSamples = HTDemucsSampleAdapter.interleaved(
                channelMajor: vocalStem.channelMajorSamples,
                channels: vocalStem.channels,
                sourceFrames: vocalStem.frameCount,
                targetFrames: input.frameCount
            )
            guard vocalSamples.count == input.samples.count else {
                throw SeparatorError.contractViolation
            }
            let accompanimentSamples = zip(input.samples, vocalSamples).map(-)
            return try SeparatedBlock(
                vocalCandidate: PCMBlock(
                    samples: vocalSamples,
                    range: input.range,
                    generationID: input.generationID
                ),
                accompaniment: PCMBlock(
                    samples: accompanimentSamples,
                    range: input.range,
                    generationID: input.generationID
                )
            )
        } catch let error as SeparatorError {
            throw error
        } catch {
            throw SeparatorError.backendUnavailable
        }
    }
}

public enum HTDemucsSampleAdapter {
    public static func channelMajor(from input: PCMBlock) -> [Float] {
        let channels = input.format.channelCount
        let frames = input.frameCount
        var output = [Float](repeating: 0, count: input.samples.count)
        for frame in 0..<frames {
            for channel in 0..<channels {
                output[channel * frames + frame] = input.samples[frame * channels + channel]
            }
        }
        return output
    }

    public static func interleaved(
        channelMajor input: [Float],
        channels: Int,
        sourceFrames: Int,
        targetFrames: Int
    ) -> [Float] {
        guard channels > 0, sourceFrames > 0, targetFrames > 0,
              input.count == channels * sourceFrames
        else { return [] }

        var output = [Float](repeating: 0, count: channels * targetFrames)
        let scale = targetFrames == 1
            ? 0
            : Double(sourceFrames - 1) / Double(targetFrames - 1)
        for targetFrame in 0..<targetFrames {
            let sourcePosition = Double(targetFrame) * scale
            let left = min(Int(sourcePosition), sourceFrames - 1)
            let right = min(left + 1, sourceFrames - 1)
            let fraction = Float(sourcePosition - Double(left))
            for channel in 0..<channels {
                let channelOffset = channel * sourceFrames
                let lhs = input[channelOffset + left]
                let rhs = input[channelOffset + right]
                output[targetFrame * channels + channel] = lhs + (rhs - lhs) * fraction
            }
        }
        return output
    }
}
