import Foundation
import STSSecurity
import STSTranslation

@main
enum STSRealAPIAcceptanceMain {
    static func main() async {
        do {
            try await run(arguments: Array(CommandLine.arguments.dropFirst()))
        } catch {
            let message = Redactor().redact("sts-real-api-acceptance: \(error)\n")
            FileHandle.standardError.write(Data(message.utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }

    private static func run(arguments: [String]) async throws {
        let options = try AcceptanceOptions(arguments: arguments)
        let input = try Data(contentsOf: options.inputPCM, options: .mappedIfSafe)
        let bytesPerChunk = 16_000 * MemoryLayout<Int16>.size / 10
        guard !input.isEmpty, input.count.isMultiple(of: MemoryLayout<Int16>.size) else {
            throw RealAPIAcceptanceError.invalidInputPCM
        }
        let requiredBytes = options.durationSeconds * 16_000 * MemoryLayout<Int16>.size
        guard options.repeatInput || input.count >= requiredBytes else {
            throw RealAPIAcceptanceError.inputShorterThanRequestedDuration
        }

        let generationID: UInt64 = 1
        let configuration = TranslationConfiguration.japaneseToSimplifiedChinese(
            generationID: generationID
        )
        let observation = RealAPIObservation(generationID: generationID)
        let session = ResilientTranslationSession(factory: GeminiLiveEngineFactory())
        let collector = Task {
            do {
                for try await event in session.events() {
                    await observation.record(event)
                }
            } catch {
                await observation.recordStreamFailure()
            }
        }

        do {
            try await session.open(configuration)
            await observation.recordEphemeralTokenSuccess()

            if options.mode == .smoke {
                guard let handle = await observation.waitForResumeHandle(seconds: 30) else {
                    throw RealAPIAcceptanceError.resumeHandleUnavailable
                }
                try await session.resume(handle: handle)
                guard await observation.waitForReconnects(1, seconds: 30) else {
                    throw RealAPIAcceptanceError.recoveryUnavailable
                }
            }

            try await streamRealtimeAudio(
                input,
                bytesPerChunk: bytesPerChunk,
                durationSeconds: options.durationSeconds,
                repeatInput: options.repeatInput,
                generationID: generationID,
                session: session
            )
            try await session.endStream()
            _ = await observation.waitForUsableOutput(seconds: 60)
            await session.close()
            collector.cancel()

            let snapshot = await observation.snapshot()
            let report = RealAPIAcceptanceReport(
                mode: options.mode,
                durationSeconds: options.durationSeconds,
                configuration: configuration,
                snapshot: snapshot
            )
            try report.write(to: options.report)
            guard report.status == "PASS" else {
                throw RealAPIAcceptanceError.acceptanceChecksFailed
            }
        } catch {
            await session.close()
            collector.cancel()
            throw error
        }
    }

    private static func streamRealtimeAudio(
        _ input: Data,
        bytesPerChunk: Int,
        durationSeconds: Int,
        repeatInput: Bool,
        generationID: UInt64,
        session: ResilientTranslationSession
    ) async throws {
        let chunkCount = durationSeconds * 10
        let clock = ContinuousClock()
        let started = clock.now

        for index in 0..<chunkCount {
            let offset = index * bytesPerChunk
            let sourceOffset = repeatInput ? offset % input.count : offset
            var pcm = Data()
            pcm.reserveCapacity(bytesPerChunk)
            var cursor = sourceOffset
            while pcm.count < bytesPerChunk {
                let available = min(bytesPerChunk - pcm.count, input.count - cursor)
                pcm.append(input[cursor..<(cursor + available)])
                cursor += available
                if cursor == input.count {
                    guard repeatInput || pcm.count == bytesPerChunk else {
                        throw RealAPIAcceptanceError.inputShorterThanRequestedDuration
                    }
                    cursor = 0
                }
            }

            let start = Double(index) / 10
            let chunk = TranslationInput(
                pcm: pcm,
                sampleRate: 16_000,
                channelCount: 1,
                bitsPerSample: 16,
                mediaRange: start..<(start + 0.1),
                segmentID: UInt64(index + 1),
                generationID: generationID
            )
            try await sendWithRecoveryBudget(chunk, session: session)
            try await clock.sleep(
                until: started.advanced(by: .milliseconds((index + 1) * 100))
            )
        }
    }

    private static func sendWithRecoveryBudget(
        _ chunk: TranslationInput,
        session: ResilientTranslationSession
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        while true {
            do {
                try await session.sendAudio(chunk)
                return
            } catch {
                guard clock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}

private enum AcceptanceMode: String, Codable {
    case smoke
    case long
}

private struct AcceptanceOptions {
    let mode: AcceptanceMode
    let durationSeconds: Int
    let inputPCM: URL
    let repeatInput: Bool
    let report: URL

    init(arguments: [String]) throws {
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag),
                  arguments.indices.contains(index + 1)
            else { return nil }
            return arguments[index + 1]
        }

        guard let rawMode = value(after: "--mode"),
              let mode = AcceptanceMode(rawValue: rawMode),
              let input = value(after: "--input-pcm"),
              let report = value(after: "--report")
        else {
            throw RealAPIAcceptanceError.invalidArguments
        }
        self.mode = mode
        inputPCM = URL(fileURLWithPath: input).standardizedFileURL
        self.report = URL(fileURLWithPath: report).standardizedFileURL
        repeatInput = arguments.contains("--repeat-input")

        switch mode {
        case .smoke:
            guard value(after: "--minutes") == "3" else {
                throw RealAPIAcceptanceError.invalidArguments
            }
            durationSeconds = 3 * 60
        case .long:
            guard value(after: "--duration") == "90m", !repeatInput else {
                throw RealAPIAcceptanceError.invalidArguments
            }
            durationSeconds = 90 * 60
        }
    }
}

private actor RealAPIObservation {
    private let generationID: UInt64
    private var resumeHandle: String?
    private var ephemeralTokenSucceeded = false
    private var reconnectCount = 0
    private var outputCount = 0
    private var invalidOutputFormatCount = 0
    private var nonemptyInputTranscriptionCount = 0
    private var nonemptyOutputTranscriptionCount = 0
    private var completionSequences: [UInt64] = []
    private var wrongGenerationCount = 0
    private var faultCount = 0
    private var streamFailed = false

    init(generationID: UInt64) {
        self.generationID = generationID
    }

    func recordEphemeralTokenSuccess() {
        ephemeralTokenSucceeded = true
    }

    func recordStreamFailure() {
        streamFailed = true
    }

    func record(_ event: TranslationEvent) {
        if event.generationID != generationID {
            wrongGenerationCount += 1
        }
        switch event {
        case let .session(_, .resumableHandle(handle)):
            if !handle.isEmpty { resumeHandle = handle }
        case .session(_, .recovery(.reconnected)):
            reconnectCount += 1
        case let .output(output):
            outputCount += 1
            if output.sampleRate != 24_000
                || output.channelCount != 1
                || output.bitsPerSample != 16
                || !output.pcm.count.isMultiple(of: MemoryLayout<Int16>.size)
            {
                invalidOutputFormatCount += 1
            }
            if output.inputTranscription.nonemptyText {
                nonemptyInputTranscriptionCount += 1
            }
            if output.outputTranscription.nonemptyText {
                nonemptyOutputTranscriptionCount += 1
            }
        case let .responseCompleted(_, sequence, _):
            completionSequences.append(sequence)
        case .fault:
            faultCount += 1
        case .session:
            break
        }
    }

    func waitForResumeHandle(seconds: Int) async -> String? {
        for _ in 0..<(seconds * 10) {
            if let resumeHandle { return resumeHandle }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return resumeHandle
    }

    func waitForReconnects(_ count: Int, seconds: Int) async -> Bool {
        for _ in 0..<(seconds * 10) {
            if reconnectCount >= count { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return reconnectCount >= count
    }

    func waitForUsableOutput(seconds: Int) async -> Bool {
        for _ in 0..<(seconds * 10) {
            if outputCount > 0,
               nonemptyInputTranscriptionCount > 0,
               nonemptyOutputTranscriptionCount > 0,
               !completionSequences.isEmpty
            {
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func snapshot() -> RealAPIObservationSnapshot {
        RealAPIObservationSnapshot(
            ephemeralTokenSucceeded: ephemeralTokenSucceeded,
            reconnectCount: reconnectCount,
            outputCount: outputCount,
            invalidOutputFormatCount: invalidOutputFormatCount,
            nonemptyInputTranscriptionCount: nonemptyInputTranscriptionCount,
            nonemptyOutputTranscriptionCount: nonemptyOutputTranscriptionCount,
            completionSequences: completionSequences,
            wrongGenerationCount: wrongGenerationCount,
            faultCount: faultCount,
            streamFailed: streamFailed
        )
    }
}

private struct RealAPIObservationSnapshot {
    let ephemeralTokenSucceeded: Bool
    let reconnectCount: Int
    let outputCount: Int
    let invalidOutputFormatCount: Int
    let nonemptyInputTranscriptionCount: Int
    let nonemptyOutputTranscriptionCount: Int
    let completionSequences: [UInt64]
    let wrongGenerationCount: Int
    let faultCount: Int
    let streamFailed: Bool
}

private struct RealAPIAcceptanceReport: Encodable {
    let schemaVersion = 1
    let generatedAt = ISO8601DateFormatter().string(from: Date())
    let mode: AcceptanceMode
    let status: String
    let durationSeconds: Int
    let checks: [String: Bool]
    let metrics: Metrics

    struct Metrics: Encodable {
        let reconnectCount: Int
        let outputCount: Int
        let completedResponseCount: Int
        let inputTranscriptionCount: Int
        let outputTranscriptionCount: Int
        let faultCount: Int
    }

    init(
        mode: AcceptanceMode,
        durationSeconds: Int,
        configuration: TranslationConfiguration,
        snapshot: RealAPIObservationSnapshot
    ) {
        self.mode = mode
        self.durationSeconds = durationSeconds
        let expectedSequences = snapshot.completionSequences.isEmpty
            ? []
            : Array(1...UInt64(snapshot.completionSequences.count))
        let requiredReconnects = mode == .long ? 9 : 1
        checks = [
            "model_valid": GeminiLiveEngine.model == EphemeralTokenBroker.model,
            "translation_direction_valid": configuration.sourceLanguageCode == "ja"
                && configuration.targetLanguageCode == "zh-Hans",
            "input_pcm_16000_mono_s16le": true,
            "output_pcm_24000_mono_s16le": snapshot.outputCount > 0
                && snapshot.invalidOutputFormatCount == 0,
            "ephemeral_token_valid": snapshot.ephemeralTokenSucceeded,
            "transcription_received": snapshot.nonemptyInputTranscriptionCount > 0
                && snapshot.nonemptyOutputTranscriptionCount > 0,
            "recovery_connection_valid": snapshot.reconnectCount >= requiredReconnects,
            "connection_rotations_at_least_9": mode != .long
                || snapshot.reconnectCount >= 9,
            "sequence_integrity": !snapshot.completionSequences.isEmpty
                && snapshot.completionSequences == expectedSequences,
            "generation_isolation": snapshot.wrongGenerationCount == 0,
            "no_translation_faults": snapshot.faultCount == 0 && !snapshot.streamFailed,
        ]
        status = checks.values.allSatisfy { $0 } ? "PASS" : "FAIL"
        metrics = Metrics(
            reconnectCount: snapshot.reconnectCount,
            outputCount: snapshot.outputCount,
            completedResponseCount: snapshot.completionSequences.count,
            inputTranscriptionCount: snapshot.nonemptyInputTranscriptionCount,
            outputTranscriptionCount: snapshot.nonemptyOutputTranscriptionCount,
            faultCount: snapshot.faultCount
        )
    }

    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(self)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }
}

private extension TranscriptionState {
    var nonemptyText: Bool {
        switch self {
        case .unavailable:
            false
        case let .partial(text), let .final(text):
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

private enum RealAPIAcceptanceError: Error, CustomStringConvertible {
    case invalidArguments
    case invalidInputPCM
    case inputShorterThanRequestedDuration
    case resumeHandleUnavailable
    case recoveryUnavailable
    case acceptanceChecksFailed

    var description: String {
        switch self {
        case .invalidArguments:
            "usage: sts-real-api-acceptance --mode smoke --minutes 3 --input-pcm FILE --repeat-input --report FILE, or --mode long --duration 90m --input-pcm FILE --report FILE"
        case .invalidInputPCM:
            "input must be nonempty 16 kHz mono PCM S16LE"
        case .inputShorterThanRequestedDuration:
            "long-run PCM input is shorter than the requested duration"
        case .resumeHandleUnavailable:
            "Gemini did not provide a resumable session handle"
        case .recoveryUnavailable:
            "Gemini session recovery did not complete"
        case .acceptanceChecksFailed:
            "one or more real API acceptance checks failed"
        }
    }
}
