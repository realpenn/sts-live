import AVFoundation
import CryptoKit
import Foundation
import STSMedia

private struct AudioCacheOperationLease: Sendable {
    let rootEpoch: UInt64
    let namespaceEpoch: UInt64
}

private final class AudioCacheProcessCoordinator: @unchecked Sendable {
    static let shared = AudioCacheProcessCoordinator()

    private struct NamespaceState {
        var ownerID: UUID
        var generationID: UInt64
        var epoch: UInt64
    }

    private let lock = NSRecursiveLock()
    private var rootEpochs: [String: UInt64] = [:]
    private var namespaces: [String: NamespaceState] = [:]

    private init() {}

    func claimAndPerform<Value>(
        rootPath: String,
        namespacePath: String,
        ownerID: UUID,
        generationID: UInt64,
        operation: () throws -> Value
    ) throws -> (value: Value, rootEpoch: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        let rootEpoch = rootEpochs[rootPath, default: 0]
        let namespaceEpoch = (namespaces[namespacePath]?.epoch ?? 0) &+ 1
        namespaces[namespacePath] = NamespaceState(
            ownerID: ownerID,
            generationID: generationID,
            epoch: namespaceEpoch
        )
        return (try operation(), rootEpoch)
    }

    func begin(
        rootPath: String,
        namespacePath: String,
        ownerID: UUID,
        generationID: UInt64,
        expectedRootEpoch: UInt64
    ) throws -> AudioCacheOperationLease {
        lock.lock()
        defer { lock.unlock() }
        let state = try validateOwner(
            rootPath: rootPath,
            namespacePath: namespacePath,
            ownerID: ownerID,
            generationID: generationID,
            expectedRootEpoch: expectedRootEpoch
        )
        return AudioCacheOperationLease(
            rootEpoch: expectedRootEpoch,
            namespaceEpoch: state.epoch
        )
    }

    func activate(
        rootPath: String,
        namespacePath: String,
        ownerID: UUID,
        generationID: UInt64,
        expectedRootEpoch: UInt64
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard rootEpochs[rootPath, default: 0] == expectedRootEpoch,
              var state = namespaces[namespacePath],
              state.ownerID == ownerID
        else {
            throw AudioCacheError.operationInvalidated
        }
        state.generationID = generationID
        state.epoch &+= 1
        namespaces[namespacePath] = state
    }

    func withValidLease<Value>(
        rootPath: String,
        namespacePath: String,
        ownerID: UUID,
        generationID: UInt64,
        lease: AudioCacheOperationLease,
        operation: () throws -> Value
    ) throws -> Value {
        lock.lock()
        defer { lock.unlock() }
        let state = try validateOwner(
            rootPath: rootPath,
            namespacePath: namespacePath,
            ownerID: ownerID,
            generationID: generationID,
            expectedRootEpoch: lease.rootEpoch
        )
        guard state.epoch == lease.namespaceEpoch else {
            throw AudioCacheError.operationInvalidated
        }
        return try operation()
    }

    func clearNamespace<Value>(
        rootPath: String,
        namespacePath: String,
        ownerID: UUID,
        generationID: UInt64,
        expectedRootEpoch: UInt64,
        operation: () throws -> Value
    ) throws -> Value {
        lock.lock()
        defer { lock.unlock() }
        var state = try validateOwner(
            rootPath: rootPath,
            namespacePath: namespacePath,
            ownerID: ownerID,
            generationID: generationID,
            expectedRootEpoch: expectedRootEpoch
        )
        state.epoch &+= 1
        namespaces[namespacePath] = state
        return try operation()
    }

    func clearRoot<Value>(
        rootPath: String,
        namespacePath: String,
        ownerID: UUID,
        generationID: UInt64,
        expectedRootEpoch: UInt64,
        operation: (_ newRootEpoch: UInt64) throws -> Value
    ) throws -> Value {
        lock.lock()
        defer { lock.unlock() }
        var state = try validateOwner(
            rootPath: rootPath,
            namespacePath: namespacePath,
            ownerID: ownerID,
            generationID: generationID,
            expectedRootEpoch: expectedRootEpoch
        )
        let newRootEpoch = expectedRootEpoch &+ 1
        rootEpochs[rootPath] = newRootEpoch
        state.epoch &+= 1
        namespaces[namespacePath] = state
        return try operation(newRootEpoch)
    }

    func invalidateNamespaceForEviction(namespacePath: String) {
        lock.lock()
        defer { lock.unlock() }
        namespaces.removeValue(forKey: namespacePath)
    }

    private func validateOwner(
        rootPath: String,
        namespacePath: String,
        ownerID: UUID,
        generationID: UInt64,
        expectedRootEpoch: UInt64
    ) throws -> NamespaceState {
        guard rootEpochs[rootPath, default: 0] == expectedRootEpoch,
              let state = namespaces[namespacePath],
              state.ownerID == ownerID
        else {
            throw AudioCacheError.operationInvalidated
        }
        guard state.generationID == generationID else {
            throw AudioCacheError.staleGeneration
        }
        return state
    }
}

public enum AudioCacheError: Error, Equatable, LocalizedError, Sendable {
    case staleGeneration
    case operationInvalidated
    case invalidShardIndex
    case invalidBlock
    case shardTooShort
    case shardTooLong
    case manifestInvalid
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .staleGeneration:
            "Only the active generation may commit an audio cache shard"
        case .operationInvalidated:
            "The cache operation was invalidated by ownership, clear, or eviction"
        case .invalidShardIndex:
            "Audio cache shard indexes must be nonnegative"
        case .invalidBlock:
            "Audio cache accepts finite 48 kHz stereo blocks with matching media ranges"
        case .shardTooShort:
            "Nonterminal audio cache shards must fill the 20 second media window"
        case .shardTooLong:
            "Audio cache shards may not exceed the 20 second media window"
        case .manifestInvalid:
            "Audio cache manifest does not match its semantic cache namespace"
        case .ioFailure(let message):
            "Audio cache I/O failed: \(message)"
        }
    }
}

public enum AudioCacheShardExtent: String, Codable, Equatable, Sendable {
    case fullWindow = "full_window"
    case terminal
}

public actor AudioCache {
    public static let defaultMaximumBytes: UInt64 = 20 * 1_024 * 1_024 * 1_024
    public static let shardDurationSeconds = 20.0

    public nonisolated let rootURL: URL
    public nonisolated let namespaceURL: URL
    public nonisolated let manifestURL: URL
    public nonisolated let temporaryURL: URL

    private let key: CacheKey
    private let keyDigest: String
    private let maximumBytes: UInt64
    private let ownerID: UUID
    private var activeGenerationID: UInt64
    private var rootLeaseEpoch: UInt64
    private var manifest: CacheManifest
    private var inFlightEncodingCount = 0
    private var inFlightDecodingCount = 0

    public init(
        rootURL: URL,
        key: CacheKey,
        activeGenerationID: UInt64,
        maximumBytes: UInt64 = AudioCache.defaultMaximumBytes
    ) throws {
        let digest = try key.digest()
        let namespace = rootURL.appendingPathComponent(digest, isDirectory: true)
        let manifestURL = namespace.appendingPathComponent("manifest.json")
        let temporary = namespace.appendingPathComponent(".tmp", isDirectory: true)
        let ownerID = UUID()
        let rootPath = rootURL.standardizedFileURL.path
        let namespacePath = namespace.standardizedFileURL.path
        let claimed = try AudioCacheProcessCoordinator.shared.claimAndPerform(
            rootPath: rootPath,
            namespacePath: namespacePath,
            ownerID: ownerID,
            generationID: activeGenerationID
        ) {
            let fileManager = FileManager.default
            do {
                try fileManager.createDirectory(at: namespace, withIntermediateDirectories: true)
                if fileManager.fileExists(atPath: temporary.path) {
                    try fileManager.removeItem(at: temporary)
                }
                try fileManager.createDirectory(at: temporary, withIntermediateDirectories: true)
            } catch {
                throw AudioCacheError.ioFailure(error.localizedDescription)
            }

            var loaded: CacheManifest
            if fileManager.fileExists(atPath: manifestURL.path) {
                loaded = try Self.loadManifest(at: manifestURL)
                guard loaded.keyDigest == digest,
                      loaded.key == key,
                      loaded.modeVersion == key.cacheModeVersion,
                      Self.isValid(loaded)
                else {
                    throw AudioCacheError.manifestInvalid
                }
            } else {
                let now = Date()
                loaded = CacheManifest(
                    modeVersion: key.cacheModeVersion,
                    keyDigest: digest,
                    key: key,
                    createdAt: now,
                    updatedAt: now,
                    lastAccessedAt: now,
                    shards: []
                )
                try Self.persist(loaded, to: manifestURL)
            }
            try Self.recoverNamespace(
                at: namespace,
                temporaryURL: temporary,
                manifestURL: manifestURL,
                manifest: &loaded
            )
            return loaded
        }
        self.rootURL = rootURL
        namespaceURL = namespace
        self.manifestURL = manifestURL
        temporaryURL = temporary
        self.key = key
        keyDigest = digest
        self.maximumBytes = maximumBytes
        self.ownerID = ownerID
        self.activeGenerationID = activeGenerationID
        rootLeaseEpoch = claimed.rootEpoch
        manifest = claimed.value
    }

    public func urlForShard(_ index: Int) -> URL {
        let fileName = manifest.shards.first(where: { $0.index == index })?.fileName
            ?? Self.legacyShardFileName(index)
        return namespaceURL.appendingPathComponent(fileName)
    }

    public func activate(generationID: UInt64) throws {
        try AudioCacheProcessCoordinator.shared.activate(
            rootPath: rootURL.standardizedFileURL.path,
            namespacePath: namespaceURL.standardizedFileURL.path,
            ownerID: ownerID,
            generationID: generationID,
            expectedRootEpoch: rootLeaseEpoch
        )
        activeGenerationID = generationID
    }

    public func manifestSnapshot() -> CacheManifest {
        manifest
    }

    func hasInFlightEncoding() -> Bool {
        inFlightEncodingCount > 0
    }

    func hasInFlightDecoding() -> Bool {
        inFlightDecodingCount > 0
    }

    public func write(
        shard index: Int,
        block: PCMBlock,
        extent: AudioCacheShardExtent = .fullWindow
    ) async throws {
        guard index >= 0 else { throw AudioCacheError.invalidShardIndex }
        guard block.generationID == activeGenerationID else {
            throw AudioCacheError.staleGeneration
        }
        let lease = try AudioCacheProcessCoordinator.shared.begin(
            rootPath: rootURL.standardizedFileURL.path,
            namespacePath: namespaceURL.standardizedFileURL.path,
            ownerID: ownerID,
            generationID: block.generationID,
            expectedRootEpoch: rootLeaseEpoch
        )
        try validate(block, extent: extent)
        let temporaryFile = temporaryURL.appendingPathComponent(
            "\(String(format: "%08d", index)).\(UUID().uuidString).caf"
        )
        defer { try? FileManager.default.removeItem(at: temporaryFile) }
        inFlightEncodingCount += 1
        do {
            try await Task.detached(priority: .utility) {
                try Self.encode(block, to: temporaryFile)
            }.value
            inFlightEncodingCount -= 1
        } catch {
            inFlightEncodingCount -= 1
            try AudioCacheProcessCoordinator.shared.withValidLease(
                rootPath: rootURL.standardizedFileURL.path,
                namespacePath: namespaceURL.standardizedFileURL.path,
                ownerID: ownerID,
                generationID: block.generationID,
                lease: lease
            ) {}
            throw error
        }
        try AudioCacheProcessCoordinator.shared.withValidLease(
            rootPath: rootURL.standardizedFileURL.path,
            namespacePath: namespaceURL.standardizedFileURL.path,
            ownerID: ownerID,
            generationID: block.generationID,
            lease: lease
        ) {}

        let data: Data
        do {
            data = try Data(contentsOf: temporaryFile, options: .mappedIfSafe)
        } catch {
            try AudioCacheProcessCoordinator.shared.withValidLease(
                rootPath: rootURL.standardizedFileURL.path,
                namespacePath: namespaceURL.standardizedFileURL.path,
                ownerID: ownerID,
                generationID: block.generationID,
                lease: lease
            ) {}
            throw AudioCacheError.ioFailure(error.localizedDescription)
        }
        let digest = Self.sha256(data)
        let finalURL = namespaceURL.appendingPathComponent(
            Self.shardFileName(index, sha256: digest)
        )
        let now = Date()
        let record = CacheShardRecord(
            index: index,
            fileName: finalURL.lastPathComponent,
            startTime: block.range.lowerBound,
            endTime: block.range.upperBound,
            frameCount: block.frameCount,
            byteCount: UInt64(data.count),
            sha256: digest,
            generatedAt: now,
            lastAccessedAt: now
        )

        try AudioCacheProcessCoordinator.shared.withValidLease(
            rootPath: rootURL.standardizedFileURL.path,
            namespacePath: namespaceURL.standardizedFileURL.path,
            ownerID: ownerID,
            generationID: block.generationID,
            lease: lease
        ) {
            let replacedRecord = manifest.shards.first { $0.index == index }
            try Self.commitContentAddressed(
                temporaryFile,
                at: finalURL,
                expectedSHA256: digest,
                expectedByteCount: UInt64(data.count)
            )
            var updated = manifest
            updated.shards.removeAll { $0.index == index }
            updated.shards.append(record)
            updated.shards.sort { $0.index < $1.index }
            updated.updatedAt = now
            updated.lastAccessedAt = now
            try Self.persist(updated, to: manifestURL)
            manifest = updated
            if let replacedRecord, replacedRecord.fileName != record.fileName {
                try? FileManager.default.removeItem(
                    at: namespaceURL.appendingPathComponent(replacedRecord.fileName)
                )
            }
            try enforceLRULimit()
        }
    }

    public func read(shard index: Int) async throws -> PCMBlock? {
        guard index >= 0 else { throw AudioCacheError.invalidShardIndex }
        let requestedGenerationID = activeGenerationID
        let lease = try AudioCacheProcessCoordinator.shared.begin(
            rootPath: rootURL.standardizedFileURL.path,
            namespacePath: namespaceURL.standardizedFileURL.path,
            ownerID: ownerID,
            generationID: requestedGenerationID,
            expectedRootEpoch: rootLeaseEpoch
        )
        guard let record = manifest.shards.first(where: { $0.index == index }),
              record.status == .complete
        else {
            return nil
        }
        let url = namespaceURL.appendingPathComponent(record.fileName)
        let samples: [Float]
        inFlightDecodingCount += 1
        do {
            samples = try await Task.detached(priority: .utility) {
                try Self.readVerified(record: record, at: url)
            }.value
            inFlightDecodingCount -= 1
        } catch {
            inFlightDecodingCount -= 1
            return try AudioCacheProcessCoordinator.shared.withValidLease(
                rootPath: rootURL.standardizedFileURL.path,
                namespacePath: namespaceURL.standardizedFileURL.path,
                ownerID: ownerID,
                generationID: requestedGenerationID,
                lease: lease
            ) {
                try invalidate(record)
                return nil
            }
        }
        return try AudioCacheProcessCoordinator.shared.withValidLease(
            rootPath: rootURL.standardizedFileURL.path,
            namespacePath: namespaceURL.standardizedFileURL.path,
            ownerID: ownerID,
            generationID: requestedGenerationID,
            lease: lease
        ) {
            guard manifest.shards.first(where: { $0.index == index }) == record
            else {
                return nil
            }
            guard record.frameCount <= Int.max / 2,
                  samples.count == record.frameCount * 2
            else {
                try invalidate(record)
                return nil
            }
            let now = Date()
            var updated = manifest
            if let position = updated.shards.firstIndex(where: { $0.index == index }) {
                updated.shards[position].lastAccessedAt = now
            }
            updated.lastAccessedAt = now
            updated.updatedAt = now
            try Self.persist(updated, to: manifestURL)
            manifest = updated
            return PCMBlock(
                samples: samples,
                range: record.startTime..<record.endTime,
                generationID: requestedGenerationID
            )
        }
    }

    public func totalUsageBytes() throws -> UInt64 {
        try Self.directorySize(rootURL)
    }

    public func clearCurrentNamespace() throws {
        try AudioCacheProcessCoordinator.shared.clearNamespace(
            rootPath: rootURL.standardizedFileURL.path,
            namespacePath: namespaceURL.standardizedFileURL.path,
            ownerID: ownerID,
            generationID: activeGenerationID,
            expectedRootEpoch: rootLeaseEpoch
        ) {
            do {
                try FileManager.default.removeItem(at: namespaceURL)
                try FileManager.default.createDirectory(
                    at: temporaryURL,
                    withIntermediateDirectories: true
                )
            } catch {
                throw AudioCacheError.ioFailure(error.localizedDescription)
            }
            let now = Date()
            manifest = CacheManifest(
                modeVersion: key.cacheModeVersion,
                keyDigest: keyDigest,
                key: key,
                createdAt: now,
                updatedAt: now,
                lastAccessedAt: now,
                shards: []
            )
            try Self.persist(manifest, to: manifestURL)
        }
    }

    public func clearAll() throws {
        try AudioCacheProcessCoordinator.shared.clearRoot(
            rootPath: rootURL.standardizedFileURL.path,
            namespacePath: namespaceURL.standardizedFileURL.path,
            ownerID: ownerID,
            generationID: activeGenerationID,
            expectedRootEpoch: rootLeaseEpoch
        ) { newRootEpoch in
            rootLeaseEpoch = newRootEpoch
            do {
                if FileManager.default.fileExists(atPath: rootURL.path) {
                    try FileManager.default.removeItem(at: rootURL)
                }
                try FileManager.default.createDirectory(
                    at: temporaryURL,
                    withIntermediateDirectories: true
                )
            } catch {
                throw AudioCacheError.ioFailure(error.localizedDescription)
            }
            let now = Date()
            manifest = CacheManifest(
                modeVersion: key.cacheModeVersion,
                keyDigest: keyDigest,
                key: key,
                createdAt: now,
                updatedAt: now,
                lastAccessedAt: now,
                shards: []
            )
            try Self.persist(manifest, to: manifestURL)
        }
    }

    private func validate(
        _ block: PCMBlock,
        extent: AudioCacheShardExtent
    ) throws {
        guard block.format == .float32Stereo48k,
              block.frameCount > 0,
              block.samples.count == block.frameCount * 2,
              block.samples.allSatisfy(\.isFinite),
              block.samples.allSatisfy({ abs($0) <= 1 }),
              block.range.lowerBound.isFinite,
              block.range.upperBound.isFinite,
              block.range.lowerBound >= 0,
              block.range.upperBound > block.range.lowerBound
        else {
            throw AudioCacheError.invalidBlock
        }
        let sampleDuration = Double(block.frameCount) / 48_000
        let mediaDuration = block.range.upperBound - block.range.lowerBound
        guard abs(sampleDuration - mediaDuration) <= 1.0 / 48_000 else {
            throw AudioCacheError.invalidBlock
        }
        guard mediaDuration <= Self.shardDurationSeconds + 1.0 / 48_000 else {
            throw AudioCacheError.shardTooLong
        }
        if extent == .fullWindow {
            let expectedFrameCount = Int(Self.shardDurationSeconds * 48_000)
            guard block.frameCount == expectedFrameCount else {
                throw AudioCacheError.shardTooShort
            }
        }
    }

    private static func encode(_ block: PCMBlock, to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatAppleLossless),
            AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitDepthHintKey: 32,
        ]
        do {
            let audio = try AudioSamples(
                samples: block.samples,
                sampleRate: 48_000,
                channelCount: 2
            )
            let format = try audioFormat(sampleRate: 48_000, channelCount: 2)
            let buffer = try makeAudioBuffer(audio, format: format)
            try autoreleasepool {
                let file = try AVAudioFile(
                    forWriting: url,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                try file.write(from: buffer)
            }
        } catch let error as AudioCacheError {
            throw error
        } catch {
            throw AudioCacheError.ioFailure(error.localizedDescription)
        }
    }

    private static func decode(_ url: URL) throws -> [Float] {
        do {
            let file = try AVAudioFile(
                forReading: url,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            guard file.processingFormat.sampleRate == 48_000,
                  file.processingFormat.channelCount == 2,
                  file.length > 0,
                  file.length <= AVAudioFramePosition(UInt32.max),
                  let buffer = AVAudioPCMBuffer(
                      pcmFormat: file.processingFormat,
                      frameCapacity: AVAudioFrameCount(file.length)
                  )
            else {
                throw AudioCacheError.invalidBlock
            }
            try file.read(into: buffer)
            let samples = try interleavedAudioSamples(buffer, channelCount: 2)
            guard !samples.isEmpty, samples.allSatisfy(\.isFinite) else {
                throw AudioCacheError.invalidBlock
            }
            return samples
        } catch let error as AudioCacheError {
            throw error
        } catch {
            throw AudioCacheError.ioFailure(error.localizedDescription)
        }
    }

    private func invalidate(_ record: CacheShardRecord) throws {
        guard manifest.shards.first(where: { $0.index == record.index }) == record else {
            return
        }
        try? FileManager.default.removeItem(
            at: namespaceURL.appendingPathComponent(record.fileName)
        )
        var updated = manifest
        updated.shards.removeAll { $0.index == record.index }
        updated.updatedAt = Date()
        try Self.persist(updated, to: manifestURL)
        manifest = updated
    }

    private static func readVerified(
        record: CacheShardRecord,
        at url: URL
    ) throws -> [Float] {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw AudioCacheError.ioFailure(error.localizedDescription)
        }
        guard UInt64(data.count) == record.byteCount,
              sha256(data) == record.sha256
        else {
            throw AudioCacheError.invalidBlock
        }
        return try decode(url)
    }

    private func enforceLRULimit() throws {
        var usage = try Self.directorySize(rootURL)
        guard usage > maximumBytes else { return }
        let fileManager = FileManager.default
        let directories: [URL]
        do {
            directories = try fileManager.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw AudioCacheError.ioFailure(error.localizedDescription)
        }
        var candidates = [(url: URL, lastAccessedAt: Date)]()
        let currentNamespacePath = namespaceURL.standardizedFileURL.path
        for directory in directories
        where directory.standardizedFileURL.path != currentNamespacePath
        {
            let values = try? directory.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let candidateManifest = directory.appendingPathComponent("manifest.json")
            let accessed = (try? Self.loadManifest(at: candidateManifest).lastAccessedAt)
                ?? .distantPast
            candidates.append((directory, accessed))
        }
        candidates.sort {
            if $0.lastAccessedAt == $1.lastAccessedAt {
                return $0.url.lastPathComponent < $1.url.lastPathComponent
            }
            return $0.lastAccessedAt < $1.lastAccessedAt
        }
        for candidate in candidates where usage > maximumBytes {
            do {
                AudioCacheProcessCoordinator.shared.invalidateNamespaceForEviction(
                    namespacePath: candidate.url.standardizedFileURL.path
                )
                try fileManager.removeItem(at: candidate.url)
            } catch {
                throw AudioCacheError.ioFailure(error.localizedDescription)
            }
            usage = try Self.directorySize(rootURL)
        }
        while usage > maximumBytes,
              let oldest = manifest.shards.min(by: {
                  if $0.lastAccessedAt == $1.lastAccessedAt {
                      return $0.index < $1.index
                  }
                  return $0.lastAccessedAt < $1.lastAccessedAt
              })
        {
            let url = namespaceURL.appendingPathComponent(oldest.fileName)
            try? fileManager.removeItem(at: url)
            manifest.shards.removeAll { $0.index == oldest.index }
            manifest.updatedAt = Date()
            try Self.persist(manifest, to: manifestURL)
            usage = try Self.directorySize(rootURL)
        }
    }

    private static func recoverNamespace(
        at namespaceURL: URL,
        temporaryURL: URL,
        manifestURL: URL,
        manifest: inout CacheManifest
    ) throws {
        let fileManager = FileManager.default
        let committedNames = Set(manifest.shards.map(\.fileName))
        let contents: [URL]
        do {
            contents = try fileManager.contentsOfDirectory(
                at: namespaceURL,
                includingPropertiesForKeys: nil
            )
        } catch {
            throw AudioCacheError.ioFailure(error.localizedDescription)
        }
        for item in contents where item.pathExtension.lowercased() == "caf" {
            if !committedNames.contains(item.lastPathComponent) {
                try? fileManager.removeItem(at: item)
            }
        }
        let valid = manifest.shards.filter {
            fileManager.fileExists(
                atPath: namespaceURL.appendingPathComponent($0.fileName).path
            )
        }
        if valid != manifest.shards {
            manifest.shards = valid
            manifest.updatedAt = Date()
            try persist(manifest, to: manifestURL)
        }
        if !fileManager.fileExists(atPath: temporaryURL.path) {
            do {
                try fileManager.createDirectory(at: temporaryURL, withIntermediateDirectories: true)
            } catch {
                throw AudioCacheError.ioFailure(error.localizedDescription)
            }
        }
    }

    private static func commitContentAddressed(
        _ source: URL,
        at destination: URL,
        expectedSHA256: String,
        expectedByteCount: UInt64
    ) throws {
        let fileManager = FileManager.default
        do {
            if fileManager.fileExists(atPath: destination.path) {
                let existing = try Data(contentsOf: destination, options: .mappedIfSafe)
                guard UInt64(existing.count) == expectedByteCount,
                      sha256(existing) == expectedSHA256
                else {
                    throw AudioCacheError.ioFailure(
                        "content-addressed shard does not match its filename"
                    )
                }
                try fileManager.removeItem(at: source)
                return
            }
            try fileManager.moveItem(at: source, to: destination)
        } catch let error as AudioCacheError {
            throw error
        } catch {
            throw AudioCacheError.ioFailure(error.localizedDescription)
        }
    }

    private static func loadManifest(at url: URL) throws -> CacheManifest {
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            return try decoder.decode(CacheManifest.self, from: data)
        } catch {
            throw AudioCacheError.manifestInvalid
        }
    }

    private static func isValid(_ manifest: CacheManifest) -> Bool {
        guard !manifest.modeVersion.isEmpty,
              manifest.keyDigest.count == 64,
              manifest.createdAt.timeIntervalSince1970.isFinite,
              manifest.updatedAt.timeIntervalSince1970.isFinite,
              manifest.lastAccessedAt.timeIntervalSince1970.isFinite,
              manifest.shards.map(\.index) == manifest.shards.map(\.index).sorted(),
              Set(manifest.shards.map(\.index)).count == manifest.shards.count
        else {
            return false
        }
        return manifest.shards.allSatisfy { record in
            guard record.index >= 0,
                  record.frameCount > 0,
                  record.frameCount <= Int.max / 2,
                  record.startTime.isFinite,
                  record.endTime.isFinite,
                  record.startTime >= 0,
                  record.endTime > record.startTime,
                  record.byteCount > 0,
                  record.status == .complete,
                  record.generatedAt.timeIntervalSince1970.isFinite,
                  record.lastAccessedAt.timeIntervalSince1970.isFinite,
                  isSHA256(record.sha256),
                  record.fileName == shardFileName(record.index, sha256: record.sha256)
            else {
                return false
            }
            let mediaDuration = record.endTime - record.startTime
            let frameDuration = Double(record.frameCount) / 48_000
            return mediaDuration <= shardDurationSeconds + 1.0 / 48_000
                && abs(mediaDuration - frameDuration) <= 1.0 / 48_000
        }
    }

    private static func persist(_ manifest: CacheManifest, to url: URL) throws {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(manifest).write(to: url, options: .atomic)
        } catch {
            throw AudioCacheError.ioFailure(error.localizedDescription)
        }
    }

    private static func directorySize(_ directory: URL) throws -> UInt64 {
        guard FileManager.default.fileExists(atPath: directory.path) else { return 0 }
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw AudioCacheError.ioFailure("could not enumerate \(directory.path)")
        }
        var total: UInt64 = 0
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { continue }
            let size = UInt64(max(0, values.fileSize ?? 0))
            let (next, overflow) = total.addingReportingOverflow(size)
            total = overflow ? .max : next
        }
        return total
    }

    private static func shardFileName(_ index: Int, sha256: String) -> String {
        String(format: "%08d-%@.caf", index, sha256)
    }

    private static func legacyShardFileName(_ index: Int) -> String {
        String(format: "%08d.caf", index)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}
