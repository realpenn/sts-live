import Foundation
@testable import STSAudio
import Testing

@Suite struct CacheKeyTests {
    @Test func everySemanticSettingChangesTheNamespace() throws {
        let base = cacheKeyFixture()
        let variants: [CacheKey] = [
            cacheKeyFixture(fileSize: 9_001),
            cacheKeyFixture(modificationTimeNanoseconds: 1_700_000_000_000_000_001),
            cacheKeyFixture(headSHA256: String(repeating: "b", count: 64)),
            cacheKeyFixture(tailSHA256: String(repeating: "c", count: 64)),
            cacheKeyFixture(trackID: 4),
            cacheKeyFixture(streamIndex: 2),
            cacheKeyFixture(trackCodec: "aac"),
            cacheKeyFixture(trackSampleRate: 44_100),
            cacheKeyFixture(trackChannelCount: 6),
            cacheKeyFixture(trackChannelLayout: "5.1"),
            cacheKeyFixture(trackLanguage: "eng"),
            cacheKeyFixture(targetLanguage: "zh-Hant"),
            cacheKeyFixture(separatorBackend: "coreml"),
            cacheKeyFixture(separatorModelVersion: "htdemucs-v2"),
            cacheKeyFixture(vadModelVersion: "silero-v7"),
            cacheKeyFixture(vadRuleVersion: "silero-rules-v2"),
            cacheKeyFixture(vadSampleRate: 8_000),
            cacheKeyFixture(vadFrameSampleCount: 256),
            cacheKeyFixture(vadStartThreshold: 0.61),
            cacheKeyFixture(vadEndThreshold: 0.34),
            cacheKeyFixture(vadStartFrames: 4),
            cacheKeyFixture(vadEndFrames: 9),
            cacheKeyFixture(vadPaddingSeconds: 0.130),
            cacheKeyFixture(vadMergeGapSeconds: 0.190),
            cacheKeyFixture(classifierModelVersion: "yamnet-v2"),
            cacheKeyFixture(projectionVersion: "route-head-v2"),
            cacheKeyFixture(classifierWindowSampleCount: 16_000),
            cacheKeyFixture(classifierHopSampleCount: 8_000),
            cacheKeyFixture(calibrationScale: 1.9),
            cacheKeyFixture(singingHangoverWindows: 4),
            cacheKeyFixture(singingSingleWindowThreshold: 0.56),
            cacheKeyFixture(singingConsecutiveWindowThreshold: 0.46),
            cacheKeyFixture(speechThreshold: 0.51),
            cacheKeyFixture(maximumDialogueSinging: 0.34),
            cacheKeyFixture(maximumDialogueHumming: 0.34),
            cacheKeyFixture(routerRuleVersion: "router-v2"),
            cacheKeyFixture(translationProvider: "local"),
            cacheKeyFixture(translationModel: "translation-v2"),
            cacheKeyFixture(voice: .stableSystem(identifier: "com.apple.voice.zh-CN.Tingting")),
            cacheKeyFixture(voice: .stableSystem(identifier: "com.apple.voice.zh-CN.Meijia")),
            cacheKeyFixture(residualDB: -30),
            cacheKeyFixture(routeCrossfadeMilliseconds: 120),
            cacheKeyFixture(modeCrossfadeMilliseconds: 300),
            cacheKeyFixture(cacheModeVersion: "cache-v2"),
        ]

        let baseDigest = try base.digest()
        #expect(Set(try variants.map { try $0.digest() }).count == variants.count)
        #expect(try variants.allSatisfy { try $0.digest() != baseDigest })
        #expect(try base.digest() == base.digest())
    }

    @Test func stableSystemVoiceRequiresANonemptyIdentifier() {
        let empty = cacheKeyFixture(voice: .stableSystem(identifier: ""))
        let whitespace = cacheKeyFixture(voice: .stableSystem(identifier: "  \n"))

        #expect(throws: CacheKeyError.invalidSetting("voice.identifier")) {
            _ = try empty.digest()
        }
        #expect(throws: CacheKeyError.invalidSetting("voice.identifier")) {
            _ = try whitespace.digest()
        }
    }

    @Test func fileFingerprintHashesOnlyTheWrittenHeadAndTailWindows() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("video.mkv")
        let window = FileQuickFingerprint.windowBytes
        var bytes = Data(repeating: 0x11, count: window * 2 + 17)
        bytes.replaceSubrange((window + 1)..<(window + 16), with: Data(repeating: 0x77, count: 15))
        try bytes.write(to: file)

        let first = try FileQuickFingerprint(fileURL: file)
        bytes[0] = 0x22
        try bytes.write(to: file)
        let changedHead = try FileQuickFingerprint(fileURL: file)
        bytes[0] = 0x11
        bytes[bytes.count - 1] = 0x33
        try bytes.write(to: file)
        let changedTail = try FileQuickFingerprint(fileURL: file)

        #expect(first.fileSize == UInt64(window * 2 + 17))
        #expect(first.headSHA256 != changedHead.headSHA256)
        #expect(first.tailSHA256 == changedHead.tailSHA256)
        #expect(first.headSHA256 == changedTail.headSHA256)
        #expect(first.tailSHA256 != changedTail.tailSHA256)
    }
}

private func cacheKeyFixture(
    fileSize: UInt64 = 9_000,
    modificationTimeNanoseconds: Int64 = 1_700_000_000_000_000_000,
    headSHA256: String = String(repeating: "a", count: 64),
    tailSHA256: String = String(repeating: "d", count: 64),
    trackID: Int = 3,
    streamIndex: Int = 1,
    trackCodec: String = "flac",
    trackSampleRate: Int = 48_000,
    trackChannelCount: Int = 2,
    trackChannelLayout: String = "stereo",
    trackLanguage: String? = "jpn",
    targetLanguage: String = "zh-Hans",
    separatorBackend: String = "demucs-mlx-swift",
    separatorModelVersion: String = "htdemucs-v1",
    vadModelVersion: String = "silero-v6",
    vadRuleVersion: String = "silero-rules-v1",
    vadSampleRate: Int = 16_000,
    vadFrameSampleCount: Int = 512,
    vadStartThreshold: Double = 0.60,
    vadEndThreshold: Double = 0.35,
    vadStartFrames: Int = 3,
    vadEndFrames: Int = 8,
    vadPaddingSeconds: Double = 0.120,
    vadMergeGapSeconds: Double = 0.180,
    classifierModelVersion: String = "yamnet-v1",
    projectionVersion: String = "route-head-v1",
    classifierWindowSampleCount: Int = 15_360,
    classifierHopSampleCount: Int = 7_680,
    calibrationScale: Double = 1.883_649_089_489_800_1,
    singingHangoverWindows: Int = 3,
    singingSingleWindowThreshold: Double = 0.55,
    singingConsecutiveWindowThreshold: Double = 0.45,
    speechThreshold: Double = 0.50,
    maximumDialogueSinging: Double = 0.35,
    maximumDialogueHumming: Double = 0.35,
    routerRuleVersion: String = "router-v1",
    translationProvider: String = "google",
    translationModel: String = "gemini-3.5-live-translate-preview",
    voice: VoiceCacheMode = .geminiNative,
    residualDB: Double = -24,
    routeCrossfadeMilliseconds: Int = 100,
    modeCrossfadeMilliseconds: Int = 250,
    cacheModeVersion: String = "cache-v1"
) -> CacheKey {
    CacheKey(
        file: FileQuickFingerprint(
            fileSize: fileSize,
            modificationTimeNanoseconds: modificationTimeNanoseconds,
            headSHA256: headSHA256,
            tailSHA256: tailSHA256
        ),
        track: AudioTrackCacheIdentity(
            trackID: trackID,
            streamIndex: streamIndex,
            codecName: trackCodec,
            sampleRate: trackSampleRate,
            channelCount: trackChannelCount,
            channelLayout: trackChannelLayout,
            language: trackLanguage
        ),
        targetLanguage: targetLanguage,
        separatorBackend: separatorBackend,
        separatorModelVersion: separatorModelVersion,
        vad: VADCacheSettings(
            modelVersion: vadModelVersion,
            ruleVersion: vadRuleVersion,
            sampleRate: vadSampleRate,
            frameSampleCount: vadFrameSampleCount,
            startThreshold: vadStartThreshold,
            endThreshold: vadEndThreshold,
            startFrames: vadStartFrames,
            endFrames: vadEndFrames,
            paddingSeconds: vadPaddingSeconds,
            mergeGapSeconds: vadMergeGapSeconds
        ),
        classifierRouter: ClassifierRouterCacheSettings(
            modelVersion: classifierModelVersion,
            projectionVersion: projectionVersion,
            windowSampleCount: classifierWindowSampleCount,
            hopSampleCount: classifierHopSampleCount,
            calibrationScale: calibrationScale,
            singingHangoverWindows: singingHangoverWindows,
            singingSingleWindowThreshold: singingSingleWindowThreshold,
            singingConsecutiveWindowThreshold: singingConsecutiveWindowThreshold,
            speechThreshold: speechThreshold,
            maximumDialogueSinging: maximumDialogueSinging,
            maximumDialogueHumming: maximumDialogueHumming,
            routerRuleVersion: routerRuleVersion
        ),
        translationProvider: translationProvider,
        translationModel: translationModel,
        voice: voice,
        mix: MixCacheSettings(
            outputSampleRate: 48_000,
            outputChannelCount: 2,
            residualDB: residualDB,
            routeCrossfadeMilliseconds: routeCrossfadeMilliseconds,
            modeCrossfadeMilliseconds: modeCrossfadeMilliseconds
        ),
        cacheModeVersion: cacheModeVersion
    )
}
