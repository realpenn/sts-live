import CoreML
import CryptoKit
import Darwin
import Foundation

public struct RouterThresholds: Codable, Equatable, Sendable {
    public let minimumAnnotatedSeconds: Double
    public let minimumDialogueSeconds: Double
    public let minimumSingingSeconds: Double
    public let minimumTop1Agreement: Double
    public let minimumSingingRecall: Double
    public let maximumSingingSentAsDialogueRatio: Double
    public let minimumDialogueRecall: Double
    public let maximumRealtimeFactor: Double

    public static let writtenSpecification = RouterThresholds(
        minimumAnnotatedSeconds: 3_600,
        minimumDialogueSeconds: 1_200,
        minimumSingingSeconds: 600,
        minimumTop1Agreement: 0.98,
        minimumSingingRecall: 0.95,
        maximumSingingSentAsDialogueRatio: 0.02,
        minimumDialogueRecall: 0.95,
        maximumRealtimeFactor: 0.10
    )
}

public struct RouterDatasetSummary: Codable, Equatable, Sendable {
    public let totalSeconds: Double
    public let dialogueSeconds: Double
    public let singingSeconds: Double

    public init(totalSeconds: Double, dialogueSeconds: Double, singingSeconds: Double) {
        self.totalSeconds = totalSeconds
        self.dialogueSeconds = dialogueSeconds
        self.singingSeconds = singingSeconds
    }

    public var accepted: Bool {
        let thresholds = RouterThresholds.writtenSpecification
        return totalSeconds >= thresholds.minimumAnnotatedSeconds
            && dialogueSeconds >= thresholds.minimumDialogueSeconds
            && singingSeconds >= thresholds.minimumSingingSeconds
    }
}

struct RouterMetricsAccumulator: Sendable {
    private(set) var singingSeconds = 0.0
    private(set) var singingCorrectSeconds = 0.0
    private(set) var singingSentAsDialogueSeconds = 0.0
    private(set) var dialogueSeconds = 0.0
    private(set) var dialogueCorrectSeconds = 0.0

    mutating func record(expected: RouteKind, actual: RouteKind, durationSeconds: Double) {
        guard durationSeconds > 0 else { return }
        switch expected {
        case .singing:
            singingSeconds += durationSeconds
            if actual == .singing {
                singingCorrectSeconds += durationSeconds
            } else if actual == .dialogue {
                singingSentAsDialogueSeconds += durationSeconds
            }
        case .dialogue:
            dialogueSeconds += durationSeconds
            if actual == .dialogue {
                dialogueCorrectSeconds += durationSeconds
            }
        case .nonVocal, .uncertain:
            break
        }
    }

    var singingRecall: Double {
        singingSeconds > 0 ? singingCorrectSeconds / singingSeconds : 0
    }

    var singingSentAsDialogueRatio: Double {
        singingSeconds > 0 ? singingSentAsDialogueSeconds / singingSeconds : 0
    }

    var dialogueRecall: Double {
        dialogueSeconds > 0 ? dialogueCorrectSeconds / dialogueSeconds : 0
    }
}

public struct RouterFixtureResult: Codable, Equatable, Sendable {
    public let identifier: String
    public let expected: RouteKind
    public let annotatedSeconds: Double
    public let measuredSeconds: Double
    public let windowCount: Int
    public let dialogueWindows: Int
    public let singingWindows: Int
    public let nonVocalWindows: Int
    public let uncertainWindows: Int
}

public struct RouterBenchmarkReport: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String
    public let machine: String
    public let operatingSystem: String
    public let fixtureManifest: String
    public let fixtureAnnotationVersion: String
    public let modelIdentifier: String
    public let reference: String
    public let thresholds: RouterThresholds
    public let dataset: RouterDatasetSummary
    public let qualification: YAMNetQualification
    public let comparedWindows: Int
    public let matchingTop1Windows: Int
    public let maximumRouteScoreError: Double
    public let fixtures: [RouterFixtureResult]
    public let accepted: Bool
    public let stopReason: String?
}

public enum RouterBenchmarkCommand {
    public static func run(arguments: [String]) async throws -> RouterBenchmarkReport {
        let options = try RouterBenchmarkOptions(arguments: arguments)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let sourceFixtureManifest = try decoder.decode(
            RouterFixtureManifest.self,
            from: Data(contentsOf: options.fixtures)
        )
        let modelManifest = try decoder.decode(
            RouterModelManifest.self,
            from: Data(contentsOf: options.modelManifest)
        )
        let fixtureManifest = try qualificationFixtures(
            sourceFixtureManifest,
            model: modelManifest.router,
            options: options,
            decoder: decoder
        )
        let reference = try decoder.decode(
            RouterReference.self,
            from: Data(contentsOf: options.reference)
        )
        try validate(
            fixtures: fixtureManifest,
            model: modelManifest.router,
            reference: reference
        )

        let dataset = datasetSummary(fixtureManifest.cases)
        let modelURL = options.models
            .appending(path: modelManifest.router.identifier, directoryHint: .isDirectory)
            .appending(path: modelManifest.router.conversion.output)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw RouterBenchmarkError.modelUnavailable(modelURL.path)
        }
        let classifier = try YAMNetClassifier(modelURL: modelURL, computeUnits: .all)
        let router = ContentRouter()
        let referenceByIdentifier = Dictionary(
            uniqueKeysWithValues: reference.cases.map { ($0.identifier, $0) }
        )

        var metrics = RouterMetricsAccumulator()
        var comparedWindows = 0
        var matchingTop1Windows = 0
        var maximumRouteScoreError = 0.0
        var totalInferenceSeconds = 0.0
        var totalMeasuredSeconds = 0.0
        var fixtureResults: [RouterFixtureResult] = []

        for fixture in fixtureManifest.cases {
            guard let referenceFixture = referenceByIdentifier[fixture.identifier] else {
                throw RouterBenchmarkError.referenceMismatch(fixture.identifier)
            }
            let samples = try decodeMono16k(fixture.sourceURL(relativeTo: options.projectRoot))
            let decodedSeconds = Double(samples.count) / Double(YAMNetClassifier.sampleRate)
            guard abs(decodedSeconds - fixture.durationSeconds) <= 0.05 else {
                throw RouterBenchmarkError.durationMismatch(fixture.identifier)
            }

            var recentScores: [Score] = []
            var measuredSeconds = 0.0
            var dialogueWindows = 0
            var singingWindows = 0
            var nonVocalWindows = 0
            var uncertainWindows = 0

            for window in referenceFixture.windows {
                let input = paddedWindow(samples, offset: window.sampleOffset)
                let started = ContinuousClock.now
                let prediction = try await classifier.predict(samples: input)
                totalInferenceSeconds += seconds(started.duration(to: .now))
                comparedWindows += 1
                if prediction.topClassIndex == window.topClassIndex {
                    matchingTop1Windows += 1
                }
                let scoreError = [
                    abs(prediction.score.speech - window.speech),
                    abs(prediction.score.singing - window.singing),
                    abs(prediction.score.humming - window.humming),
                    abs(prediction.score.music - window.music),
                ].max() ?? 0
                maximumRouteScoreError = max(maximumRouteScoreError, scoreError)

                recentScores.append(prediction.score)
                if recentScores.count > router.requiredScoreCount {
                    recentScores.removeFirst()
                }
                let actual = router.route(
                    vadActive: fixture.routeKind != .nonVocal,
                    scores: recentScores
                )
                switch actual {
                case .dialogue: dialogueWindows += 1
                case .singing: singingWindows += 1
                case .nonVocal: nonVocalWindows += 1
                case .uncertain: uncertainWindows += 1
                }
                let startSeconds = Double(window.sampleOffset)
                    / Double(YAMNetClassifier.sampleRate)
                let duration = min(
                    Double(YAMNetClassifier.hopSampleCount)
                        / Double(YAMNetClassifier.sampleRate),
                    max(0, fixture.durationSeconds - startSeconds)
                )
                metrics.record(
                    expected: fixture.routeKind,
                    actual: actual,
                    durationSeconds: duration
                )
                measuredSeconds += duration
                totalMeasuredSeconds += duration
            }
            fixtureResults.append(RouterFixtureResult(
                identifier: fixture.identifier,
                expected: fixture.routeKind,
                annotatedSeconds: fixture.durationSeconds,
                measuredSeconds: measuredSeconds,
                windowCount: referenceFixture.windows.count,
                dialogueWindows: dialogueWindows,
                singingWindows: singingWindows,
                nonVocalWindows: nonVocalWindows,
                uncertainWindows: uncertainWindows
            ))
        }

        guard comparedWindows > 0, totalMeasuredSeconds > 0 else {
            throw RouterBenchmarkError.emptyReference
        }
        let qualification = YAMNetQualification(
            top1Agreement: Double(matchingTop1Windows) / Double(comparedWindows),
            singingRecall: metrics.singingRecall,
            singingSentAsDialogueRatio: metrics.singingSentAsDialogueRatio,
            dialogueRecall: metrics.dialogueRecall,
            realtimeFactor: totalInferenceSeconds / totalMeasuredSeconds
        )
        let accepted = dataset.accepted && qualification.accepted
        let stopReason: String?
        if accepted {
            stopReason = nil
        } else if !dataset.accepted {
            stopReason = "fixture_duration_below_minimum"
        } else {
            stopReason = "qualification_threshold_not_met"
        }
        let report = RouterBenchmarkReport(
            schemaVersion: 1,
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            machine: machineSummary(),
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            fixtureManifest: options.fixtures.path,
            fixtureAnnotationVersion: fixtureManifest.annotationVersion,
            modelIdentifier: modelManifest.router.identifier,
            reference: options.reference.path,
            thresholds: .writtenSpecification,
            dataset: dataset,
            qualification: qualification,
            comparedWindows: comparedWindows,
            matchingTop1Windows: matchingTop1Windows,
            maximumRouteScoreError: maximumRouteScoreError,
            fixtures: fixtureResults,
            accepted: accepted,
            stopReason: stopReason
        )
        try write(report, to: options.output)
        return report
    }

    private static func qualificationFixtures(
        _ manifest: RouterFixtureManifest,
        model: RouterModelManifest.Router,
        options: RouterBenchmarkOptions,
        decoder: JSONDecoder
    ) throws -> RouterFixtureManifest {
        guard let qualification = manifest.routerQualification else {
            return manifest
        }
        let indexURL = qualification.index.hasPrefix("/")
            ? URL(fileURLWithPath: qualification.index)
            : options.projectRoot.appending(path: qualification.index)
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            throw RouterBenchmarkError.fixtureIndexUnavailable(indexURL.path)
        }
        let indexData = try Data(contentsOf: indexURL)
        guard RouterArtifactIntegrity.matchesSHA256(
            indexData,
            expected: model.routeProjection.trainingFixtureIndexSha256
        ) else {
            throw RouterBenchmarkError.fixtureChecksumMismatch(indexURL.path)
        }
        let index = try decoder.decode(
            RouterFixtureIndex.self,
            from: indexData
        )
        guard index.schemaVersion == 1,
              index.annotationVersion == qualification.annotationVersion,
              index.cases.allSatisfy({ fixture in
                  let url = fixture.sourceURL(relativeTo: options.projectRoot)
                  return FileManager.default.fileExists(atPath: url.path)
                      && fixture.sha256.map {
                          RouterArtifactIntegrity.matchesSHA256(at: url, expected: $0)
                      } == true
              })
        else {
            throw RouterBenchmarkError.invalidManifest
        }
        return RouterFixtureManifest(
            schemaVersion: manifest.schemaVersion,
            annotationVersion: index.annotationVersion,
            cases: index.cases,
            routerQualification: nil
        )
    }

    private static func validate(
        fixtures: RouterFixtureManifest,
        model: RouterModelManifest.Router,
        reference: RouterReference
    ) throws {
        guard let modelWeights = model.artifacts.first(where: {
            $0.filename == model.conversion.weights
        }),
              fixtures.schemaVersion == 1,
              !fixtures.annotationVersion.isEmpty,
              !fixtures.cases.isEmpty,
              Set(fixtures.cases.map(\.identifier)).count == fixtures.cases.count,
              fixtures.cases.allSatisfy({
                  $0.durationSeconds > 0
                      && $0.routeKind != .uncertain
                      && !$0.sourcePath.isEmpty
              }),
              model.status == "ready",
              reference.schemaVersion == 1,
              reference.model.identifier == model.identifier,
              reference.model.weightsSha256 == modelWeights.sha256,
              reference.model.routeProjectionSha256 == model.routeProjection.weights.sha256,
              reference.sampleRate == YAMNetClassifier.sampleRate,
              reference.windowSamples == YAMNetClassifier.windowSampleCount,
              reference.hopSamples == YAMNetClassifier.hopSampleCount,
              Set(reference.cases.map(\.identifier)) == Set(fixtures.cases.map(\.identifier)),
              reference.cases.allSatisfy({ !$0.windows.isEmpty })
        else {
            throw RouterBenchmarkError.invalidManifest
        }
    }

    private static func datasetSummary(
        _ fixtures: [RouterFixtureManifest.Fixture]
    ) -> RouterDatasetSummary {
        RouterDatasetSummary(
            totalSeconds: fixtures.reduce(0) { $0 + $1.durationSeconds },
            dialogueSeconds: fixtures
                .filter { $0.routeKind == .dialogue }
                .reduce(0) { $0 + $1.durationSeconds },
            singingSeconds: fixtures
                .filter { $0.routeKind == .singing }
                .reduce(0) { $0 + $1.durationSeconds }
        )
    }

    private static func paddedWindow(_ samples: [Float], offset: Int) -> [Float] {
        var window = [Float](repeating: 0, count: YAMNetClassifier.windowSampleCount)
        guard offset >= 0, offset < samples.count else { return window }
        let count = min(YAMNetClassifier.windowSampleCount, samples.count - offset)
        window.replaceSubrange(0..<count, with: samples[offset..<(offset + count)])
        return window
    }

    private static func decodeMono16k(_ input: URL) throws -> [Float] {
        let candidates = [
            ProcessInfo.processInfo.environment["FFMPEG"],
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
        ].compactMap { $0 }
        guard let executable = candidates.first(where: FileManager.default.isExecutableFile) else {
            throw RouterBenchmarkError.ffmpegUnavailable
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
            throw RouterBenchmarkError.decodeFailed(
                String(data: error, encoding: .utf8) ?? "unknown FFmpeg error"
            )
        }
        guard data.count.isMultiple(of: MemoryLayout<Float>.size) else {
            throw RouterBenchmarkError.invalidPCM
        }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private static func write(_ report: RouterBenchmarkReport, to output: URL) throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(
            at: output.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoder.encode(report).write(to: output, options: .atomic)
    }

    private static func machineSummary() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var value = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &value, &size, nil, 0)
        let bytes = value.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private struct RouterBenchmarkOptions {
    let fixtures: URL
    let models: URL
    let modelManifest: URL
    let reference: URL
    let output: URL
    let projectRoot: URL

    init(arguments: [String]) throws {
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag),
                  arguments.indices.contains(index + 1)
            else {
                return nil
            }
            return arguments[index + 1]
        }
        guard arguments.contains("--router"),
              let fixtures = value(after: "--fixtures"),
              let output = value(after: "--json")
        else {
            throw BenchmarkCommandError.usage
        }
        self.fixtures = URL(fileURLWithPath: fixtures).standardizedFileURL
        self.output = URL(fileURLWithPath: output).standardizedFileURL
        guard let projectRoot = Self.findProjectRoot(from: self.fixtures) else {
            throw RouterBenchmarkError.invalidManifest
        }
        self.projectRoot = projectRoot
        modelManifest = projectRoot.appending(path: "Models/manifest.json")
        models = value(after: "--models").map {
            URL(fileURLWithPath: $0).standardizedFileURL
        } ?? projectRoot.appending(path: ".artifacts/models", directoryHint: .isDirectory)
        reference = value(after: "--reference").map {
            URL(fileURLWithPath: $0).standardizedFileURL
        } ?? projectRoot.appending(path: ".artifacts/yamnet-reference.json")
    }

    private static func findProjectRoot(from fixtureManifest: URL) -> URL? {
        var directory = fixtureManifest.deletingLastPathComponent()
        while directory.path != "/" {
            if FileManager.default.fileExists(
                atPath: directory.appending(path: "Models/manifest.json").path
            ) {
                return directory
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }
}

private struct RouterFixtureManifest: Decodable {
    let schemaVersion: Int
    let annotationVersion: String
    let cases: [Fixture]
    let routerQualification: Qualification?

    struct Qualification: Decodable {
        let annotationVersion: String
        let index: String
    }

    struct Fixture: Decodable {
        let identifier: String
        let durationSeconds: Double
        let routeKind: RouteKind
        let vocalCandidate: String?
        let dialogueReference: String?
        let sha256: String?

        var sourcePath: String {
            vocalCandidate ?? dialogueReference ?? ""
        }

        func sourceURL(relativeTo root: URL) -> URL {
            sourcePath.hasPrefix("/")
                ? URL(fileURLWithPath: sourcePath)
                : root.appending(path: sourcePath)
        }

        private enum CodingKeys: String, CodingKey {
            case identifier = "id"
            case durationSeconds
            case routeKind
            case vocalCandidate
            case dialogueReference
            case sha256
        }
    }
}

private struct RouterFixtureIndex: Decodable {
    let schemaVersion: Int
    let annotationVersion: String
    let cases: [RouterFixtureManifest.Fixture]
}

private struct RouterModelManifest: Decodable {
    let router: Router

    struct Router: Decodable {
        let identifier: String
        let status: String
        let conversion: Conversion
        let routeProjection: RouteProjection
        let artifacts: [Artifact]
    }

    struct Conversion: Decodable {
        let weights: String
        let output: String
    }

    struct RouteProjection: Decodable {
        struct Resource: Decodable {
            let sha256: String
        }

        let weights: Resource
        let trainingFixtureIndexSha256: String
    }

    struct Artifact: Decodable {
        let filename: String
        let sha256: String
    }
}

private struct RouterReference: Decodable {
    let schemaVersion: Int
    let model: Model
    let sampleRate: Int
    let windowSamples: Int
    let hopSamples: Int
    let cases: [Fixture]

    struct Model: Decodable {
        let identifier: String
        let weightsSha256: String
        let routeProjectionSha256: String
    }

    struct Fixture: Decodable {
        let identifier: String
        let windows: [Window]

        private enum CodingKeys: String, CodingKey {
            case identifier = "id"
            case windows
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
}

public enum RouterBenchmarkError: Error, CustomStringConvertible {
    case invalidManifest
    case fixtureIndexUnavailable(String)
    case fixtureChecksumMismatch(String)
    case modelUnavailable(String)
    case referenceMismatch(String)
    case durationMismatch(String)
    case emptyReference
    case ffmpegUnavailable
    case decodeFailed(String)
    case invalidPCM

    public var description: String {
        switch self {
        case .invalidManifest:
            "invalid router benchmark manifest"
        case .fixtureIndexUnavailable(let path):
            "router qualification index is unavailable: \(path); run model-lab router-fixtures"
        case .fixtureChecksumMismatch(let path):
            "router qualification artifact checksum does not match: \(path)"
        case .modelUnavailable(let path):
            "YAMNet Core ML model is unavailable: \(path)"
        case .referenceMismatch(let identifier):
            "YAMNet reference does not match fixture: \(identifier)"
        case .durationMismatch(let identifier):
            "decoded duration does not match fixture annotation: \(identifier)"
        case .emptyReference:
            "YAMNet reference contains no comparable windows"
        case .ffmpegUnavailable:
            "FFmpeg is required for router qualification"
        case .decodeFailed(let message):
            "FFmpeg could not decode router fixture: \(message)"
        case .invalidPCM:
            "FFmpeg returned invalid Float32 PCM"
        }
    }
}

enum RouterArtifactIntegrity {
    static func matchesSHA256(_ data: Data, expected: String) -> Bool {
        guard expected.count == 64,
              expected.allSatisfy({ $0.isHexDigit && !$0.isUppercase })
        else {
            return false
        }
        let actual = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
        return actual == expected
    }

    static func matchesSHA256(at url: URL, expected: String) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return false
        }
        return matchesSHA256(data, expected: expected)
    }
}
