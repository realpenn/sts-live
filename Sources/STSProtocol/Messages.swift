import Foundation

public struct SessionOpen: Codable, Equatable, Sendable {
    public let filePath: String
    public let trackID: Int
    public let mediaTime: Double
    public let targetLanguage: String
    public let generationID: UInt64

    public init(
        filePath: String,
        trackID: Int,
        mediaTime: Double,
        targetLanguage: String,
        generationID: UInt64
    ) {
        self.filePath = filePath
        self.trackID = trackID
        self.mediaTime = mediaTime
        self.targetLanguage = targetLanguage
        self.generationID = generationID
    }

    private enum CodingKeys: String, CodingKey {
        case filePath = "file_path"
        case trackID = "track_id"
        case mediaTime = "media_time"
        case targetLanguage = "target_language"
        case generationID = "generation_id"
    }
}

public struct MediaAnchor: Codable, Equatable, Sendable {
    public let mediaTime: Double
    public let generationID: UInt64

    public init(mediaTime: Double, generationID: UInt64) {
        self.mediaTime = mediaTime
        self.generationID = generationID
    }

    private enum CodingKeys: String, CodingKey {
        case mediaTime = "media_time"
        case generationID = "generation_id"
    }
}

public struct PlayerTime: Codable, Equatable, Sendable {
    public let timePosition: Double
    public let eventSequence: UInt64
    public let generationID: UInt64

    public init(timePosition: Double, eventSequence: UInt64, generationID: UInt64) {
        self.timePosition = timePosition
        self.eventSequence = eventSequence
        self.generationID = generationID
    }

    private enum CodingKeys: String, CodingKey {
        case timePosition = "time_pos"
        case eventSequence = "event_sequence"
        case generationID = "generation_id"
    }
}

public struct PlayerHeartbeat: Codable, Equatable, Sendable {
    public let paused: Bool
    public let volume: Double
    public let muted: Bool
    public let speed: Double
    public let lastTimeEventSequence: UInt64
    public let generationID: UInt64

    public init(
        paused: Bool,
        volume: Double,
        muted: Bool,
        speed: Double,
        lastTimeEventSequence: UInt64,
        generationID: UInt64
    ) {
        self.paused = paused
        self.volume = volume
        self.muted = muted
        self.speed = speed
        self.lastTimeEventSequence = lastTimeEventSequence
        self.generationID = generationID
    }

    private enum CodingKeys: String, CodingKey {
        case paused
        case volume
        case muted
        case speed
        case lastTimeEventSequence = "last_time_event_sequence"
        case generationID = "generation_id"
    }
}

public struct SessionReady: Codable, Equatable, Sendable {
    public let playableStart: Double
    public let coverageEnd: Double
    public let generationID: UInt64

    public init(playableStart: Double, coverageEnd: Double, generationID: UInt64) {
        self.playableStart = playableStart
        self.coverageEnd = coverageEnd
        self.generationID = generationID
    }

    private enum CodingKeys: String, CodingKey {
        case playableStart = "playable_start"
        case coverageEnd = "coverage_end"
        case generationID = "generation_id"
    }
}

public enum ClientMessage: Codable, Equatable, Sendable {
    case sessionOpen(SessionOpen)
    case transportPause(MediaAnchor)
    case transportResume(MediaAnchor)
    case transportSeek(MediaAnchor)
    case playerTime(PlayerTime)
    case playerHeartbeat(PlayerHeartbeat)
    case serviceShutdown

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "session.open":
            self = .sessionOpen(try SessionOpen(from: decoder))
        case "transport.pause":
            self = .transportPause(try MediaAnchor(from: decoder))
        case "transport.resume":
            self = .transportResume(try MediaAnchor(from: decoder))
        case "transport.seek":
            self = .transportSeek(try MediaAnchor(from: decoder))
        case "player.time":
            self = .playerTime(try PlayerTime(from: decoder))
        case "player.heartbeat":
            self = .playerHeartbeat(try PlayerHeartbeat(from: decoder))
        case "service.shutdown":
            self = .serviceShutdown
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unsupported client message type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case let .sessionOpen(message):
            try container.encode("session.open", forKey: .type)
            try container.encode(message.filePath, forKey: .filePath)
            try container.encode(message.trackID, forKey: .trackID)
            try container.encode(message.mediaTime, forKey: .mediaTime)
            try container.encode(message.targetLanguage, forKey: .targetLanguage)
            try container.encode(message.generationID, forKey: .generationID)
        case let .transportPause(anchor):
            try encode(anchor: anchor, type: "transport.pause", into: &container)
        case let .transportResume(anchor):
            try encode(anchor: anchor, type: "transport.resume", into: &container)
        case let .transportSeek(anchor):
            try encode(anchor: anchor, type: "transport.seek", into: &container)
        case let .playerTime(message):
            try container.encode("player.time", forKey: .type)
            try container.encode(message.timePosition, forKey: .timePosition)
            try container.encode(message.eventSequence, forKey: .eventSequence)
            try container.encode(message.generationID, forKey: .generationID)
        case let .playerHeartbeat(message):
            try container.encode("player.heartbeat", forKey: .type)
            try container.encode(message.paused, forKey: .paused)
            try container.encode(message.volume, forKey: .volume)
            try container.encode(message.muted, forKey: .muted)
            try container.encode(message.speed, forKey: .speed)
            try container.encode(message.lastTimeEventSequence, forKey: .lastTimeEventSequence)
            try container.encode(message.generationID, forKey: .generationID)
        case .serviceShutdown:
            try container.encode("service.shutdown", forKey: .type)
        }
    }

    private func encode(
        anchor: MediaAnchor,
        type: String,
        into container: inout KeyedEncodingContainer<CodingKeys>
    ) throws {
        try container.encode(type, forKey: .type)
        try container.encode(anchor.mediaTime, forKey: .mediaTime)
        try container.encode(anchor.generationID, forKey: .generationID)
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case filePath = "file_path"
        case trackID = "track_id"
        case mediaTime = "media_time"
        case targetLanguage = "target_language"
        case generationID = "generation_id"
        case timePosition = "time_pos"
        case eventSequence = "event_sequence"
        case paused
        case volume
        case muted
        case speed
        case lastTimeEventSequence = "last_time_event_sequence"
    }
}

public enum ServerMessage: Codable, Equatable, Sendable {
    case sessionReady(SessionReady)

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        guard type == "session.ready" else {
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unsupported server message type: \(type)"
            )
        }

        self = .sessionReady(try SessionReady(from: decoder))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case let .sessionReady(message):
            try container.encode("session.ready", forKey: .type)
            try container.encode(message.playableStart, forKey: .playableStart)
            try container.encode(message.coverageEnd, forKey: .coverageEnd)
            try container.encode(message.generationID, forKey: .generationID)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case playableStart = "playable_start"
        case coverageEnd = "coverage_end"
        case generationID = "generation_id"
    }
}

public extension JSONDecoder {
    static var sts: JSONDecoder { JSONDecoder() }
}

public extension JSONEncoder {
    static var sts: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
