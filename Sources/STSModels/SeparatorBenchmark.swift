import Foundation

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
        let coreMLCompiler = "\(xcodeDeveloper)/usr/bin/coremlcompiler"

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

public struct SeparatorCandidateResult: Codable, Equatable, Sendable {
    public let identifier: String
    public let status: String
    public let qualification: SeparatorQualification?
    public let blocker: String?
}

public struct SeparatorBenchmarkReport: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: String
    public let machine: String
    public let operatingSystem: String
    public let fixtureManifest: String
    public let modelManifest: String
    public let toolchain: ModelToolchainStatus
    public let thresholds: SeparatorThresholds
    public let candidates: [SeparatorCandidateResult]
    public let selectedSeparator: String?
    public let accepted: Bool
    public let stopReason: String?
}

public enum SeparatorBenchmarkCommand {
    public static func run(arguments: [String]) async throws -> SeparatorBenchmarkReport {
        let options = try BenchmarkOptions(arguments: arguments)
        guard FileManager.default.fileExists(atPath: options.fixtures.path),
              FileManager.default.fileExists(atPath: options.models.path)
        else {
            throw SeparatorError.invalidBenchmarkManifest
        }

        let environment = ProcessInfo.processInfo.environment
        let developerDirectory = environment["DEVELOPER_DIR"] ?? selectedDeveloperDirectory()
        let toolchain = ModelToolchainStatus.detect(
            environment: environment.merging(["DEVELOPER_DIR": developerDirectory]) { current, _ in current }
        )
        let candidates = try candidateResults(from: options.models, toolchain: toolchain)
        let acceptedCandidates = candidates.filter { $0.qualification?.accepted == true }
        let selected = acceptedCandidates.min {
            ($0.qualification?.realtimeFactor ?? .infinity)
                < ($1.qualification?.realtimeFactor ?? .infinity)
        }?.identifier
        let report = SeparatorBenchmarkReport(
            schemaVersion: 1,
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            machine: machineSummary(),
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            fixtureManifest: options.fixtures.path,
            modelManifest: options.models.path,
            toolchain: toolchain,
            thresholds: .writtenSpecification,
            candidates: candidates,
            selectedSeparator: selected,
            accepted: selected != nil,
            stopReason: selected == nil
                ? (toolchain.available ? "no_candidate_qualified" : "toolchain_unavailable")
                : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(report)
        try FileManager.default.createDirectory(
            at: options.output.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: options.output, options: .atomic)

        return report
    }

    private static func candidateResults(
        from manifestURL: URL,
        toolchain: ModelToolchainStatus
    ) throws -> [SeparatorCandidateResult] {
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(ModelManifest.self, from: data)
        return manifest.candidates.map { candidate in
            SeparatorCandidateResult(
                identifier: candidate.identifier,
                status: toolchain.available ? candidate.status : "blocked",
                qualification: nil,
                blocker: toolchain.available ? candidate.blocker : "toolchain_unavailable"
            )
        }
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
    let output: URL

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
        self.fixtures = URL(fileURLWithPath: fixtures)
        self.models = URL(fileURLWithPath: models)
        self.output = URL(fileURLWithPath: output)
    }
}

private struct ModelManifest: Decodable {
    let candidates: [Candidate]

    struct Candidate: Decodable {
        let identifier: String
        let status: String
        let blocker: String?
    }
}

public enum BenchmarkCommandError: Error, CustomStringConvertible {
    case usage

    public var description: String {
        switch self {
        case .usage:
            return "usage: sts-model-bench --fixtures <manifest> --models <manifest> --json <report>"
        }
    }
}
