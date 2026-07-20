import Foundation
import STSAudio
import STSCore
import STSMedia
import STSProtocol
import STSService
import Testing

@Suite("ReleaseAcceptanceTests")
struct AcceptanceTests {
    @Test
    func frozenOfflineEvidenceMeetsEveryWrittenThreshold() throws {
        let manifest = try fixtureManifest()

        #expect(manifest.offlineAcceptance.separator.realtimeFactor <= 0.5)
        #expect(manifest.offlineAcceptance.router.realtimeFactor <= 0.10)
        #expect(
            manifest.offlineAcceptance.timeline
                .ordinaryDialogueStartErrorMilliseconds <= 500
        )
        #expect(manifest.offlineAcceptance.longSession.virtualMinutes >= 90)
        #expect(manifest.offlineAcceptance.longSession.minimumRotations >= 9)
        #expect(manifest.offlineAcceptance.cache.geminiRequestsOnRevisit == 0)
        #expect(manifest.subjectiveReviewStatus == "passed")
        #expect(manifest.cases.count == 6)
        let allSubjectiveCasesPassed = manifest.cases.allSatisfy {
            $0.subjectivePassed
        }
        #expect(allSubjectiveCasesPassed)
    }

    @Test
    func ordinaryDialogueSchedulingStartsWithinFiveHundredMilliseconds() throws {
        var scheduler = TimelineScheduler(initialGenerationID: 1)
        let accepted = scheduler.enqueue(.init(
            start: 10,
            end: 12,
            generationID: 1
        ))
        #expect(accepted)
        let scheduled = scheduler.schedule(.init(
            duration: 2.2,
            generationID: 1
        ))
        let decision = try #require(scheduled)
        guard case let .scheduled(audio) = decision else {
            Issue.record("ordinary dialogue unexpectedly requested resynchronization")
            return
        }

        #expect(abs(audio.start - 10) * 1_000 <= 500)
    }

    @Test
    func cacheRevisitMakesZeroTranslationRequests() async throws {
        let recorder = AcceptancePipelineRecorder()
        let pipeline = AudioPipeline(dependencies: .init(
            decode: { request in
                AsyncThrowingStream { continuation in
                    continuation.yield(PCMBlock(
                        samples: [0, 0],
                        range: request.mediaTime..<(request.mediaTime + 20),
                        generationID: request.generationID
                    ))
                    continuation.finish()
                }
            },
            readCached: { _, generationID in
                PCMBlock(
                    samples: [0, 0],
                    range: 0..<20,
                    generationID: generationID
                )
            },
            render: { decoded, _ in
                await recorder.recordTranslationRequest()
                return AudioPipelineRenderResult(
                    block: decoded,
                    chineseCoverageEnd: decoded.range.upperBound,
                    bedCoverageEnd: decoded.range.upperBound,
                    isDialogueGap: false
                )
            },
            writeCached: { _, _ in },
            play: { _ in await recorder.recordPlayback() },
            cancelGeneration: { _ in },
            setDubbingMode: { _ in }
        ))

        var events = pipeline.events.makeAsyncIterator()
        try await pipeline.start(.init(
            filePath: "/fixture/movie.mkv",
            trackID: 0,
            mediaTime: 0,
            targetLanguage: .simplifiedChinese,
            generationID: 1
        ))
        while let event = await events.next() {
            if event == .finished(generationID: 1) { break }
        }

        #expect(await recorder.translationRequests == 0)
        #expect(await recorder.playbacks == 1)
        await pipeline.stop()
    }

    @Test
    func releaseMetadataKeepsNetworkPermissionAndSafeDiagnosticsDefault() throws {
        let data = try Data(contentsOf: repositoryRoot()
            .appending(path: "plugin/Info.json"))
        let object = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let permissions = try #require(object["permissions"] as? [String])
        let defaults = try #require(
            object["preferenceDefaults"] as? [String: Any]
        )

        #expect(permissions.contains("file-system"))
        #expect(permissions.contains("network-request"))
        #expect(defaults["diagnosticsEnabled"] as? Bool == false)
    }

    private func fixtureManifest() throws -> AcceptanceFixtureManifest {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(
            AcceptanceFixtureManifest.self,
            from: Data(contentsOf: repositoryRoot()
                .appending(path: "Fixtures/audio/manifest.json"))
        )
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}

private actor AcceptancePipelineRecorder {
    private(set) var translationRequests = 0
    private(set) var playbacks = 0

    func recordTranslationRequest() {
        translationRequests += 1
    }

    func recordPlayback() {
        playbacks += 1
    }
}

private struct AcceptanceFixtureManifest: Decodable {
    let subjectiveReviewStatus: String
    let offlineAcceptance: OfflineAcceptance
    let cases: [FixtureCase]

    struct OfflineAcceptance: Decodable {
        let separator: Performance
        let router: Performance
        let timeline: Timeline
        let longSession: LongSession
        let cache: Cache
    }

    struct Performance: Decodable {
        let realtimeFactor: Double
    }

    struct Timeline: Decodable {
        let ordinaryDialogueStartErrorMilliseconds: Double
    }

    struct LongSession: Decodable {
        let virtualMinutes: Int
        let minimumRotations: Int
    }

    struct Cache: Decodable {
        let geminiRequestsOnRevisit: Int
    }

    struct FixtureCase: Decodable {
        let subjectivePassed: Bool
    }
}
