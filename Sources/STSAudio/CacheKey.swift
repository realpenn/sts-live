import CryptoKit
import Foundation

public enum CacheKeyError: Error, Equatable, LocalizedError, Sendable {
    case fileUnavailable
    case invalidFingerprint
    case invalidTrack
    case invalidSetting(String)
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileUnavailable:
            "Cache fingerprint source is not a readable regular file"
        case .invalidFingerprint:
            "Cache fingerprint contains invalid size, time, or SHA-256 values"
        case .invalidTrack:
            "Cache track identity contains invalid audio parameters"
        case .invalidSetting(let name):
            "Cache key setting is invalid: \(name)"
        case .encodingFailed(let message):
            "Cache key encoding failed: \(message)"
        }
    }
}

public struct FileQuickFingerprint: Codable, Equatable, Sendable {
    public static let windowBytes = 4 * 1_024 * 1_024

    public let fileSize: UInt64
    public let modificationTimeNanoseconds: Int64
    public let headSHA256: String
    public let tailSHA256: String

    public init(
        fileSize: UInt64,
        modificationTimeNanoseconds: Int64,
        headSHA256: String,
        tailSHA256: String
    ) {
        self.fileSize = fileSize
        self.modificationTimeNanoseconds = modificationTimeNanoseconds
        self.headSHA256 = headSHA256
        self.tailSHA256 = tailSHA256
    }

    public init(fileURL: URL, fileManager: FileManager = .default) throws {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
        } catch {
            throw CacheKeyError.fileUnavailable
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let sizeNumber = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date
        else {
            throw CacheKeyError.fileUnavailable
        }
        let size = sizeNumber.uint64Value
        let nanoseconds = modified.timeIntervalSince1970 * 1_000_000_000
        guard nanoseconds.isFinite,
              nanoseconds >= Double(Int64.min),
              nanoseconds <= Double(Int64.max)
        else {
            throw CacheKeyError.invalidFingerprint
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw CacheKeyError.fileUnavailable
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: 0)
            let head = try handle.read(upToCount: Self.windowBytes) ?? Data()
            let tailOffset = size > UInt64(Self.windowBytes)
                ? size - UInt64(Self.windowBytes)
                : 0
            try handle.seek(toOffset: tailOffset)
            let tail = try handle.read(upToCount: Self.windowBytes) ?? Data()
            self.init(
                fileSize: size,
                modificationTimeNanoseconds: Int64(nanoseconds.rounded()),
                headSHA256: Self.digest(head),
                tailSHA256: Self.digest(tail)
            )
        } catch let error as CacheKeyError {
            throw error
        } catch {
            throw CacheKeyError.fileUnavailable
        }
    }

    fileprivate func validate() throws {
        guard Self.isSHA256(headSHA256), Self.isSHA256(tailSHA256) else {
            throw CacheKeyError.invalidFingerprint
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

public struct AudioTrackCacheIdentity: Codable, Equatable, Sendable {
    public let trackID: Int
    public let streamIndex: Int
    public let codecName: String
    public let sampleRate: Int
    public let channelCount: Int
    public let channelLayout: String
    public let language: String?

    public init(
        trackID: Int,
        streamIndex: Int,
        codecName: String,
        sampleRate: Int,
        channelCount: Int,
        channelLayout: String,
        language: String?
    ) {
        self.trackID = trackID
        self.streamIndex = streamIndex
        self.codecName = codecName
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.channelLayout = channelLayout
        self.language = language
    }

    fileprivate func validate() throws {
        guard trackID >= 0,
              streamIndex >= 0,
              sampleRate > 0,
              channelCount > 0,
              !codecName.isEmpty,
              !channelLayout.isEmpty
        else {
            throw CacheKeyError.invalidTrack
        }
    }
}

public struct VADCacheSettings: Codable, Equatable, Sendable {
    public let modelVersion: String
    public let ruleVersion: String
    public let sampleRate: Int
    public let frameSampleCount: Int
    public let startThreshold: Double
    public let endThreshold: Double
    public let startFrames: Int
    public let endFrames: Int
    public let paddingSeconds: Double
    public let mergeGapSeconds: Double

    public init(
        modelVersion: String,
        ruleVersion: String,
        sampleRate: Int,
        frameSampleCount: Int,
        startThreshold: Double,
        endThreshold: Double,
        startFrames: Int,
        endFrames: Int,
        paddingSeconds: Double,
        mergeGapSeconds: Double
    ) {
        self.modelVersion = modelVersion
        self.ruleVersion = ruleVersion
        self.sampleRate = sampleRate
        self.frameSampleCount = frameSampleCount
        self.startThreshold = startThreshold
        self.endThreshold = endThreshold
        self.startFrames = startFrames
        self.endFrames = endFrames
        self.paddingSeconds = paddingSeconds
        self.mergeGapSeconds = mergeGapSeconds
    }

    fileprivate func validate() throws {
        try requireNonempty(modelVersion, name: "vad.modelVersion")
        try requireNonempty(ruleVersion, name: "vad.ruleVersion")
        guard sampleRate > 0 else {
            throw CacheKeyError.invalidSetting("vad.sampleRate")
        }
        guard frameSampleCount > 0 else {
            throw CacheKeyError.invalidSetting("vad.frameSampleCount")
        }
        try requireProbability(startThreshold, name: "vad.startThreshold")
        try requireProbability(endThreshold, name: "vad.endThreshold")
        guard startThreshold > endThreshold else {
            throw CacheKeyError.invalidSetting("vad.thresholds")
        }
        guard startFrames > 0 else {
            throw CacheKeyError.invalidSetting("vad.startFrames")
        }
        guard endFrames > 0 else {
            throw CacheKeyError.invalidSetting("vad.endFrames")
        }
        guard paddingSeconds.isFinite, paddingSeconds >= 0 else {
            throw CacheKeyError.invalidSetting("vad.paddingSeconds")
        }
        guard mergeGapSeconds.isFinite, mergeGapSeconds >= 0 else {
            throw CacheKeyError.invalidSetting("vad.mergeGapSeconds")
        }
    }
}

public struct ClassifierRouterCacheSettings: Codable, Equatable, Sendable {
    public let modelVersion: String
    public let projectionVersion: String
    public let windowSampleCount: Int
    public let hopSampleCount: Int
    public let calibrationScale: Double
    public let singingHangoverWindows: Int
    public let singingSingleWindowThreshold: Double
    public let singingConsecutiveWindowThreshold: Double
    public let speechThreshold: Double
    public let maximumDialogueSinging: Double
    public let maximumDialogueHumming: Double
    public let routerRuleVersion: String

    public init(
        modelVersion: String,
        projectionVersion: String,
        windowSampleCount: Int,
        hopSampleCount: Int,
        calibrationScale: Double,
        singingHangoverWindows: Int,
        singingSingleWindowThreshold: Double,
        singingConsecutiveWindowThreshold: Double,
        speechThreshold: Double,
        maximumDialogueSinging: Double,
        maximumDialogueHumming: Double,
        routerRuleVersion: String
    ) {
        self.modelVersion = modelVersion
        self.projectionVersion = projectionVersion
        self.windowSampleCount = windowSampleCount
        self.hopSampleCount = hopSampleCount
        self.calibrationScale = calibrationScale
        self.singingHangoverWindows = singingHangoverWindows
        self.singingSingleWindowThreshold = singingSingleWindowThreshold
        self.singingConsecutiveWindowThreshold = singingConsecutiveWindowThreshold
        self.speechThreshold = speechThreshold
        self.maximumDialogueSinging = maximumDialogueSinging
        self.maximumDialogueHumming = maximumDialogueHumming
        self.routerRuleVersion = routerRuleVersion
    }

    fileprivate func validate() throws {
        try requireNonempty(modelVersion, name: "classifierRouter.modelVersion")
        try requireNonempty(projectionVersion, name: "classifierRouter.projectionVersion")
        try requireNonempty(routerRuleVersion, name: "classifierRouter.routerRuleVersion")
        guard windowSampleCount > 0 else {
            throw CacheKeyError.invalidSetting("classifierRouter.windowSampleCount")
        }
        guard hopSampleCount > 0, hopSampleCount <= windowSampleCount else {
            throw CacheKeyError.invalidSetting("classifierRouter.hopSampleCount")
        }
        guard calibrationScale.isFinite, calibrationScale > 0 else {
            throw CacheKeyError.invalidSetting("classifierRouter.calibrationScale")
        }
        guard singingHangoverWindows >= 0 else {
            throw CacheKeyError.invalidSetting("classifierRouter.singingHangoverWindows")
        }
        try requireProbability(
            singingSingleWindowThreshold,
            name: "classifierRouter.singingSingleWindowThreshold"
        )
        try requireProbability(
            singingConsecutiveWindowThreshold,
            name: "classifierRouter.singingConsecutiveWindowThreshold"
        )
        try requireProbability(speechThreshold, name: "classifierRouter.speechThreshold")
        try requireProbability(
            maximumDialogueSinging,
            name: "classifierRouter.maximumDialogueSinging"
        )
        try requireProbability(
            maximumDialogueHumming,
            name: "classifierRouter.maximumDialogueHumming"
        )
        guard singingSingleWindowThreshold >= singingConsecutiveWindowThreshold else {
            throw CacheKeyError.invalidSetting("classifierRouter.singingThresholds")
        }
    }
}

public enum VoiceCacheMode: Equatable, Sendable {
    case geminiNative
    case stableSystem(identifier: String)

    fileprivate func validate() throws {
        if case .stableSystem(let identifier) = self {
            try requireNonempty(identifier, name: "voice.identifier")
        }
    }
}

extension VoiceCacheMode: Codable {
    private enum Kind: String, Codable {
        case geminiNative = "gemini_native"
        case stableSystem = "stable_system"
    }

    private enum CodingKeys: String, CodingKey {
        case kind, identifier
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .geminiNative:
            self = .geminiNative
        case .stableSystem:
            self = .stableSystem(
                identifier: try container.decode(String.self, forKey: .identifier)
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .geminiNative:
            try container.encode(Kind.geminiNative, forKey: .kind)
        case .stableSystem(let identifier):
            try container.encode(Kind.stableSystem, forKey: .kind)
            try container.encode(identifier, forKey: .identifier)
        }
    }
}

public struct MixCacheSettings: Codable, Equatable, Sendable {
    public let outputSampleRate: Int
    public let outputChannelCount: Int
    public let residualDB: Double
    public let routeCrossfadeMilliseconds: Int
    public let modeCrossfadeMilliseconds: Int

    public init(
        outputSampleRate: Int,
        outputChannelCount: Int,
        residualDB: Double,
        routeCrossfadeMilliseconds: Int,
        modeCrossfadeMilliseconds: Int
    ) {
        self.outputSampleRate = outputSampleRate
        self.outputChannelCount = outputChannelCount
        self.residualDB = residualDB
        self.routeCrossfadeMilliseconds = routeCrossfadeMilliseconds
        self.modeCrossfadeMilliseconds = modeCrossfadeMilliseconds
    }

    fileprivate func validate() throws {
        guard outputSampleRate == 48_000 else {
            throw CacheKeyError.invalidSetting("mix.outputSampleRate")
        }
        guard outputChannelCount == 2 else {
            throw CacheKeyError.invalidSetting("mix.outputChannelCount")
        }
        guard residualDB.isFinite, residualDB <= 0 else {
            throw CacheKeyError.invalidSetting("mix.residualDB")
        }
        guard routeCrossfadeMilliseconds > 0 else {
            throw CacheKeyError.invalidSetting("mix.routeCrossfadeMilliseconds")
        }
        guard modeCrossfadeMilliseconds > 0 else {
            throw CacheKeyError.invalidSetting("mix.modeCrossfadeMilliseconds")
        }
    }
}

public struct CacheKey: Codable, Equatable, Sendable {
    public let file: FileQuickFingerprint
    public let track: AudioTrackCacheIdentity
    public let targetLanguage: String
    public let separatorBackend: String
    public let separatorModelVersion: String
    public let vad: VADCacheSettings
    public let classifierRouter: ClassifierRouterCacheSettings
    public let translationProvider: String
    public let translationModel: String
    public let voice: VoiceCacheMode
    public let mix: MixCacheSettings
    public let cacheModeVersion: String

    public init(
        file: FileQuickFingerprint,
        track: AudioTrackCacheIdentity,
        targetLanguage: String,
        separatorBackend: String,
        separatorModelVersion: String,
        vad: VADCacheSettings,
        classifierRouter: ClassifierRouterCacheSettings,
        translationProvider: String,
        translationModel: String,
        voice: VoiceCacheMode,
        mix: MixCacheSettings,
        cacheModeVersion: String
    ) {
        self.file = file
        self.track = track
        self.targetLanguage = targetLanguage
        self.separatorBackend = separatorBackend
        self.separatorModelVersion = separatorModelVersion
        self.vad = vad
        self.classifierRouter = classifierRouter
        self.translationProvider = translationProvider
        self.translationModel = translationModel
        self.voice = voice
        self.mix = mix
        self.cacheModeVersion = cacheModeVersion
    }

    public func digest() throws -> String {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(self)
            return SHA256.hash(data: data)
                .map { String(format: "%02x", $0) }
                .joined()
        } catch let error as CacheKeyError {
            throw error
        } catch {
            throw CacheKeyError.encodingFailed(error.localizedDescription)
        }
    }

    private func validate() throws {
        try file.validate()
        try track.validate()
        try vad.validate()
        try classifierRouter.validate()
        try voice.validate()
        try mix.validate()
        let required: [(String, String)] = [
            ("targetLanguage", targetLanguage),
            ("separatorBackend", separatorBackend),
            ("separatorModelVersion", separatorModelVersion),
            ("translationProvider", translationProvider),
            ("translationModel", translationModel),
            ("cacheModeVersion", cacheModeVersion),
        ]
        if let invalid = required.first(where: { isBlank($0.1) }) {
            throw CacheKeyError.invalidSetting(invalid.0)
        }
    }
}

private func isBlank(_ value: String) -> Bool {
    value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

private func requireNonempty(_ value: String, name: String) throws {
    guard !isBlank(value) else {
        throw CacheKeyError.invalidSetting(name)
    }
}

private func requireProbability(_ value: Double, name: String) throws {
    guard value.isFinite, (0...1).contains(value) else {
        throw CacheKeyError.invalidSetting(name)
    }
}
