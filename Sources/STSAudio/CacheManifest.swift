import Foundation

public enum CacheShardStatus: String, Codable, Equatable, Sendable {
    case complete
}

public struct CacheShardRecord: Codable, Equatable, Sendable {
    public let index: Int
    public let fileName: String
    public let startTime: Double
    public let endTime: Double
    public let frameCount: Int
    public let byteCount: UInt64
    public let sha256: String
    public let status: CacheShardStatus
    public let generatedAt: Date
    public var lastAccessedAt: Date

    public init(
        index: Int,
        fileName: String,
        startTime: Double,
        endTime: Double,
        frameCount: Int,
        byteCount: UInt64,
        sha256: String,
        status: CacheShardStatus = .complete,
        generatedAt: Date,
        lastAccessedAt: Date
    ) {
        self.index = index
        self.fileName = fileName
        self.startTime = startTime
        self.endTime = endTime
        self.frameCount = frameCount
        self.byteCount = byteCount
        self.sha256 = sha256
        self.status = status
        self.generatedAt = generatedAt
        self.lastAccessedAt = lastAccessedAt
    }
}

public struct CacheManifest: Codable, Equatable, Sendable {
    public let modeVersion: String
    public let keyDigest: String
    public let key: CacheKey
    public let createdAt: Date
    public var updatedAt: Date
    public var lastAccessedAt: Date
    public var shards: [CacheShardRecord]

    public init(
        modeVersion: String,
        keyDigest: String,
        key: CacheKey,
        createdAt: Date,
        updatedAt: Date,
        lastAccessedAt: Date,
        shards: [CacheShardRecord]
    ) {
        self.modeVersion = modeVersion
        self.keyDigest = keyDigest
        self.key = key
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastAccessedAt = lastAccessedAt
        self.shards = shards
    }
}
