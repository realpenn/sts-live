import AVFoundation
import Foundation

public struct TimeStretcher: Sendable {
    public static let allowedRates = 0.85...1.15

    public init() {}

    public func stretch(_ input: AudioSamples, rate: Double) throws -> AudioSamples {
        guard rate.isFinite, Self.allowedRates.contains(rate) else {
            throw AudioError.invalidStretchRate(rate)
        }
        if rate == 1 {
            return input
        }

        let format = try audioFormat(
            sampleRate: input.sampleRate,
            channelCount: input.channelCount
        )
        let source = try makeAudioBuffer(input, format: format)
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        timePitch.rate = Float(rate)
        engine.attach(player)
        engine.attach(timePitch)
        engine.connect(player, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)

        let maximumFrames: AVAudioFrameCount = 4_096
        do {
            try engine.enableManualRenderingMode(
                .offline,
                format: format,
                maximumFrameCount: maximumFrames
            )
            try engine.start()
        } catch {
            throw AudioError.conversionFailed(error.localizedDescription)
        }
        defer {
            player.stop()
            engine.stop()
            engine.disableManualRenderingMode()
        }

        player.scheduleBuffer(source, at: nil, options: [])
        player.play()
        let expectedFrames = max(1, Int((Double(input.frameCount) / rate).rounded()))
        guard let renderingBuffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: maximumFrames
        ) else {
            throw AudioError.conversionFailed("manual rendering buffer could not be allocated")
        }

        var output = [Float]()
        output.reserveCapacity(expectedFrames * input.channelCount)
        var renderedFrames = 0
        var retries = 0
        while renderedFrames < expectedFrames {
            let requested = AVAudioFrameCount(
                min(Int(maximumFrames), expectedFrames - renderedFrames)
            )
            let status: AVAudioEngineManualRenderingStatus
            do {
                status = try engine.renderOffline(requested, to: renderingBuffer)
            } catch {
                throw AudioError.conversionFailed(error.localizedDescription)
            }
            switch status {
            case .success:
                guard let channels = renderingBuffer.floatChannelData else {
                    throw AudioError.conversionFailed("manual rendering returned no Float32 data")
                }
                let frames = min(Int(renderingBuffer.frameLength), expectedFrames - renderedFrames)
                for frame in 0..<frames {
                    for channel in 0..<input.channelCount {
                        output.append(min(max(channels[channel][frame], -1), 1))
                    }
                }
                renderedFrames += frames
                retries = 0
            case .insufficientDataFromInputNode:
                retries += 1
                if retries > 64 {
                    throw AudioError.conversionFailed(
                        "time-pitch renderer ended before the requested duration"
                    )
                }
            case .cannotDoInCurrentContext:
                retries += 1
                if retries > 32 {
                    throw AudioError.conversionFailed("manual renderer remained unavailable")
                }
            case .error:
                throw AudioError.conversionFailed("AVAudioEngine manual rendering failed")
            @unknown default:
                throw AudioError.conversionFailed("unknown AVAudioEngine rendering status")
            }
        }
        return try AudioSamples(
            samples: output,
            sampleRate: input.sampleRate,
            channelCount: input.channelCount
        )
    }
}
