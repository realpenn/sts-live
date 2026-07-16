import AVFoundation
import CryptoKit
import Foundation
import STSMedia
@testable import STSAudio
import Testing

@Suite struct AudioCacheTests {
    @Test func newerInstanceInvalidatesOlderInstanceForTheSameNamespace() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try AudioCache(
            rootURL: fixture.root,
            key: audioCacheKeyFixture(),
            activeGenerationID: 7
        )

        await #expect(throws: AudioCacheError.operationInvalidated) {
            try await fixture.cache.write(
                shard: 0,
                block: cacheBlock(shard: 0, generationID: 7),
                extent: .terminal
            )
        }
        #expect((await fixture.cache.manifestSnapshot()).shards.isEmpty)
    }

    @Test func newerInstanceClearInvalidatesOlderInFlightWrite() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let block = try cacheBlock(
            shard: 0,
            generationID: 7,
            frameCount: 48_000 * 20
        )
        let write = Task {
            try await fixture.cache.write(shard: 0, block: block)
        }
        for _ in 0..<10_000 {
            if await fixture.cache.hasInFlightEncoding() { break }
            await Task.yield()
        }
        #expect(await fixture.cache.hasInFlightEncoding())
        let newer = try AudioCache(
            rootURL: fixture.root,
            key: audioCacheKeyFixture(),
            activeGenerationID: 8
        )

        try await newer.clearCurrentNamespace()
        await #expect(throws: AudioCacheError.operationInvalidated) {
            try await write.value
        }
        #expect((await newer.manifestSnapshot()).shards.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(
            at: newer.namespaceURL,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "caf" }.isEmpty)
    }

    @Test func clearingAllInvalidatesInflightWritesInOtherNamespaces() async throws {
        let root = temporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try AudioCache(
            rootURL: root,
            key: audioCacheKeyFixture(routerRuleVersion: "first"),
            activeGenerationID: 1
        )
        let block = try cacheBlock(
            shard: 0,
            generationID: 1,
            frameCount: 48_000 * 20
        )
        let write = Task {
            try await first.write(shard: 0, block: block)
        }
        for _ in 0..<10_000 {
            if await first.hasInFlightEncoding() { break }
            await Task.yield()
        }
        #expect(await first.hasInFlightEncoding())
        let second = try AudioCache(
            rootURL: root,
            key: audioCacheKeyFixture(routerRuleVersion: "second"),
            activeGenerationID: 2
        )

        try await second.clearAll()
        await #expect(throws: AudioCacheError.operationInvalidated) {
            try await write.value
        }
        #expect((await second.manifestSnapshot()).shards.isEmpty)
    }

    @Test func fullShardsRequireTwentySecondsButTerminalShardMayBeShorter() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let short = try cacheBlock(shard: 0, generationID: 7)

        await #expect(throws: AudioCacheError.shardTooShort) {
            try await fixture.cache.write(shard: 0, block: short)
        }
        try await fixture.cache.write(
            shard: 0,
            block: short,
            extent: .terminal
        )

        #expect(try await fixture.cache.read(shard: 0) != nil)
    }

    @Test func clearingDuringEncodingPreventsTheShardFromReappearing() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let block = try cacheBlock(
            shard: 0,
            generationID: 7,
            frameCount: 48_000 * 20
        )
        let write = Task {
            try await fixture.cache.write(shard: 0, block: block)
        }
        for _ in 0..<10_000 {
            if await fixture.cache.hasInFlightEncoding() { break }
            await Task.yield()
        }
        #expect(await fixture.cache.hasInFlightEncoding())

        try await fixture.cache.clearCurrentNamespace()
        await #expect(throws: AudioCacheError.operationInvalidated) {
            try await write.value
        }
        #expect((await fixture.cache.manifestSnapshot()).shards.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(
            at: fixture.cache.namespaceURL,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "caf" }.isEmpty)
    }

    @Test func clearingAllDuringEncodingPreventsTheShardFromReappearing() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let block = try cacheBlock(
            shard: 0,
            generationID: 7,
            frameCount: 48_000 * 20
        )
        let write = Task {
            try await fixture.cache.write(shard: 0, block: block)
        }
        for _ in 0..<10_000 {
            if await fixture.cache.hasInFlightEncoding() { break }
            await Task.yield()
        }
        #expect(await fixture.cache.hasInFlightEncoding())

        try await fixture.cache.clearAll()
        await #expect(throws: AudioCacheError.operationInvalidated) {
            try await write.value
        }
        #expect((await fixture.cache.manifestSnapshot()).shards.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(
            at: fixture.cache.namespaceURL,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "caf" }.isEmpty)
    }

    @Test func writesALACCAFAndRoundTripsFinalStereoAudio() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = try cacheBlock(shard: 0, generationID: 7)

        try await fixture.cache.write(shard: 0, block: original, extent: .terminal)
        let restored = try #require(try await fixture.cache.read(shard: 0))
        let file = try AVAudioFile(forReading: await fixture.cache.urlForShard(0))
        let formatID = try #require(file.fileFormat.settings[AVFormatIDKey] as? NSNumber)

        #expect(formatID.uint32Value == kAudioFormatAppleLossless)
        #expect(restored.format == .float32Stereo48k)
        #expect(restored.range == original.range)
        #expect(restored.generationID == 7)
        #expect(restored.samples.count == original.samples.count)
        #expect(zip(restored.samples, original.samples).allSatisfy { abs($0 - $1) < 0.000_01 })
        #expect(FileManager.default.fileExists(atPath: fixture.cache.manifestURL.path))
    }

    @Test func corruptShardDoesNotInvalidateNeighbors() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for shard in 0..<3 {
            try await fixture.cache.write(
                shard: shard,
                block: cacheBlock(shard: shard, generationID: 7),
                extent: .terminal
            )
        }
        try Data("bad".utf8).write(to: await fixture.cache.urlForShard(1))

        #expect(try await fixture.cache.read(shard: 0) != nil)
        #expect(try await fixture.cache.read(shard: 1) == nil)
        #expect(try await fixture.cache.read(shard: 2) != nil)
        let manifest = await fixture.cache.manifestSnapshot()
        #expect(manifest.shards.map(\.index) == [0, 2])
    }

    @Test func staleGenerationCannotCommitButHitsUseTheCurrentGeneration() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await fixture.cache.write(
            shard: 0,
            block: cacheBlock(shard: 0, generationID: 7),
            extent: .terminal
        )

        try await fixture.cache.activate(generationID: UInt64.max)
        await #expect(throws: AudioCacheError.staleGeneration) {
            try await fixture.cache.write(
                shard: 1,
                block: cacheBlock(shard: 1, generationID: 7),
                extent: .terminal
            )
        }
        let restored = try #require(try await fixture.cache.read(shard: 0))

        #expect(restored.generationID == UInt64.max)
    }

    @Test func generationChangeDuringEncodingPreventsCommit() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let block = try cacheBlock(
            shard: 0,
            generationID: 7,
            frameCount: 48_000 * 20
        )
        let write = Task {
            try await fixture.cache.write(shard: 0, block: block)
        }
        for _ in 0..<10_000 {
            if await fixture.cache.hasInFlightEncoding() { break }
            await Task.yield()
        }
        #expect(await fixture.cache.hasInFlightEncoding())

        try await fixture.cache.activate(generationID: 8)
        await #expect(throws: AudioCacheError.staleGeneration) {
            try await write.value
        }
        #expect((await fixture.cache.manifestSnapshot()).shards.isEmpty)
    }

    @Test func generationChangeDuringCacheHitPreventsOldReadFromReturning() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let block = try cacheBlock(
            shard: 0,
            generationID: 7,
            frameCount: 48_000 * 20
        )
        try await fixture.cache.write(shard: 0, block: block)
        let read = Task {
            try await fixture.cache.read(shard: 0)
        }
        for _ in 0..<10_000 {
            if await fixture.cache.hasInFlightDecoding() { break }
            await Task.yield()
        }
        #expect(await fixture.cache.hasInFlightDecoding())

        try await fixture.cache.activate(generationID: 8)
        await #expect(throws: AudioCacheError.staleGeneration) {
            _ = try await read.value
        }
    }

    @Test func rejectsSamplesAboveZeroDBFS() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let valid = try cacheBlock(shard: 0, generationID: 7)
        var samples = valid.samples
        samples[0] = 1.01
        let invalid = PCMBlock(
            samples: samples,
            range: valid.range,
            generationID: valid.generationID
        )

        await #expect(throws: AudioCacheError.invalidBlock) {
            try await fixture.cache.write(shard: 0, block: invalid)
        }
    }

    @Test func startupRemovesOnlyTemporaryAndOrphanedShardFiles() async throws {
        let root = temporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = audioCacheKeyFixture(routerRuleVersion: "recovery")
        let namespace = root.appendingPathComponent(try key.digest(), isDirectory: true)
        let temporary = namespace.appendingPathComponent(".tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: temporary.appendingPathComponent("partial.caf"))
        try Data("orphan".utf8).write(to: namespace.appendingPathComponent("00000009.caf"))

        let cache = try AudioCache(rootURL: root, key: key, activeGenerationID: 4)
        let temporaryContents = try FileManager.default.contentsOfDirectory(
            at: cache.temporaryURL,
            includingPropertiesForKeys: nil
        )

        #expect(temporaryContents.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: await cache.urlForShard(9).path))
        #expect((await cache.manifestSnapshot()).shards.isEmpty)
    }

    @Test func startupPreservesCommittedShardWhileRemovingAnInterruptedReplacement() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await fixture.cache.write(
            shard: 0,
            block: cacheBlock(shard: 0, generationID: 7),
            extent: .terminal
        )
        let committedURL = await fixture.cache.urlForShard(0)
        let orphanURL = fixture.cache.namespaceURL.appendingPathComponent(
            "00000000-\(String(repeating: "f", count: 64)).caf"
        )
        try Data("interrupted replacement".utf8).write(to: orphanURL)

        let reopened = try AudioCache(
            rootURL: fixture.root,
            key: audioCacheKeyFixture(),
            activeGenerationID: 8,
            maximumBytes: 16 * 1_024 * 1_024
        )

        #expect(FileManager.default.fileExists(atPath: committedURL.path))
        #expect(!FileManager.default.fileExists(atPath: orphanURL.path))
        #expect(try await reopened.read(shard: 0)?.generationID == 8)
    }

    @Test func manifestStoresChecksumRangeSizeAndCompleteStatus() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let block = try cacheBlock(shard: 2, generationID: 7)

        try await fixture.cache.write(shard: 2, block: block, extent: .terminal)
        let manifest = await fixture.cache.manifestSnapshot()
        let record = try #require(manifest.shards.first)
        let bytes = try Data(contentsOf: await fixture.cache.urlForShard(2))
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        #expect(record.index == 2)
        #expect(record.startTime == block.range.lowerBound)
        #expect(record.endTime == block.range.upperBound)
        #expect(record.frameCount == block.frameCount)
        #expect(record.byteCount == UInt64(bytes.count))
        #expect(record.sha256 == digest)
        #expect(record.fileName.contains(record.sha256))
        #expect(record.status == .complete)
    }

    @Test func rejectsManifestShardPathsOutsideTheNamespace() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await fixture.cache.write(
            shard: 0,
            block: cacheBlock(shard: 0, generationID: 7),
            extent: .terminal
        )
        var tampered = await fixture.cache.manifestSnapshot()
        let original = try #require(tampered.shards.first)
        tampered.shards = [
            CacheShardRecord(
                index: original.index,
                fileName: "../outside.caf",
                startTime: original.startTime,
                endTime: original.endTime,
                frameCount: original.frameCount,
                byteCount: original.byteCount,
                sha256: original.sha256,
                generatedAt: original.generatedAt,
                lastAccessedAt: original.lastAccessedAt
            ),
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(tampered).write(to: fixture.cache.manifestURL, options: .atomic)

        #expect(throws: AudioCacheError.manifestInvalid) {
            _ = try AudioCache(
                rootURL: fixture.root,
                key: audioCacheKeyFixture(),
                activeGenerationID: 8
            )
        }
    }

    @Test func leastRecentlyUsedNamespaceIsEvictedAtTheLimit() async throws {
        let root = temporaryCacheRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try AudioCache(
            rootURL: root,
            key: audioCacheKeyFixture(routerRuleVersion: "first"),
            activeGenerationID: 1,
            maximumBytes: .max
        )
        try await first.write(
            shard: 0,
            block: cacheBlock(shard: 0, generationID: 1),
            extent: .terminal
        )
        let oneNamespaceBytes = try await first.totalUsageBytes()
        let second = try AudioCache(
            rootURL: root,
            key: audioCacheKeyFixture(routerRuleVersion: "second"),
            activeGenerationID: 2,
            maximumBytes: oneNamespaceBytes + oneNamespaceBytes / 2
        )

        try await second.write(
            shard: 0,
            block: cacheBlock(shard: 0, generationID: 2),
            extent: .terminal
        )

        #expect(!FileManager.default.fileExists(atPath: first.namespaceURL.path))
        #expect(FileManager.default.fileExists(atPath: second.namespaceURL.path))
        #expect(try await second.totalUsageBytes() <= oneNamespaceBytes + oneNamespaceBytes / 2)
        await #expect(throws: AudioCacheError.operationInvalidated) {
            try await first.write(
                shard: 1,
                block: cacheBlock(shard: 1, generationID: 1),
                extent: .terminal
            )
        }
    }

    @Test func leastRecentlyUsedShardIsEvictedWithinTheCurrentNamespace() async throws {
        let fixture = try makeAudioCacheFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await fixture.cache.write(
            shard: 0,
            block: cacheBlock(shard: 0, generationID: 7),
            extent: .terminal
        )
        try await fixture.cache.write(
            shard: 1,
            block: cacheBlock(shard: 1, generationID: 7),
            extent: .terminal
        )
        var manifest = await fixture.cache.manifestSnapshot()
        manifest.shards[0].lastAccessedAt = Date(timeIntervalSince1970: 20)
        manifest.shards[1].lastAccessedAt = Date(timeIntervalSince1970: 10)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(manifest).write(to: fixture.cache.manifestURL, options: .atomic)
        let twoShardBytes = try await fixture.cache.totalUsageBytes()
        let limit = twoShardBytes + manifest.shards[0].byteCount / 2
        let reopened = try AudioCache(
            rootURL: fixture.root,
            key: audioCacheKeyFixture(),
            activeGenerationID: 7,
            maximumBytes: limit
        )

        try await reopened.write(
            shard: 2,
            block: cacheBlock(shard: 2, generationID: 7),
            extent: .terminal
        )

        let remaining = (await reopened.manifestSnapshot()).shards.map(\.index)
        let after = try await reopened.totalUsageBytes()
        #expect(
            remaining == [0, 2],
            Comment(
                rawValue: "remaining=\(remaining), limit=\(limit), before=\(twoShardBytes), after=\(after)"
            )
        )
        #expect(after <= limit)
    }
}

private struct AudioCacheFixture {
    let root: URL
    let cache: AudioCache
}

private func makeAudioCacheFixture() throws -> AudioCacheFixture {
    let root = temporaryCacheRoot()
    return AudioCacheFixture(
        root: root,
        cache: try AudioCache(
            rootURL: root,
            key: audioCacheKeyFixture(),
            activeGenerationID: 7,
            maximumBytes: 16 * 1_024 * 1_024
        )
    )
}

private func temporaryCacheRoot() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("sts-audio-cache-\(UUID().uuidString)", isDirectory: true)
}

private func cacheBlock(
    shard: Int,
    generationID: UInt64,
    frameCount: Int = 4_800
) throws -> PCMBlock {
    let start = Double(shard) * 0.1
    let samples = (0..<frameCount).flatMap { frame -> [Float] in
        let value = Float(sin(2 * .pi * 440 * Double(frame) / 48_000)) * 0.25
        return [value, value]
    }
    return PCMBlock(
        samples: samples,
        range: start..<(start + Double(frameCount) / 48_000),
        generationID: generationID
    )
}

private func audioCacheKeyFixture(routerRuleVersion: String = "router-v1") -> CacheKey {
    CacheKey(
        file: FileQuickFingerprint(
            fileSize: 9_000,
            modificationTimeNanoseconds: 1_700_000_000_000_000_000,
            headSHA256: String(repeating: "a", count: 64),
            tailSHA256: String(repeating: "d", count: 64)
        ),
        track: AudioTrackCacheIdentity(
            trackID: 3,
            streamIndex: 1,
            codecName: "flac",
            sampleRate: 48_000,
            channelCount: 2,
            channelLayout: "stereo",
            language: "jpn"
        ),
        targetLanguage: "zh-Hans",
        separatorBackend: "demucs-mlx-swift",
        separatorModelVersion: "htdemucs-v1",
        vad: VADCacheSettings(
            modelVersion: "silero-v6",
            ruleVersion: "silero-rules-v1",
            sampleRate: 16_000,
            frameSampleCount: 512,
            startThreshold: 0.60,
            endThreshold: 0.35,
            startFrames: 3,
            endFrames: 8,
            paddingSeconds: 0.120,
            mergeGapSeconds: 0.180
        ),
        classifierRouter: ClassifierRouterCacheSettings(
            modelVersion: "yamnet-v1",
            projectionVersion: "route-head-v1",
            windowSampleCount: 15_360,
            hopSampleCount: 7_680,
            calibrationScale: 1.883_649_089_489_800_1,
            singingHangoverWindows: 3,
            singingSingleWindowThreshold: 0.55,
            singingConsecutiveWindowThreshold: 0.45,
            speechThreshold: 0.50,
            maximumDialogueSinging: 0.35,
            maximumDialogueHumming: 0.35,
            routerRuleVersion: routerRuleVersion
        ),
        translationProvider: "google",
        translationModel: "gemini-3.5-live-translate-preview",
        voice: .geminiNative,
        mix: MixCacheSettings(
            outputSampleRate: 48_000,
            outputChannelCount: 2,
            residualDB: -24,
            routeCrossfadeMilliseconds: 100,
            modeCrossfadeMilliseconds: 250
        ),
        cacheModeVersion: "cache-v1"
    )
}
