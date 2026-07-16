import CryptoKit
import Foundation
@testable import STSModels
import Testing

@Suite struct YAMNetParityTests {
    @Test func qualificationArtifactsRequireExactSHA256() {
        let payload = Data("router".utf8)

        #expect(RouterArtifactIntegrity.matchesSHA256(
            payload,
            expected: "74c95604043427f0bee1d0e16bfa53afd537f736ad0073c4cc4e1ccb3a82b5dc"
        ))
        #expect(!RouterArtifactIntegrity.matchesSHA256(
            payload,
            expected: String(repeating: "0", count: 64)
        ))
    }

    @Test func matchesTensorFlowReferenceOnWrittenFixtures() async throws {
        let repository = yamnetRepositoryRoot()
        let referenceURL = repository.appending(path: ".artifacts/yamnet-reference.json")
        guard FileManager.default.fileExists(atPath: referenceURL.path) else { return }
        let reference = try JSONDecoder().decode(
            YAMNetReference.self,
            from: Data(contentsOf: referenceURL)
        )
        let modelURL = repository.appending(path: reference.model.path)
        guard FileManager.default.fileExists(atPath: modelURL.path) else { return }

        let classifier = try YAMNetClassifier(modelURL: modelURL, computeUnits: .cpuOnly)
        var comparedWindows = 0
        var matchingTopClasses = 0
        var maximumRouteScoreError = 0.0
        var totalInferenceSeconds = 0.0

        for fixture in reference.cases {
            let samples = try decodeYAMNetMono16k(repository.appending(path: fixture.source))
            for window in fixture.windows {
                #expect(window.sampleOffset < samples.count)
                guard window.sampleOffset < samples.count else { continue }
                var input = [Float](repeating: 0, count: reference.windowSamples)
                let available = min(
                    reference.windowSamples,
                    samples.count - window.sampleOffset
                )
                input.replaceSubrange(
                    0..<available,
                    with: samples[window.sampleOffset..<(window.sampleOffset + available)]
                )
                let started = ContinuousClock.now
                let prediction = try await classifier.predict(samples: input)
                totalInferenceSeconds += yamnetSeconds(started.duration(to: .now))
                comparedWindows += 1
                if prediction.topClassIndex == window.topClassIndex {
                    matchingTopClasses += 1
                }
                let routeScoreError = [
                    abs(prediction.score.speech - window.speech),
                    abs(prediction.score.singing - window.singing),
                    abs(prediction.score.humming - window.humming),
                    abs(prediction.score.music - window.music),
                ].max() ?? 0
                maximumRouteScoreError = max(maximumRouteScoreError, routeScoreError)
            }
        }

        #expect(comparedWindows > 0)
        let audioSeconds = reference.cases.reduce(0) { $0 + $1.durationSeconds }
        let top1Agreement = Double(matchingTopClasses) / Double(comparedWindows)
        let realtimeFactor = totalInferenceSeconds / audioSeconds
        #expect(top1Agreement >= 0.98, "YAMNet Top-1 agreement: \(top1Agreement)")
        #expect(maximumRouteScoreError <= 0.01, "YAMNet maximum route score error: \(maximumRouteScoreError)")
        #expect(realtimeFactor <= 0.10, "YAMNet realtime factor: \(realtimeFactor)")
    }

    @Test func classifierUsesWrittenWindowAndHopSizes() {
        #expect(YAMNetClassifier.sampleRate == 16_000)
        #expect(YAMNetClassifier.windowSampleCount == 15_360)
        #expect(YAMNetClassifier.hopSampleCount == 7_680)
    }

    @Test func modelManifestFreezesTheProductionProjectionAndCalibration() throws {
        let manifestURL = yamnetRepositoryRoot().appending(path: "Models/manifest.json")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(
            YAMNetRouterManifest.self,
            from: Data(contentsOf: manifestURL)
        )

        #expect(manifest.router.routeProjection.kind == "yamnet_embedding_mlp_head")
        #expect(manifest.router.routeProjection.featureTransform == "identity")
        #expect(manifest.router.routeProjection.featureCount == 1_024)
        #expect(manifest.router.routeProjection.hiddenUnits == 32)
        for resource in [
            manifest.router.routeProjection.metadata,
            manifest.router.routeProjection.weights,
        ] {
            let data = try Data(contentsOf: yamnetRepositoryRoot().appending(path: resource.path))
            let digest = SHA256.hash(data: data)
                .map { String(format: "%02x", $0) }
                .joined()
            #expect(digest == resource.sha256)
        }
        #expect(manifest.router.calibration.kind == YAMNetVocalCalibration.production.kind.rawValue)
        #expect(manifest.router.calibration.scale == YAMNetVocalCalibration.production.scale)
        #expect(
            manifest.router.calibration.singingHangoverWindows
                == YAMNetVocalCalibration.production.singingHangoverWindows
        )
    }

    @Test func acceptsMetricsAtTheWrittenQualificationBoundary() {
        let qualification = YAMNetQualification(
            top1Agreement: 0.98,
            singingRecall: 0.95,
            singingSentAsDialogueRatio: 0.02,
            dialogueRecall: 0.95,
            realtimeFactor: 0.10
        )

        #expect(qualification.accepted)
    }

    @Test func requiresTheWrittenAnnotatedDatasetDurations() {
        #expect(RouterDatasetSummary(
            totalSeconds: 3_600,
            dialogueSeconds: 1_200,
            singingSeconds: 600
        ).accepted)
        #expect(!RouterDatasetSummary(
            totalSeconds: 3_599.99,
            dialogueSeconds: 1_200,
            singingSeconds: 600
        ).accepted)
        #expect(!RouterDatasetSummary(
            totalSeconds: 3_600,
            dialogueSeconds: 1_199.99,
            singingSeconds: 600
        ).accepted)
        #expect(!RouterDatasetSummary(
            totalSeconds: 3_600,
            dialogueSeconds: 1_200,
            singingSeconds: 599.99
        ).accepted)
    }

    @Test func computesRecallAndMisdirectedDurationFromWeightedWindows() {
        var metrics = RouterMetricsAccumulator()
        metrics.record(expected: .singing, actual: .singing, durationSeconds: 4)
        metrics.record(expected: .singing, actual: .dialogue, durationSeconds: 1)
        metrics.record(expected: .dialogue, actual: .dialogue, durationSeconds: 9)
        metrics.record(expected: .dialogue, actual: .uncertain, durationSeconds: 1)

        #expect(metrics.singingRecall == 0.8)
        #expect(metrics.singingSentAsDialogueRatio == 0.2)
        #expect(metrics.dialogueRecall == 0.9)
    }

    @Test(arguments: [
        YAMNetQualification(
            top1Agreement: 0.979,
            singingRecall: 0.95,
            singingSentAsDialogueRatio: 0.02,
            dialogueRecall: 0.95,
            realtimeFactor: 0.10
        ),
        YAMNetQualification(
            top1Agreement: 0.98,
            singingRecall: 0.949,
            singingSentAsDialogueRatio: 0.02,
            dialogueRecall: 0.95,
            realtimeFactor: 0.10
        ),
        YAMNetQualification(
            top1Agreement: 0.98,
            singingRecall: 0.95,
            singingSentAsDialogueRatio: 0.021,
            dialogueRecall: 0.95,
            realtimeFactor: 0.10
        ),
        YAMNetQualification(
            top1Agreement: 0.98,
            singingRecall: 0.95,
            singingSentAsDialogueRatio: 0.02,
            dialogueRecall: 0.949,
            realtimeFactor: 0.10
        ),
        YAMNetQualification(
            top1Agreement: 0.98,
            singingRecall: 0.95,
            singingSentAsDialogueRatio: 0.02,
            dialogueRecall: 0.95,
            realtimeFactor: 0.101
        ),
    ]) func rejectsAnyMissedQualificationThreshold(qualification: YAMNetQualification) {
        #expect(!qualification.accepted)
    }
}

private struct YAMNetReference: Decodable {
    let model: Model
    let sampleRate: Int
    let windowSamples: Int
    let cases: [Fixture]

    struct Model: Decodable {
        let path: String
    }

    struct Fixture: Decodable {
        let source: String
        let durationSeconds: Double
        let windows: [Window]

        private enum CodingKeys: String, CodingKey {
            case source, windows
            case durationSeconds = "duration_seconds"
        }
    }

    struct Window: Decodable {
        let sampleOffset: Int
        let topClassIndex: Int
        let speech: Double
        let singing: Double
        let humming: Double
        let music: Double
    }

    private enum CodingKeys: String, CodingKey {
        case model, cases
        case sampleRate = "sample_rate"
        case windowSamples = "window_samples"
    }
}

private struct YAMNetRouterManifest: Decodable {
    let router: Router

    struct Router: Decodable {
        let routeProjection: RouteProjection
        let calibration: Calibration
    }

    struct RouteProjection: Decodable {
        struct Resource: Decodable {
            let path: String
            let sha256: String
        }

        let kind: String
        let featureTransform: String
        let featureCount: Int
        let hiddenUnits: Int
        let metadata: Resource
        let weights: Resource
    }

    struct Calibration: Decodable {
        let kind: String
        let scale: Double
        let singingHangoverWindows: Int
    }
}

private extension YAMNetReference.Window {
    enum CodingKeys: String, CodingKey {
        case speech, singing, humming, music
        case sampleOffset = "sample_offset"
        case topClassIndex = "top_class_index"
    }
}

private enum YAMNetParityTestError: Error {
    case ffmpegUnavailable
    case decodeFailed(String)
    case invalidPCM
}

private func yamnetRepositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

private func decodeYAMNetMono16k(_ input: URL) throws -> [Float] {
    let candidates = [
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        "/usr/bin/ffmpeg",
    ]
    guard let executable = candidates.first(where: FileManager.default.isExecutableFile) else {
        throw YAMNetParityTestError.ffmpegUnavailable
    }
    let process = Process()
    let standardOutput = Pipe()
    let standardError = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = [
        "-hide_banner", "-loglevel", "error", "-nostdin",
        "-i", input.path,
        "-vn", "-sn", "-dn",
        "-f", "f32le", "-acodec", "pcm_f32le",
        "-ar", "16000", "-ac", "1", "pipe:1",
    ]
    process.standardOutput = standardOutput
    process.standardError = standardError
    try process.run()
    let data = standardOutput.fileHandleForReading.readDataToEndOfFile()
    let error = standardError.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw YAMNetParityTestError.decodeFailed(
            String(data: error, encoding: .utf8) ?? "unknown FFmpeg error"
        )
    }
    guard data.count.isMultiple(of: MemoryLayout<Float>.size) else {
        throw YAMNetParityTestError.invalidPCM
    }
    return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

private func yamnetSeconds(_ duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds)
        + Double(components.attoseconds) / 1_000_000_000_000_000_000
}
