import Darwin
import Foundation
import STSMedia

public struct SeparatorQualification: Codable, Equatable, Sendable {
    public let realtimeFactor: Double
    public let medianDialogueAttenuationDB: Double
    public let p90DialogueAttenuationDB: Double
    public let subjectiveCasesPassed: Int

    public init(
        realtimeFactor: Double,
        medianDialogueAttenuationDB: Double,
        p90DialogueAttenuationDB: Double,
        subjectiveCasesPassed: Int
    ) {
        self.realtimeFactor = realtimeFactor
        self.medianDialogueAttenuationDB = medianDialogueAttenuationDB
        self.p90DialogueAttenuationDB = p90DialogueAttenuationDB
        self.subjectiveCasesPassed = subjectiveCasesPassed
    }

    public var accepted: Bool {
        realtimeFactor <= 0.5
            && medianDialogueAttenuationDB >= 18
            && p90DialogueAttenuationDB >= 12
            && subjectiveCasesPassed == 6
    }
}

public enum ModelToolchainBlocker: String, Codable, Equatable, Sendable {
    case xcodeUnavailable = "xcode_unavailable"
    case metalCompilerUnavailable = "metal_compiler_unavailable"
    case coreMLCompilerUnavailable = "coreml_compiler_unavailable"
}

public struct ModelToolchainStatus: Codable, Equatable, Sendable {
    public let developerDirectory: String
    public let available: Bool
    public let blockers: [ModelToolchainBlocker]

    public static func detect(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> ModelToolchainStatus {
        let configured = environment["DEVELOPER_DIR"]
        let xcodeDeveloper = configured ?? "/Applications/Xcode.app/Contents/Developer"
        let isCommandLineTools = xcodeDeveloper.hasSuffix("/CommandLineTools")
        let xcodebuild = "\(xcodeDeveloper)/usr/bin/xcodebuild"
        let metal = "\(xcodeDeveloper)/Toolchains/XcodeDefault.xctoolchain/usr/bin/metal"
        let coreMLCompiler = "\(xcodeDeveloper)/Toolchains/XcodeDefault.xctoolchain/usr/bin/coremlcompiler"

        var blockers: [ModelToolchainBlocker] = []
        if isCommandLineTools || !fileManager.isExecutableFile(atPath: xcodebuild) {
            blockers.append(.xcodeUnavailable)
        }
        if isCommandLineTools || !fileManager.isExecutableFile(atPath: metal) {
            blockers.append(.metalCompilerUnavailable)
        }
        if isCommandLineTools || !fileManager.isExecutableFile(atPath: coreMLCompiler) {
            blockers.append(.coreMLCompilerUnavailable)
        }
        return ModelToolchainStatus(
            developerDirectory: xcodeDeveloper,
            available: blockers.isEmpty,
            blockers: blockers
        )
    }
}

public struct SeparatorThresholds: Codable, Equatable, Sendable {
    public let maximumRealtimeFactor: Double
    public let minimumMedianDialogueAttenuationDB: Double
    public let minimumP90DialogueAttenuationDB: Double
    public let requiredSubjectiveCases: Int

    public static let writtenSpecification = SeparatorThresholds(
        maximumRealtimeFactor: 0.5,
        minimumMedianDialogueAttenuationDB: 18,
        minimumP90DialogueAttenuationDB: 12,
        requiredSubjectiveCases: 6
    )
}

public enum SeparatorBenchmarkMetrics {
    public static func dialogueAttenuationsDB(
        accompaniment: [Float],
        dialogueReference: [Float],
        framesPerWindow: Int,
        channelCount: Int = 2
    ) -> [Double] {
        guard framesPerWindow > 0, channelCount > 0 else { return [] }
        let sampleCount = min(accompaniment.count, dialogueReference.count)
        let samplesPerWindow = framesPerWindow * channelCount
        guard sampleCount >= samplesPerWindow else { return [] }

        var attenuation: [Double] = []
        for start in stride(from: 0, to: sampleCount, by: samplesPerWindow) {
            let end = min(start + samplesPerWindow, sampleCount)
            guard end - start == samplesPerWindow else { continue }
            var referencePower = 0.0
            var projection = 0.0
            for index in start..<end {
                let reference = Double(dialogueReference[index])
                referencePower += reference * reference
                projection += Double(accompaniment[index]) * reference
            }
            guard referencePower > 1e-9 else { continue }
            let residualCoefficient = max(abs(projection / referencePower), 1e-9)
            attenuation.append(-20 * log10(residualCoefficient))
        }
        return attenuation
    }

    public static func medianDB(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    public static func coverageFloorDB(_ values: [Double], fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let clampedFraction = min(max(fraction, 0), 1)
        let descending = values.sorted(by: >)
        let requiredCount = max(1, Int(ceil(clampedFraction * Double(descending.count))))
        return descending[requiredCount - 1]
    }
}

public struct SeparatorFixtureResult: Codable, Equatable, Sendable {
    public let identifier: String
    public let durationSeconds: Double
    public let elapsedSeconds: Double
    public let realtimeFactor: Double
    public let medianDialogueAttenuationDB: Double
    public let p90DialogueAttenuationDB: Double
    public let measuredDialogueWindows: Int
    public let subjectivePassed: Bool
    public let vocalReviewFile: String
    public let accompanimentReviewFile: String
}

public struct SeparatorCandidateResult: Codable, Equatable, Sendable {
    public let identifier: String
    public let modelVersion: String
    public let status: String
    public let qualification: SeparatorQualification?
    public let fixtures: [SeparatorFixtureResult]
    public let blocker: String?
}

public struct SeparatorBenchmarkReport: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String
    public let machine: String
    public let operatingSystem: String
    public let fixtureManifest: String
    public let fixtureAnnotationVersion: String
    public let subjectiveReviewStatus: String
    public let modelManifest: String
    public let toolchain: ModelToolchainStatus
    public let thresholds: SeparatorThresholds
    public let candidates: [SeparatorCandidateResult]
    public let selectedSeparator: String?
    public let selectionReason: String?
    public let accepted: Bool
    public let stopReason: String?
}

public enum SeparatorBenchmarkCommand {
    public static func run(arguments: [String]) async throws -> SeparatorBenchmarkReport {
        let options = try BenchmarkOptions(arguments: arguments)
        guard FileManager.default.fileExists(atPath: options.fixtures.path),
              FileManager.default.fileExists(atPath: options.models.path),
              FileManager.default.fileExists(atPath: options.modelManifest.path)
        else {
            throw SeparatorError.invalidBenchmarkManifest
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let fixtures = try decoder.decode(
            FixtureManifest.self,
            from: Data(contentsOf: options.fixtures)
        )
        let models = try decoder.decode(
            ModelManifest.self,
            from: Data(contentsOf: options.modelManifest)
        )
        let requiredCategories: Set<String> = [
            "quiet_dialogue",
            "dialogue_with_music",
            "dialogue_with_effects",
            "overlapping_dialogue",
            "reverberant_dialogue",
            "dialogue_with_dense_score",
        ]
        let allSubjectiveCasesPassed = fixtures.cases.allSatisfy(\.subjectivePassed)
        let reviewStateIsConsistent = fixtures.subjectiveReviewStatus == "passed"
            ? allSubjectiveCasesPassed
            : ["pending", "failed"].contains(fixtures.subjectiveReviewStatus)
                && !allSubjectiveCasesPassed
        guard fixtures.schemaVersion == 1,
              !fixtures.annotationVersion.isEmpty,
              fixtures.cases.count == 6,
              Set(fixtures.cases.map(\.identifier)).count == fixtures.cases.count,
              Set(fixtures.cases.map(\.category)) == requiredCategories,
              fixtures.cases.allSatisfy({
                  $0.durationSeconds == 8
                      && !$0.mix.isEmpty
                      && !$0.dialogueReference.isEmpty
              }),
              reviewStateIsConsistent
        else {
            throw SeparatorError.invalidBenchmarkManifest
        }

        let environment = ProcessInfo.processInfo.environment
        let developerDirectory = environment["DEVELOPER_DIR"] ?? selectedDeveloperDirectory()
        let toolchain = ModelToolchainStatus.detect(
            environment: environment.merging(["DEVELOPER_DIR": developerDirectory]) { current, _ in current }
        )
        let candidates: [SeparatorCandidateResult]
        if toolchain.available {
            candidates = await benchmarkCandidates(
                models.candidates,
                fixtures: fixtures,
                options: options
            )
        } else {
            candidates = models.candidates.map {
                blockedResult(for: $0, blocker: "toolchain_unavailable")
            }
        }

        let acceptedCandidates = candidates.filter { $0.qualification?.accepted == true }
        let selected = acceptedCandidates.min {
            ($0.qualification?.realtimeFactor ?? .infinity)
                < ($1.qualification?.realtimeFactor ?? .infinity)
        }?.identifier
        let stopReason: String?
        if selected != nil {
            stopReason = nil
        } else if !toolchain.available {
            stopReason = "toolchain_unavailable"
        } else if candidates.contains(where: { $0.status == "pending_subjective_review" }) {
            stopReason = "subjective_review_pending"
        } else {
            stopReason = "no_candidate_qualified"
        }
        let report = SeparatorBenchmarkReport(
            schemaVersion: 1,
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            machine: machineSummary(),
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            fixtureManifest: options.fixtures.path,
            fixtureAnnotationVersion: fixtures.annotationVersion,
            subjectiveReviewStatus: fixtures.subjectiveReviewStatus,
            modelManifest: options.modelManifest.path,
            toolchain: toolchain,
            thresholds: .writtenSpecification,
            candidates: candidates,
            selectedSeparator: selected,
            selectionReason: selected == nil ? nil : "fastest_qualifying_candidate",
            accepted: selected != nil,
            stopReason: stopReason
        )
        try write(report, to: options.output)
        return report
    }

    private static func benchmarkCandidates(
        _ candidates: [ModelManifest.Candidate],
        fixtures: FixtureManifest,
        options: BenchmarkOptions
    ) async -> [SeparatorCandidateResult] {
        var results: [SeparatorCandidateResult] = []
        for candidate in candidates {
            guard candidate.status == "ready" else {
                results.append(blockedResult(for: candidate, blocker: candidate.blocker ?? "not_ready"))
                continue
            }
            guard candidate.identifier == HTDemucsSeparatorBackend.backendIdentifier else {
                results.append(blockedResult(for: candidate, blocker: "swift_backend_unavailable"))
                continue
            }
            do {
                results.append(try await benchmarkHTDemucs(
                    candidate: candidate,
                    fixtures: fixtures,
                    options: options
                ))
            } catch {
                results.append(SeparatorCandidateResult(
                    identifier: candidate.identifier,
                    modelVersion: candidate.modelVersion,
                    status: "failed",
                    qualification: nil,
                    fixtures: [],
                    blocker: String(describing: error)
                ))
            }
        }
        return results
    }

    private static func benchmarkHTDemucs(
        candidate: ModelManifest.Candidate,
        fixtures: FixtureManifest,
        options: BenchmarkOptions
    ) async throws -> SeparatorCandidateResult {
        let modelDirectory = options.models.appending(path: candidate.identifier, directoryHint: .isDirectory)
        diagnostic("loading \(candidate.identifier) from \(modelDirectory.path)")
        let backend = try HTDemucsSeparatorBackend(modelDirectory: modelDirectory)
        diagnostic("loaded \(candidate.identifier)")
        let ffmpeg = ffmpegExecutable()
        let decoder = FFmpegDecoder(executableURL: ffmpeg, blockFrames: 48_000)
        let reviewDirectory = options.output.deletingLastPathComponent()
            .appending(path: "separator-review", directoryHint: .isDirectory)
            .appending(path: candidate.identifier, directoryHint: .isDirectory)

        var totalAudioSeconds = 0.0
        var totalElapsedSeconds = 0.0
        var allAttenuations: [Double] = []
        var fixtureResults: [SeparatorFixtureResult] = []
        let totalRealtimeBudget = fixtures.cases.reduce(0) { $0 + $1.durationSeconds }
            * SeparatorThresholds.writtenSpecification.maximumRealtimeFactor
        for fixture in fixtures.cases {
            diagnostic("decoding \(fixture.identifier)")
            let mix = try await decode(
                path: fixture.mix,
                root: options.projectRoot,
                decoder: decoder
            )
            let dialogue = try await decode(
                path: fixture.dialogueReference,
                root: options.projectRoot,
                decoder: decoder
            )
            guard mix.samples.count == dialogue.samples.count,
                  mix.frameCount == Int(fixture.durationSeconds * 48_000)
            else {
                throw SeparatorError.invalidBenchmarkManifest
            }

            let clock = ContinuousClock()
            let start = clock.now
            diagnostic("separating \(fixture.identifier)")
            let separated = try await backend.separate(mix)
            let elapsed = seconds(start.duration(to: clock.now))
            diagnostic(
                "separated \(fixture.identifier) in "
                    + String(format: "%.3f seconds", locale: Locale(identifier: "en_US_POSIX"), elapsed)
            )
            let attenuation = SeparatorBenchmarkMetrics.dialogueAttenuationsDB(
                accompaniment: separated.accompaniment.samples,
                dialogueReference: dialogue.samples,
                framesPerWindow: 48_000
            )
            guard !attenuation.isEmpty else {
                throw SeparatorError.invalidBenchmarkManifest
            }

            let fixtureDirectory = reviewDirectory
                .appending(path: fixture.identifier, directoryHint: .isDirectory)
            let vocalURL = fixtureDirectory.appending(path: "vocal.wav")
            let accompanimentURL = fixtureDirectory.appending(path: "accompaniment.wav")
            try Float32WAVWriter.write(separated.vocalCandidate, to: vocalURL)
            try Float32WAVWriter.write(separated.accompaniment, to: accompanimentURL)

            let realtimeFactor = elapsed / fixture.durationSeconds
            totalAudioSeconds += fixture.durationSeconds
            totalElapsedSeconds += elapsed
            allAttenuations.append(contentsOf: attenuation)
            fixtureResults.append(SeparatorFixtureResult(
                identifier: fixture.identifier,
                durationSeconds: fixture.durationSeconds,
                elapsedSeconds: elapsed,
                realtimeFactor: realtimeFactor,
                medianDialogueAttenuationDB: SeparatorBenchmarkMetrics.medianDB(attenuation),
                p90DialogueAttenuationDB: SeparatorBenchmarkMetrics.coverageFloorDB(
                    attenuation,
                    fraction: 0.9
                ),
                measuredDialogueWindows: attenuation.count,
                subjectivePassed: fixture.subjectivePassed,
                vocalReviewFile: vocalURL.path,
                accompanimentReviewFile: accompanimentURL.path
            ))
            if totalElapsedSeconds > totalRealtimeBudget {
                diagnostic("stopping early: the written realtime budget is no longer reachable")
                break
            }
        }

        let qualification = SeparatorQualification(
            realtimeFactor: totalElapsedSeconds / totalAudioSeconds,
            medianDialogueAttenuationDB: SeparatorBenchmarkMetrics.medianDB(allAttenuations),
            p90DialogueAttenuationDB: SeparatorBenchmarkMetrics.coverageFloorDB(
                allAttenuations,
                fraction: 0.9
            ),
            subjectiveCasesPassed: fixtures.cases.filter(\.subjectivePassed).count
        )
        let objectiveAccepted = qualification.realtimeFactor
                <= SeparatorThresholds.writtenSpecification.maximumRealtimeFactor
            && qualification.medianDialogueAttenuationDB
                >= SeparatorThresholds.writtenSpecification.minimumMedianDialogueAttenuationDB
            && qualification.p90DialogueAttenuationDB
                >= SeparatorThresholds.writtenSpecification.minimumP90DialogueAttenuationDB
        let status: String
        let blocker: String?
        if qualification.accepted {
            status = "qualified"
            blocker = nil
        } else if objectiveAccepted {
            status = "pending_subjective_review"
            blocker = "subjective_review_pending"
        } else {
            status = "rejected"
            blocker = "objective_threshold_not_met"
        }
        return SeparatorCandidateResult(
            identifier: candidate.identifier,
            modelVersion: candidate.modelVersion,
            status: status,
            qualification: qualification,
            fixtures: fixtureResults,
            blocker: blocker
        )
    }

    private static func decode(
        path: String,
        root: URL,
        decoder: FFmpegDecoder
    ) async throws -> PCMBlock {
        let url = path.hasPrefix("/")
            ? URL(fileURLWithPath: path)
            : root.appending(path: path)
        var samples: [Float] = []
        for try await block in decoder.decode(
            file: url,
            trackID: 0,
            start: 0,
            generationID: 1
        ) {
            samples.append(contentsOf: block.samples)
        }
        guard !samples.isEmpty else { throw SeparatorError.invalidBenchmarkManifest }
        let duration = Double(samples.count / 2) / 48_000
        return PCMBlock(samples: samples, range: 0..<duration, generationID: 1)
    }

    private static func blockedResult(
        for candidate: ModelManifest.Candidate,
        blocker: String
    ) -> SeparatorCandidateResult {
        SeparatorCandidateResult(
            identifier: candidate.identifier,
            modelVersion: candidate.modelVersion,
            status: "blocked",
            qualification: nil,
            fixtures: [],
            blocker: blocker
        )
    }

    private static func ffmpegExecutable() -> URL {
        let candidates = [
            ProcessInfo.processInfo.environment["FFMPEG"],
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
        ].compactMap { $0 }
        let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:))
            ?? "/opt/homebrew/bin/ffmpeg"
        return URL(fileURLWithPath: path)
    }

    private static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private static func write(_ report: SeparatorBenchmarkReport, to output: URL) throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(report)
        try FileManager.default.createDirectory(
            at: output.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: output, options: .atomic)
    }

    private static func diagnostic(_ message: String) {
        FileHandle.standardError.write(Data("[sts-model-bench] \(message)\n".utf8))
    }

    private static func selectedDeveloperDirectory() -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let path = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return path.isEmpty ? "/Library/Developer/CommandLineTools" : path
        } catch {
            return "/Library/Developer/CommandLineTools"
        }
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

private struct BenchmarkOptions {
    let fixtures: URL
    let models: URL
    let modelManifest: URL
    let output: URL
    let projectRoot: URL

    init(arguments: [String]) throws {
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else {
                return nil
            }
            return arguments[index + 1]
        }
        guard let fixtures = value(after: "--fixtures"),
              let models = value(after: "--models"),
              let output = value(after: "--json")
        else {
            throw BenchmarkCommandError.usage
        }
        self.fixtures = URL(fileURLWithPath: fixtures).standardizedFileURL
        self.output = URL(fileURLWithPath: output).standardizedFileURL
        guard let projectRoot = Self.findProjectRoot(from: self.fixtures) else {
            throw SeparatorError.invalidBenchmarkManifest
        }
        self.projectRoot = projectRoot

        let modelsURL = URL(fileURLWithPath: models).standardizedFileURL
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: modelsURL.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            self.models = modelsURL
            self.modelManifest = projectRoot.appending(path: "Models/manifest.json")
        } else {
            self.models = projectRoot.appending(path: ".artifacts/models", directoryHint: .isDirectory)
            self.modelManifest = modelsURL
        }
    }

    private static func findProjectRoot(from fixtureManifest: URL) -> URL? {
        var directory = fixtureManifest.deletingLastPathComponent()
        while directory.path != "/" {
            let manifest = directory.appending(path: "Models/manifest.json")
            if FileManager.default.fileExists(atPath: manifest.path) {
                return directory
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }
}

private struct FixtureManifest: Decodable {
    let schemaVersion: Int
    let annotationVersion: String
    let subjectiveReviewStatus: String
    let cases: [Fixture]

    struct Fixture: Decodable {
        let identifier: String
        let category: String
        let durationSeconds: Double
        let mix: String
        let dialogueReference: String
        let subjectivePassed: Bool

        private enum CodingKeys: String, CodingKey {
            case identifier = "id"
            case category
            case durationSeconds
            case mix
            case dialogueReference
            case subjectivePassed
        }
    }
}

private struct ModelManifest: Decodable {
    let candidates: [Candidate]

    struct Candidate: Decodable {
        let identifier: String
        let status: String
        let blocker: String?
        let implementation: Implementation
        let artifacts: [Artifact]

        var modelVersion: String {
            artifacts.first?.version ?? implementation.revision
        }
    }

    struct Implementation: Decodable {
        let revision: String
    }

    struct Artifact: Decodable {
        let version: String
    }
}

private enum Float32WAVWriter {
    static func write(_ block: PCMBlock, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let channelCount = UInt16(block.format.channelCount)
        let sampleRate = UInt32(block.format.sampleRate)
        let bitsPerSample: UInt16 = 32
        let blockAlign = channelCount * bitsPerSample / 8
        let byteRate = sampleRate * UInt32(blockAlign)
        let sampleBytes = block.samples.count * MemoryLayout<Float>.size
        guard sampleBytes <= Int(UInt32.max) - 36 else {
            throw SeparatorError.invalidBenchmarkManifest
        }

        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + sampleBytes), to: &data)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16), to: &data)
        append(UInt16(3), to: &data)
        append(channelCount, to: &data)
        append(sampleRate, to: &data)
        append(byteRate, to: &data)
        append(blockAlign, to: &data)
        append(bitsPerSample, to: &data)
        data.append(contentsOf: "data".utf8)
        append(UInt32(sampleBytes), to: &data)
        for sample in block.samples {
            append(sample.bitPattern, to: &data)
        }
        try data.write(to: url, options: .atomic)
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}

public enum BenchmarkCommandError: Error, CustomStringConvertible {
    case usage

    public var description: String {
        switch self {
        case .usage:
            return "usage: sts-model-bench [--router] --fixtures <manifest> [--models <directory>] [--reference <json>] --json <report>"
        }
    }
}
