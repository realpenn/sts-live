import Foundation

public struct MediaAudioTrack: Codable, Equatable, Sendable {
    public let index: Int
    public let codecName: String
    public let sampleRate: Int
    public let channelCount: Int
    public let language: String?
    public let duration: Double?
}

public struct MediaProbeResult: Codable, Equatable, Sendable {
    public let duration: Double
    public let audioTracks: [MediaAudioTrack]
}

public struct MediaProbe: Sendable {
    private let executableURL: URL

    public init(executableURL: URL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")) {
        self.executableURL = executableURL
    }

    public func probe(file: URL) async throws -> MediaProbeResult {
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw MediaError.fileNotFound
        }
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw MediaError.executableUnavailable
        }

        return try await Task.detached(priority: .utility) {
            let process = Process()
            let standardOutput = Pipe()
            let standardError = Pipe()
            process.executableURL = executableURL
            process.arguments = [
                "-v", "error",
                "-print_format", "json",
                "-show_streams",
                "-show_format",
                file.path,
            ]
            process.standardOutput = standardOutput
            process.standardError = standardError

            do {
                try process.run()
            } catch {
                throw MediaError.executableUnavailable
            }
            process.waitUntilExit()
            let data = standardOutput.fileHandleForReading.readDataToEndOfFile()
            _ = standardError.fileHandleForReading.readDataToEndOfFile()
            guard process.terminationStatus == 0 else {
                throw MediaError.probeFailed
            }

            let response: FFProbeResponse
            do {
                response = try JSONDecoder().decode(FFProbeResponse.self, from: data)
            } catch {
                throw MediaError.invalidProbeResponse
            }
            guard let duration = Double(response.format?.duration ?? ""), duration.isFinite else {
                throw MediaError.invalidProbeResponse
            }

            let tracks = response.streams.compactMap { stream -> MediaAudioTrack? in
                guard stream.codecType == "audio",
                      let sampleRate = Int(stream.sampleRate ?? ""),
                      let channels = stream.channels
                else { return nil }
                return MediaAudioTrack(
                    index: stream.index,
                    codecName: stream.codecName ?? "unknown",
                    sampleRate: sampleRate,
                    channelCount: channels,
                    language: stream.tags?.language,
                    duration: stream.duration.flatMap(Double.init)
                )
            }
            return MediaProbeResult(duration: duration, audioTracks: tracks)
        }.value
    }
}

private struct FFProbeResponse: Decodable {
    let streams: [Stream]
    let format: Format?

    struct Stream: Decodable {
        let index: Int
        let codecType: String?
        let codecName: String?
        let sampleRate: String?
        let channels: Int?
        let duration: String?
        let tags: Tags?

        enum CodingKeys: String, CodingKey {
            case index, channels, duration, tags
            case codecType = "codec_type"
            case codecName = "codec_name"
            case sampleRate = "sample_rate"
        }
    }

    struct Tags: Decodable {
        let language: String?
    }

    struct Format: Decodable {
        let duration: String?
    }
}
