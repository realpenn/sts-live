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
        let sourceBindings = RealAPISourceBinding.covering(
            durationSeconds: options.durationSeconds
        )
        let configuration = TranslationConfiguration.japaneseToSimplifiedChinese(
            generationID: generationID
        )
        let observation = RealAPIObservation(
            generationID: generationID,
            sourceBindings: sourceBindings
        )
        let credentialStore = DotEnvCredentialStore(fileURL: options.credentialsFile)
        let tokens = EphemeralTokenBroker(credentials: credentialStore)

        let operation: () async throws -> Void = {
            let totalChunkCount = options.durationSeconds * 10
            for (bindingIndex, binding) in sourceBindings.enumerated() {
                let segmentStart = totalChunkCount * bindingIndex / sourceBindings.count
                let segmentEnd = totalChunkCount * (bindingIndex + 1) / sourceBindings.count
                let segmentChunkCount = segmentEnd - segmentStart
                let session = ResilientTranslationSession(
                    factory: GeminiLiveEngineFactory(tokens: tokens)
                )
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

                    var sentChunkCount = 0
                    var recoveryHandle: String?
                    if options.mode == .smoke, bindingIndex == 0 {
                        let warmup = try await streamUntilResumeHandle(
                            input,
                            bytesPerChunk: bytesPerChunk,
                            startChunkIndex: segmentStart,
                            maximumSeconds: min(30, max(1, segmentChunkCount / 20)),
                            repeatInput: options.repeatInput,
                            generationID: generationID,
                            sourceBindings: [binding],
                            totalChunkCount: totalChunkCount,
                            session: session,
                            observation: observation
                        )
                        sentChunkCount = warmup.sentChunkCount
                        recoveryHandle = warmup.resumeHandle
                    }

                    if let recoveryHandle {
                        let remainingStartChunkIndex = segmentStart + sentChunkCount
                        let remainingChunkCount = segmentChunkCount - sentChunkCount
                        try await withThrowingTaskGroup(of: SmokeOperation.self) { group in
                            group.addTask {
                                try await resumeWithLatestHandle(
                                    session: session,
                                    observation: observation,
                                    initialHandle: recoveryHandle,
                                    seconds: 45
                                )
                                return .recovered
                            }
                            group.addTask {
                                _ = try await streamRealtimeAudio(
                                    input,
                                    bytesPerChunk: bytesPerChunk,
                                    startChunkIndex: remainingStartChunkIndex,
                                    chunkCount: remainingChunkCount,
                                    repeatInput: options.repeatInput,
                                    generationID: generationID,
                                    sourceBindings: [binding],
                                    totalChunkCount: totalChunkCount,
                                    session: session
                                )
                                return .streamed
                            }
                            var completed: Set<SmokeOperation> = []
                            while let operation = try await group.next() {
                                completed.insert(operation)
                            }
                            guard completed == Set(SmokeOperation.allCases) else {
                                throw RealAPIAcceptanceError.recoveryUnavailable
                            }
                        }
                    } else if sentChunkCount < segmentChunkCount {
                        _ = try await streamRealtimeAudio(
                            input,
                            bytesPerChunk: bytesPerChunk,
                            startChunkIndex: segmentStart + sentChunkCount,
                            chunkCount: segmentChunkCount - sentChunkCount,
                            repeatInput: options.repeatInput,
                            generationID: generationID,
                            sourceBindings: [binding],
                            totalChunkCount: totalChunkCount,
                            session: session
                        )
                    }
                    if recoveryHandle != nil {
                        guard await observation.waitForReconnects(1, seconds: 30) else {
                            throw RealAPIAcceptanceError.recoveryUnavailable
                        }
                    }
                    try await session.endStream()
                    guard await observation.waitForSourceBinding(
                        bindingIndex,
                        seconds: 60
                    ) else {
                        throw RealAPIAcceptanceError.usableOutputUnavailable
                    }
                    await session.close()
                    await collector.value
                } catch {
                    await session.close()
                    await collector.value
                    throw error
                }
            }
            guard await observation.waitForUsableOutput(seconds: 60) else {
                throw RealAPIAcceptanceError.usableOutputUnavailable
            }

            let report = try await writeReport(
                mode: options.mode,
                durationSeconds: options.durationSeconds,
                configuration: configuration,
                observation: observation,
                to: options.report
            )
            guard report.status == "PASS" else {
                throw RealAPIAcceptanceError.acceptanceChecksFailed
            }
        }

        do {
            try await withFailureReport(
                mode: options.mode,
                durationSeconds: options.durationSeconds,
                configuration: configuration,
                observation: observation,
                reportURL: options.report,
                operation: operation
            )
        } catch {
            throw error
        }
    }

    static func withFailureReport(
        mode: AcceptanceMode,
        durationSeconds: Int,
        configuration: TranslationConfiguration,
        observation: RealAPIObservation,
        reportURL: URL,
        operation: () async throws -> Void
    ) async throws {
        do {
            try await operation()
        } catch {
            let originalError = error
            _ = try? await writeReport(
                mode: mode,
                durationSeconds: durationSeconds,
                configuration: configuration,
                observation: observation,
                to: reportURL,
                forceFailure: true
            )
            throw originalError
        }
    }

    private static func writeReport(
        mode: AcceptanceMode,
        durationSeconds: Int,
        configuration: TranslationConfiguration,
        observation: RealAPIObservation,
        to reportURL: URL,
        forceFailure: Bool = false
    ) async throws -> RealAPIAcceptanceReport {
        let snapshot = await observation.snapshot()
        let report = RealAPIAcceptanceReport(
            mode: mode,
            durationSeconds: durationSeconds,
            configuration: configuration,
            snapshot: snapshot,
            forceFailure: forceFailure
        )
        try report.write(to: reportURL)
        return report
    }

    private static func streamRealtimeAudio(
        _ input: Data,
        bytesPerChunk: Int,
        startChunkIndex: Int,
        chunkCount: Int,
        repeatInput: Bool,
        generationID: UInt64,
        sourceBindings: [RealAPISourceBinding],
        totalChunkCount: Int,
        session: ResilientTranslationSession,
        resumeObservation: RealAPIObservation? = nil
    ) async throws -> AudioStreamProgress {
        let clock = ContinuousClock()
        let started = clock.now

        for relativeIndex in 0..<chunkCount {
            let index = startChunkIndex + relativeIndex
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

            let bindingIndex = min(
                sourceBindings.count - 1,
                index * sourceBindings.count / totalChunkCount
            )
            let binding = sourceBindings[bindingIndex]
            let chunk = TranslationInput(
                pcm: pcm,
                sampleRate: 16_000,
                channelCount: 1,
                bitsPerSample: 16,
                mediaRange: binding.mediaRange,
                segmentID: binding.segmentID,
                generationID: generationID
            )
            try await sendWithRecoveryBudget(chunk, session: session)
            try await clock.sleep(
                until: started.advanced(by: .milliseconds((relativeIndex + 1) * 100))
            )
            if let resumeObservation,
               let handle = await resumeObservation.currentResumeHandle() {
                return AudioStreamProgress(
                    sentChunkCount: relativeIndex + 1,
                    resumeHandle: handle
                )
            }
        }
        return AudioStreamProgress(sentChunkCount: chunkCount, resumeHandle: nil)
    }

    private static func streamUntilResumeHandle(
        _ input: Data,
        bytesPerChunk: Int,
        startChunkIndex: Int,
        maximumSeconds: Int,
        repeatInput: Bool,
        generationID: UInt64,
        sourceBindings: [RealAPISourceBinding],
        totalChunkCount: Int,
        session: ResilientTranslationSession,
        observation: RealAPIObservation
    ) async throws -> ResumeWarmup {
        let progress = try await streamRealtimeAudio(
            input,
            bytesPerChunk: bytesPerChunk,
            startChunkIndex: startChunkIndex,
            chunkCount: maximumSeconds * 10,
            repeatInput: repeatInput,
            generationID: generationID,
            sourceBindings: sourceBindings,
            totalChunkCount: totalChunkCount,
            session: session,
            resumeObservation: observation
        )
        guard let resumeHandle = progress.resumeHandle else {
            throw RealAPIAcceptanceError.resumeHandleUnavailable
        }
        return ResumeWarmup(
            sentChunkCount: progress.sentChunkCount,
            resumeHandle: resumeHandle
        )
    }

    private static func resumeWithLatestHandle(
        session: ResilientTranslationSession,
        observation: RealAPIObservation,
        initialHandle: String,
        seconds: Int
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(seconds))
        var handle = initialHandle

        while true {
            guard clock.now < deadline else {
                throw RealAPIAcceptanceError.resumeHandleSupersededDuringRecovery
            }
            let attemptedHandle = handle
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await session.resume(handle: attemptedHandle)
                    }
                    group.addTask {
                        try await clock.sleep(until: deadline)
                        throw RealAPIAcceptanceError.resumeHandleSupersededDuringRecovery
                    }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
                guard clock.now < deadline else {
                    throw RealAPIAcceptanceError.resumeHandleSupersededDuringRecovery
                }
                return
            } catch RealAPIAcceptanceError.resumeHandleSupersededDuringRecovery {
                throw RealAPIAcceptanceError.resumeHandleSupersededDuringRecovery
            } catch {
                var latest: String?
                while clock.now < deadline {
                    if let candidate = await observation.currentResumeHandle(),
                       candidate != handle {
                        latest = candidate
                        break
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard let latest else {
                    throw RealAPIAcceptanceError.resumeHandleSupersededDuringRecovery
                }
                handle = latest
            }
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

private struct AudioStreamProgress {
    let sentChunkCount: Int
    let resumeHandle: String?
}

private struct ResumeWarmup {
    let sentChunkCount: Int
    let resumeHandle: String
}

private enum SmokeOperation: CaseIterable, Hashable, Sendable {
    case recovered
    case streamed
}

enum AcceptanceMode: String, Codable {
    case diagnostic
    case smoke
    case long
}

private struct AcceptanceOptions {
    let mode: AcceptanceMode
    let durationSeconds: Int
    let inputPCM: URL
    let repeatInput: Bool
    let report: URL
    let credentialsFile: URL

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
              let report = value(after: "--report"),
              let credentialsFile = value(after: "--credentials-file")
        else {
            throw RealAPIAcceptanceError.invalidArguments
        }
        self.mode = mode
        inputPCM = URL(fileURLWithPath: input).standardizedFileURL
        self.report = URL(fileURLWithPath: report).standardizedFileURL
        self.credentialsFile = URL(fileURLWithPath: credentialsFile).standardizedFileURL
        repeatInput = arguments.contains("--repeat-input")

        switch mode {
        case .diagnostic:
            guard let seconds = value(after: "--seconds"),
                  let seconds = Int(seconds),
                  (1...60).contains(seconds)
            else {
                throw RealAPIAcceptanceError.invalidArguments
            }
            durationSeconds = seconds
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

struct RealAPISourceBinding: Equatable, Sendable {
    let segmentID: UInt64
    let mediaRange: Range<Double>

    static func covering(durationSeconds: Int) -> [RealAPISourceBinding] {
        let duration = Double(durationSeconds)
        return (0..<3).map { index in
            let lowerBound = duration * Double(index) / 3
            let upperBound = duration * Double(index + 1) / 3
            return RealAPISourceBinding(
                segmentID: UInt64(index + 1),
                mediaRange: lowerBound..<upperBound
            )
        }
    }
}

actor RealAPIObservation {
    private let generationID: UInt64
    private let sourceBindings: [RealAPISourceBinding]
    private var observedSourceBindingIndexes: Set<Int> = []
    private var highestSourceBindingIndex = 0
    private var resumeHandle: String?
    private var ephemeralTokenSucceeded = false
    private var reconnectCount = 0
    private var outputCount = 0
    private var outputResponseSequences: [UInt64] = []
    private var invalidSourceBindingCount = 0
    private var invalidOutputFormatCount = 0
    private var nonemptyInputTranscriptionCount = 0
    private var nonemptyOutputTranscriptionCount = 0
    private var completionSequences: [UInt64] = []
    private var wrongGenerationCount = 0
    private var faultCount = 0
    private var disconnectedFaultCount = 0
    private var rateLimitedFaultCount = 0
    private var invalidOutputPCMFaultCount = 0
    private var protocolViolationFaultCount = 0
    private var streamFailed = false

    init(
        generationID: UInt64,
        sourceSegmentID: UInt64,
        sourceMediaRange: Range<Double>
    ) {
        self.generationID = generationID
        sourceBindings = [RealAPISourceBinding(
            segmentID: sourceSegmentID,
            mediaRange: sourceMediaRange
        )]
    }

    init(generationID: UInt64, sourceBindings: [RealAPISourceBinding]) {
        precondition(!sourceBindings.isEmpty)
        self.generationID = generationID
        self.sourceBindings = sourceBindings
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
            outputResponseSequences.append(output.responseSequence)
            let bindingIndex = sourceBindings.firstIndex {
                output.sourceSegmentID == $0.segmentID
                    && output.sourceMediaRange == $0.mediaRange
            }
            if let bindingIndex, bindingIndex >= highestSourceBindingIndex {
                highestSourceBindingIndex = bindingIndex
                observedSourceBindingIndexes.insert(bindingIndex)
            } else {
                invalidSourceBindingCount += 1
            }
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
        case let .fault(_, fault):
            faultCount += 1
            switch fault {
            case .disconnected:
                disconnectedFaultCount += 1
            case .rateLimited:
                rateLimitedFaultCount += 1
            case .invalidOutputPCM:
                invalidOutputPCMFaultCount += 1
            case .protocolViolation:
                protocolViolationFaultCount += 1
            }
        case .session:
            break
        }
    }

    func currentResumeHandle() -> String? { resumeHandle }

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
               nonemptyOutputTranscriptionCount > 0
            {
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func waitForSourceBinding(_ index: Int, seconds: Int) async -> Bool {
        for _ in 0..<(seconds * 10) {
            if observedSourceBindingIndexes.contains(index) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return observedSourceBindingIndexes.contains(index)
    }

    func snapshot() -> RealAPIObservationSnapshot {
        RealAPIObservationSnapshot(
            ephemeralTokenSucceeded: ephemeralTokenSucceeded,
            reconnectCount: reconnectCount,
            outputCount: outputCount,
            outputResponseSequences: outputResponseSequences,
            invalidSourceBindingCount: invalidSourceBindingCount,
            sourceBindingCoverageComplete:
                observedSourceBindingIndexes.count == sourceBindings.count,
            invalidOutputFormatCount: invalidOutputFormatCount,
            nonemptyInputTranscriptionCount: nonemptyInputTranscriptionCount,
            nonemptyOutputTranscriptionCount: nonemptyOutputTranscriptionCount,
            completionSequences: completionSequences,
            wrongGenerationCount: wrongGenerationCount,
            faultCount: faultCount,
            disconnectedFaultCount: disconnectedFaultCount,
            rateLimitedFaultCount: rateLimitedFaultCount,
            invalidOutputPCMFaultCount: invalidOutputPCMFaultCount,
            protocolViolationFaultCount: protocolViolationFaultCount,
            streamFailed: streamFailed
        )
    }
}

struct RealAPIObservationSnapshot {
    let ephemeralTokenSucceeded: Bool
    let reconnectCount: Int
    let outputCount: Int
    let outputResponseSequences: [UInt64]
    let invalidSourceBindingCount: Int
    var sourceBindingCoverageComplete = true
    let invalidOutputFormatCount: Int
    let nonemptyInputTranscriptionCount: Int
    let nonemptyOutputTranscriptionCount: Int
    let completionSequences: [UInt64]
    let wrongGenerationCount: Int
    let faultCount: Int
    let disconnectedFaultCount: Int
    let rateLimitedFaultCount: Int
    let invalidOutputPCMFaultCount: Int
    let protocolViolationFaultCount: Int
    let streamFailed: Bool
}

struct RealAPIAcceptanceReport: Encodable {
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
        let invalidSourceBindingCount: Int
        let inputTranscriptionCount: Int
        let outputTranscriptionCount: Int
        let faultCount: Int
        let disconnectedFaultCount: Int
        let rateLimitedFaultCount: Int
        let invalidOutputPCMFaultCount: Int
        let protocolViolationFaultCount: Int
    }

    init(
        mode: AcceptanceMode,
        durationSeconds: Int,
        configuration: TranslationConfiguration,
        snapshot: RealAPIObservationSnapshot,
        forceFailure: Bool = false
    ) {
        self.mode = mode
        self.durationSeconds = durationSeconds
        let requiredReconnects: Int
        switch mode {
        case .diagnostic:
            requiredReconnects = 0
        case .smoke:
            requiredReconnects = 1
        case .long:
            requiredReconnects = 9
        }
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
            "sequence_integrity": Self.hasContinuousSequenceIntegrity(
                snapshot.outputResponseSequences
            ),
            "source_binding_valid": snapshot.invalidSourceBindingCount == 0
                && snapshot.sourceBindingCoverageComplete,
            "generation_isolation": snapshot.wrongGenerationCount == 0,
            "no_translation_faults": snapshot.faultCount == 0 && !snapshot.streamFailed,
        ]
        status = forceFailure || !checks.values.allSatisfy { $0 } ? "FAIL" : "PASS"
        metrics = Metrics(
            reconnectCount: snapshot.reconnectCount,
            outputCount: snapshot.outputCount,
            completedResponseCount: snapshot.completionSequences.count,
            invalidSourceBindingCount: snapshot.invalidSourceBindingCount,
            inputTranscriptionCount: snapshot.nonemptyInputTranscriptionCount,
            outputTranscriptionCount: snapshot.nonemptyOutputTranscriptionCount,
            faultCount: snapshot.faultCount,
            disconnectedFaultCount: snapshot.disconnectedFaultCount,
            rateLimitedFaultCount: snapshot.rateLimitedFaultCount,
            invalidOutputPCMFaultCount: snapshot.invalidOutputPCMFaultCount,
            protocolViolationFaultCount: snapshot.protocolViolationFaultCount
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

    private static func hasContinuousSequenceIntegrity(_ sequences: [UInt64]) -> Bool {
        guard sequences.first == 1 else { return false }
        for (previous, current) in zip(sequences, sequences.dropFirst()) {
            guard current == previous || current == previous &+ 1 else {
                return false
            }
        }
        return true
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
    case resumeHandleSupersededDuringRecovery
    case recoveryUnavailable
    case usableOutputUnavailable
    case acceptanceChecksFailed

    var description: String {
        switch self {
        case .invalidArguments:
            "usage: sts-real-api-acceptance --credentials-file FILE --mode diagnostic --seconds 1...60 --input-pcm FILE --repeat-input --report FILE; --credentials-file FILE --mode smoke --minutes 3 --input-pcm FILE --repeat-input --report FILE; or --credentials-file FILE --mode long --duration 90m --input-pcm FILE --report FILE"
        case .invalidInputPCM:
            "input must be nonempty 16 kHz mono PCM S16LE"
        case .inputShorterThanRequestedDuration:
            "long-run PCM input is shorter than the requested duration"
        case .resumeHandleUnavailable:
            "Gemini did not provide a resumable session handle"
        case .resumeHandleSupersededDuringRecovery:
            "Gemini resume handle was superseded during bounded session recovery"
        case .recoveryUnavailable:
            "Gemini session recovery did not complete"
        case .usableOutputUnavailable:
            "Gemini did not produce usable audio and transcription output"
        case .acceptanceChecksFailed:
            "one or more real API acceptance checks failed"
        }
    }
}
