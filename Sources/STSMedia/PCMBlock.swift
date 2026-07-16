import Foundation

public enum PCMFormat: String, Codable, Equatable, Sendable {
    case float32Stereo48k

    public var sampleRate: Int { 48_000 }
    public var channelCount: Int { 2 }
    public var bytesPerFrame: Int { channelCount * MemoryLayout<Float>.size }
}

public struct PCMBlock: Equatable, Sendable {
    public let samples: [Float]
    public let format: PCMFormat
    public let range: Range<Double>
    public let generationID: UInt64

    public init(
        samples: [Float],
        format: PCMFormat = .float32Stereo48k,
        range: Range<Double>,
        generationID: UInt64
    ) {
        self.samples = samples
        self.format = format
        self.range = range
        self.generationID = generationID
    }

    public var frameCount: Int {
        samples.count / format.channelCount
    }
}

public enum MediaError: String, Error, Equatable, Sendable {
    case fileNotFound = "media_file_not_found"
    case executableUnavailable = "media_executable_unavailable"
    case probeFailed = "media_probe_failed"
    case invalidProbeResponse = "media_invalid_probe_response"
    case invalidStartTime = "media_invalid_start_time"
    case invalidTrackID = "media_invalid_track_id"
    case decodeFailed = "media_decode_failed"
    case invalidPCM = "media_invalid_pcm"
}
