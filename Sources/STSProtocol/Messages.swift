import Foundation

private let maximumSafeWireInteger: UInt64 = 9_007_199_254_740_991

private func requireSafeWireInteger(
    _ value: UInt64,
    codingPath: [any CodingKey]
) throws {
    guard value <= maximumSafeWireInteger else {
        throw DecodingError.dataCorrupted(.init(
            codingPath: codingPath,
            debugDescription: "Integer exceeds the shared JavaScript-safe wire range"
        ))
    }
}

private func requireEncodableSafeWireInteger<T: BinaryInteger>(
    _ value: T,
    codingPath: [any CodingKey]
) throws {
    guard
        value >= 0,
        let unsigned = UInt64(exactly: value),
        unsigned <= maximumSafeWireInteger
    else {
        throw EncodingError.invalidValue(value, .init(
            codingPath: codingPath,
            debugDescription: "Integer must be nonnegative and JavaScript-safe"
        ))
    }
}

private func requireSafeWireInteger(
    _ value: Int,
    codingPath: [any CodingKey]
) throws {
    guard value >= 0, UInt64(value) <= maximumSafeWireInteger else {
        throw DecodingError.dataCorrupted(.init(
            codingPath: codingPath,
            debugDescription: "Integer must be nonnegative and JavaScript-safe"
        ))
    }
}

public enum TargetLanguage: String, Codable, Equatable, Sendable {
    case simplifiedChinese = "zh-Hans"
}

public struct SessionOpen: Codable, Equatable, Sendable {
    public let filePath: String
    public let trackID: Int
    public let mediaTime: Double
    public let targetLanguage: TargetLanguage
    public let generationID: UInt64

    public init(
        filePath: String,
        trackID: Int,
        mediaTime: Double,
        targetLanguage: TargetLanguage,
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

public enum SessionPhase: String, Codable, Equatable, Sendable {
    case off
    case connecting
    case prebuffering
    case synchronized
    case userPaused = "user_paused"
    case relocating
    case protectionPaused = "protection_paused"
    case originalFallback = "original_fallback"
}

public struct SessionStateUpdate: Codable, Equatable, Sendable {
    public let state: SessionPhase
    public let bufferSeconds: Double
    public let degradationReason: StableError?

    public init(
        state: SessionPhase,
        bufferSeconds: Double,
        degradationReason: StableError?
    ) {
        self.state = state
        self.bufferSeconds = bufferSeconds
        self.degradationReason = degradationReason
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.degradationReason) else {
            throw DecodingError.keyNotFound(CodingKeys.degradationReason, .init(
                codingPath: decoder.codingPath,
                debugDescription: "degradation_reason must be explicit, using null when absent"
            ))
        }
        state = try container.decode(SessionPhase.self, forKey: .state)
        bufferSeconds = try container.decode(Double.self, forKey: .bufferSeconds)
        degradationReason = try container.decodeIfPresent(
            StableError.self,
            forKey: .degradationReason
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(state, forKey: .state)
        try container.encode(bufferSeconds, forKey: .bufferSeconds)
        try container.encode(degradationReason, forKey: .degradationReason)
    }

    private enum CodingKeys: String, CodingKey {
        case state
        case bufferSeconds = "buffer_seconds"
        case degradationReason = "degradation_reason"
    }
}

public struct SessionErrorMessage: Codable, Equatable, Sendable {
    public let code: StableError
    public let retryable: Bool
    public let userMessage: String

    public init(code: StableError, retryable: Bool, userMessage: String) {
        self.code = code
        self.retryable = retryable
        self.userMessage = userMessage
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case retryable
        case userMessage = "user_message"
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
            let message = try SessionOpen(from: decoder)
            try requireSafeWireInteger(
                message.trackID,
                codingPath: decoder.codingPath + [CodingKeys.trackID]
            )
            try requireSafeWireInteger(
                message.generationID,
                codingPath: decoder.codingPath + [CodingKeys.generationID]
            )
            self = .sessionOpen(message)
        case "transport.pause":
            let anchor = try MediaAnchor(from: decoder)
            try requireSafeWireInteger(
                anchor.generationID,
                codingPath: decoder.codingPath + [CodingKeys.generationID]
            )
            self = .transportPause(anchor)
        case "transport.resume":
            let anchor = try MediaAnchor(from: decoder)
            try requireSafeWireInteger(
                anchor.generationID,
                codingPath: decoder.codingPath + [CodingKeys.generationID]
            )
            self = .transportResume(anchor)
        case "transport.seek":
            let anchor = try MediaAnchor(from: decoder)
            try requireSafeWireInteger(
                anchor.generationID,
                codingPath: decoder.codingPath + [CodingKeys.generationID]
            )
            self = .transportSeek(anchor)
        case "player.time":
            let message = try PlayerTime(from: decoder)
            try requireSafeWireInteger(
                message.eventSequence,
                codingPath: decoder.codingPath + [CodingKeys.eventSequence]
            )
            try requireSafeWireInteger(
                message.generationID,
                codingPath: decoder.codingPath + [CodingKeys.generationID]
            )
            self = .playerTime(message)
        case "player.heartbeat":
            let message = try PlayerHeartbeat(from: decoder)
            try requireSafeWireInteger(
                message.lastTimeEventSequence,
                codingPath: decoder.codingPath + [CodingKeys.lastTimeEventSequence]
            )
            try requireSafeWireInteger(
                message.generationID,
                codingPath: decoder.codingPath + [CodingKeys.generationID]
            )
            self = .playerHeartbeat(message)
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
            try requireEncodableSafeWireInteger(
                message.trackID,
                codingPath: encoder.codingPath + [CodingKeys.trackID]
            )
            try requireEncodableSafeWireInteger(
                message.generationID,
                codingPath: encoder.codingPath + [CodingKeys.generationID]
            )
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
            try requireEncodableSafeWireInteger(
                message.eventSequence,
                codingPath: encoder.codingPath + [CodingKeys.eventSequence]
            )
            try requireEncodableSafeWireInteger(
                message.generationID,
                codingPath: encoder.codingPath + [CodingKeys.generationID]
            )
            try container.encode("player.time", forKey: .type)
            try container.encode(message.timePosition, forKey: .timePosition)
            try container.encode(message.eventSequence, forKey: .eventSequence)
            try container.encode(message.generationID, forKey: .generationID)
        case let .playerHeartbeat(message):
            try requireEncodableSafeWireInteger(
                message.lastTimeEventSequence,
                codingPath: encoder.codingPath + [CodingKeys.lastTimeEventSequence]
            )
            try requireEncodableSafeWireInteger(
                message.generationID,
                codingPath: encoder.codingPath + [CodingKeys.generationID]
            )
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
        try requireEncodableSafeWireInteger(
            anchor.generationID,
            codingPath: container.codingPath + [CodingKeys.generationID]
        )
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
    case sessionState(SessionStateUpdate)
    case sessionReady(SessionReady)
    case sessionError(SessionErrorMessage)

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "session.state":
            self = .sessionState(try SessionStateUpdate(from: decoder))
        case "session.ready":
            let message = try SessionReady(from: decoder)
            try requireSafeWireInteger(
                message.generationID,
                codingPath: decoder.codingPath + [CodingKeys.generationID]
            )
            self = .sessionReady(message)
        case "session.error":
            self = .sessionError(try SessionErrorMessage(from: decoder))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unsupported server message type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case let .sessionState(message):
            try container.encode("session.state", forKey: .type)
            try container.encode(message.state, forKey: .state)
            try container.encode(message.bufferSeconds, forKey: .bufferSeconds)
            try container.encode(
                message.degradationReason,
                forKey: .degradationReason
            )
        case let .sessionReady(message):
            try requireEncodableSafeWireInteger(
                message.generationID,
                codingPath: encoder.codingPath + [CodingKeys.generationID]
            )
            try container.encode("session.ready", forKey: .type)
            try container.encode(message.playableStart, forKey: .playableStart)
            try container.encode(message.coverageEnd, forKey: .coverageEnd)
            try container.encode(message.generationID, forKey: .generationID)
        case let .sessionError(message):
            try container.encode("session.error", forKey: .type)
            try container.encode(message.code, forKey: .code)
            try container.encode(message.retryable, forKey: .retryable)
            try container.encode(message.userMessage, forKey: .userMessage)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case state
        case bufferSeconds = "buffer_seconds"
        case degradationReason = "degradation_reason"
        case playableStart = "playable_start"
        case coverageEnd = "coverage_end"
        case generationID = "generation_id"
        case code
        case retryable
        case userMessage = "user_message"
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
