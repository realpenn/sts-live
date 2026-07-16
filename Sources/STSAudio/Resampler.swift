@preconcurrency import AVFoundation
import Foundation

public enum AudioError: Error, Equatable, LocalizedError, Sendable {
    case unsupportedSampleRate(Int)
    case unsupportedChannelCount(Int)
    case malformedSamples
    case nonFiniteSample
    case conversionFailed(String)
    case invalidStretchRate(Double)
    case blockContractViolation
    case missingChineseAudio
    case invalidResidualGain(Double)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSampleRate(let sampleRate):
            "Unsupported audio sample rate: \(sampleRate) Hz"
        case .unsupportedChannelCount(let channelCount):
            "Unsupported audio channel count: \(channelCount)"
        case .malformedSamples:
            "Audio samples do not contain complete frames"
        case .nonFiniteSample:
            "Audio samples must all be finite"
        case .conversionFailed(let message):
            "Audio conversion failed: \(message)"
        case .invalidStretchRate(let rate):
            "Time stretch rate is outside 0.85...1.15: \(rate)"
        case .blockContractViolation:
            "Audio blocks do not share format, range, generation, and frame count"
        case .missingChineseAudio:
            "Chinese audio is required for a Chinese dialogue transition"
        case .invalidResidualGain(let decibels):
            "Residual gain must be finite and no greater than 0 dB: \(decibels)"
        }
    }
}

public struct AudioSamples: Equatable, Sendable {
    public static let supportedSampleRates = Set([16_000, 24_000, 48_000])

    public let samples: [Float]
    public let sampleRate: Int
    public let channelCount: Int

    public init(samples: [Float], sampleRate: Int, channelCount: Int) throws {
        guard Self.supportedSampleRates.contains(sampleRate) else {
            throw AudioError.unsupportedSampleRate(sampleRate)
        }
        guard (1...2).contains(channelCount) else {
            throw AudioError.unsupportedChannelCount(channelCount)
        }
        guard !samples.isEmpty, samples.count.isMultiple(of: channelCount) else {
            throw AudioError.malformedSamples
        }
        guard samples.allSatisfy(\.isFinite) else {
            throw AudioError.nonFiniteSample
        }
        self.samples = samples
        self.sampleRate = sampleRate
        self.channelCount = channelCount
    }

    public var frameCount: Int {
        samples.count / channelCount
    }

    public var duration: Double {
        Double(frameCount) / Double(sampleRate)
    }

    public var peak: Float {
        samples.lazy.map { abs($0) }.max() ?? 0
    }
}

public struct AudioResampler: Sendable {
    public init() {}

    public func convert(
        _ input: AudioSamples,
        sampleRate: Int,
        channelCount: Int
    ) throws -> AudioSamples {
        guard AudioSamples.supportedSampleRates.contains(sampleRate) else {
            throw AudioError.unsupportedSampleRate(sampleRate)
        }
        guard (1...2).contains(channelCount) else {
            throw AudioError.unsupportedChannelCount(channelCount)
        }
        if input.sampleRate == sampleRate, input.channelCount == channelCount {
            return input
        }

        let inputFormat = try format(
            sampleRate: input.sampleRate,
            channelCount: input.channelCount
        )
        let outputFormat = try format(sampleRate: sampleRate, channelCount: channelCount)
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw AudioError.conversionFailed("AVAudioConverter could not be created")
        }
        let inputBuffer = try makeBuffer(input, format: inputFormat)
        let expectedFrames = max(
            1,
            Int(
                (Double(input.frameCount) * Double(sampleRate) / Double(input.sampleRate))
                    .rounded()
            )
        )
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: AVAudioFrameCount(expectedFrames + 512)
        ) else {
            throw AudioError.conversionFailed("AVAudioPCMBuffer could not be created")
        }

        let inputBox = ConverterInputBox(buffer: inputBuffer)
        let expectedSamples = expectedFrames * channelCount
        var converted = [Float]()
        converted.reserveCapacity(expectedSamples)
        var stalledConversions = 0
        var reachedEndOfStream = false
        while converted.count < expectedSamples, !reachedEndOfStream {
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) {
                _, inputStatus in
                inputBox.next(status: inputStatus)
            }
            guard status != .error, conversionError == nil else {
                throw AudioError.conversionFailed(
                    conversionError?.localizedDescription ?? "unknown AVAudioConverter error"
                )
            }
            let chunk = try interleavedSamples(outputBuffer, channelCount: channelCount)
            if chunk.isEmpty {
                stalledConversions += 1
            } else {
                converted.append(contentsOf: chunk.prefix(expectedSamples - converted.count))
                stalledConversions = 0
            }
            switch status {
            case .endOfStream:
                reachedEndOfStream = true
            case .haveData, .inputRanDry:
                break
            case .error:
                break
            @unknown default:
                throw AudioError.conversionFailed("unknown AVAudioConverter output status")
            }
            guard stalledConversions <= 8 else {
                throw AudioError.conversionFailed("AVAudioConverter stopped producing output")
            }
        }
        guard converted.count == expectedSamples else {
            throw AudioError.conversionFailed(
                "AVAudioConverter produced \(converted.count / channelCount) of \(expectedFrames) frames"
            )
        }
        return try AudioSamples(
            samples: converted.map { min(max($0, -1), 1) },
            sampleRate: sampleRate,
            channelCount: channelCount
        )
    }
}

private final class ConverterInputBox: @unchecked Sendable {
    private let lock = NSLock()
    private let buffer: AVAudioPCMBuffer
    private var supplied = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func next(
        status: UnsafeMutablePointer<AVAudioConverterInputStatus>
    ) -> AVAudioBuffer? {
        lock.withLock {
            guard !supplied else {
                status.pointee = .endOfStream
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
    }
}

func audioFormat(sampleRate: Int, channelCount: Int) throws -> AVAudioFormat {
    guard let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(sampleRate),
        channels: AVAudioChannelCount(channelCount),
        interleaved: false
    ) else {
        throw AudioError.conversionFailed("AVAudioFormat could not be created")
    }
    return format
}

func makeAudioBuffer(_ input: AudioSamples, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
    guard let buffer = AVAudioPCMBuffer(
        pcmFormat: format,
        frameCapacity: AVAudioFrameCount(input.frameCount)
    ), let channels = buffer.floatChannelData else {
        throw AudioError.conversionFailed("AVAudioPCMBuffer could not be allocated")
    }
    buffer.frameLength = AVAudioFrameCount(input.frameCount)
    for frame in 0..<input.frameCount {
        for channel in 0..<input.channelCount {
            channels[channel][frame] = input.samples[frame * input.channelCount + channel]
        }
    }
    return buffer
}

func interleavedAudioSamples(
    _ buffer: AVAudioPCMBuffer,
    channelCount: Int
) throws -> [Float] {
    guard let channels = buffer.floatChannelData else {
        throw AudioError.conversionFailed("AVAudioPCMBuffer has no Float32 channel data")
    }
    let availableFrames = Int(buffer.frameLength)
    var samples = [Float]()
    samples.reserveCapacity(availableFrames * channelCount)
    for frame in 0..<availableFrames {
        for channel in 0..<channelCount {
            samples.append(channels[channel][frame])
        }
    }
    return samples
}

private extension AudioResampler {
    func format(sampleRate: Int, channelCount: Int) throws -> AVAudioFormat {
        try audioFormat(sampleRate: sampleRate, channelCount: channelCount)
    }

    func makeBuffer(_ input: AudioSamples, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        try makeAudioBuffer(input, format: format)
    }

    func interleavedSamples(
        _ buffer: AVAudioPCMBuffer,
        channelCount: Int
    ) throws -> [Float] {
        try interleavedAudioSamples(
            buffer,
            channelCount: channelCount
        )
    }
}
