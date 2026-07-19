import Foundation
import STSSecurity

public actor GeminiLiveEngine: TranslationEngine {
    public static let model = "models/gemini-3.5-live-translate-preview"
    public static let inputMIMEType = "audio/pcm;rate=16000"
    public static let outputMIMEType = "audio/pcm;rate=24000"
    public static let productionEndpoint = URL(
        string: "wss://generativelanguage.googleapis.com/ws/"
            + "google.ai.generativelanguage.v1alpha.GenerativeService."
            + "BidiGenerateContentConstrained"
    )!

    private nonisolated let eventStream: AsyncThrowingStream<TranslationEvent, Error>
    private let continuation: AsyncThrowingStream<TranslationEvent, Error>.Continuation
    private let endpoint: URL
    private let tokens: EphemeralTokenBroker

    private var configuration: TranslationConfiguration?
    private var session: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var connectionEpoch: UInt64 = 0
    private var pendingBindings: [SourceBinding] = []
    private var activeTurn: ActiveTurn?
    private var completedSegmentIDs: Set<UInt64> = []
    private var segmentChunkCounts: [UInt64: Int] = [:]
    private var responseSequence: UInt64 = 0

    public init(
        endpoint: URL = GeminiLiveEngine.productionEndpoint,
        tokens: EphemeralTokenBroker = EphemeralTokenBroker()
    ) {
        self.endpoint = endpoint
        self.tokens = tokens
        let pair = AsyncThrowingStream.makeStream(of: TranslationEvent.self)
        eventStream = pair.stream
        continuation = pair.continuation
    }

    deinit {
        receiveTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        continuation.finish()
    }

    public nonisolated func events() -> AsyncThrowingStream<TranslationEvent, Error> {
        eventStream
    }

    public func open(_ configuration: TranslationConfiguration) async throws {
        guard
            configuration.sourceLanguageCode == "ja",
            configuration.targetLanguageCode == "zh-Hans"
        else {
            throw TranslationEngineError.invalidConfiguration
        }

        self.configuration = configuration
        try await connect(
            resumptionHandle: nil,
            resetSessionState: true
        )
    }

    public func sendAudio(_ chunk: TranslationInput) async throws {
        guard let configuration, let webSocketTask else {
            throw TranslationEngineError.notOpen
        }
        guard chunk.generationID == configuration.generationID else {
            throw TranslationEngineError.generationMismatch
        }
        guard
            chunk.sampleRate == 16_000,
            chunk.channelCount == 1,
            chunk.bitsPerSample == 16,
            chunk.pcm.count == 3_200,
            chunk.pcm.count.isMultiple(of: MemoryLayout<Int16>.size),
            chunk.mediaRange.lowerBound.isFinite,
            chunk.mediaRange.upperBound.isFinite,
            chunk.mediaRange.lowerBound < chunk.mediaRange.upperBound
        else {
            throw TranslationEngineError.invalidInputPCM
        }

        let epoch = connectionEpoch
        let payload = try GeminiMessageCodec.audio(chunk.pcm)
        let binding = SourceBinding(
            segmentID: chunk.segmentID,
            generationID: chunk.generationID,
            mediaRange: chunk.mediaRange
        )
        let inserted = try register(binding)
        segmentChunkCounts[chunk.segmentID, default: 0] += 1
        do {
            try await webSocketTask.send(.data(payload))
        } catch {
            guard epoch == connectionEpoch, self.webSocketTask === webSocketTask else {
                throw error
            }
            let remaining = max(0, segmentChunkCounts[chunk.segmentID, default: 1] - 1)
            segmentChunkCounts[chunk.segmentID] = remaining
            if inserted, remaining == 0,
               let index = pendingBindings.firstIndex(where: { $0.segmentID == chunk.segmentID }) {
                pendingBindings.remove(at: index)
                segmentChunkCounts.removeValue(forKey: chunk.segmentID)
            }
            throw error
        }
    }

    public func endStream() async throws {
        guard let webSocketTask else { throw TranslationEngineError.notOpen }
        try await webSocketTask.send(.data(try GeminiMessageCodec.endStream()))
    }

    public func resume(handle: String) async throws {
        guard configuration != nil else { throw TranslationEngineError.notOpen }
        try await connect(
            resumptionHandle: handle,
            resetSessionState: false
        )
    }

    public func close() async {
        connectionEpoch &+= 1
        closeConnection()
        configuration = nil
        continuation.finish()
    }

    private func connect(
        resumptionHandle: String?,
        resetSessionState: Bool
    ) async throws {
        closeConnection(discardSessionState: resetSessionState)
        connectionEpoch &+= 1
        let epoch = connectionEpoch
        if resetSessionState {
            responseSequence = 0
        }

        let token = try await tokens.issue()
        guard epoch == connectionEpoch else {
            throw TranslationEngineError.setupRejected
        }
        var request = URLRequest(url: endpoint)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        token.value.withUTF8String {
            request.setValue("Token \($0)", forHTTPHeaderField: "Authorization")
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        let task = session.webSocketTask(with: request)
        self.session = session
        webSocketTask = task
        task.resume()

        do {
            try await task.send(.data(try GeminiMessageCodec.setup(handle: resumptionHandle)))
            try await waitForSetupComplete(task: task, epoch: epoch)
        } catch {
            if epoch == connectionEpoch {
                closeConnection(discardSessionState: false)
            }
            throw error
        }

        guard epoch == connectionEpoch else { return }
        continuation.yield(.session(.setupComplete))
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task, epoch: epoch)
        }
    }

    private func waitForSetupComplete(
        task: URLSessionWebSocketTask,
        epoch: UInt64
    ) async throws {
        while epoch == connectionEpoch {
            let data = try await data(from: task.receive())
            let message = try GeminiMessageCodec.decodeServer(data)
            if message.error != nil {
                throw TranslationEngineError.setupRejected
            }
            if let update = message.sessionResumptionUpdate,
               update.resumable,
               !update.newHandle.isEmpty {
                continuation.yield(.session(.resumableHandle(update.newHandle)))
            }
            if message.setupComplete != nil {
                return
            }
        }
        throw TranslationEngineError.setupRejected
    }

    private func receiveLoop(task: URLSessionWebSocketTask, epoch: UInt64) async {
        do {
            while !Task.isCancelled {
                let data = try await data(from: task.receive())
                guard epoch == connectionEpoch else { return }
                do {
                    try handleServerMessage(data, epoch: epoch)
                } catch {
                    continuation.yield(.fault(.protocolViolation))
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard epoch == connectionEpoch, webSocketTask === task else { return }
            continuation.yield(.fault(.disconnected))
        }
    }

    private func handleServerMessage(_ data: Data, epoch: UInt64) throws {
        guard epoch == connectionEpoch else { return }
        let message = try GeminiMessageCodec.decodeServer(data)

        if let error = message.error {
            continuation.yield(.fault(error.code == 429 ? .rateLimited : .protocolViolation))
        }
        if message.goAway != nil {
            continuation.yield(.session(.goAway(
                timeLeft: duration(from: message.goAway?.timeLeft)
            )))
        }
        if let update = message.sessionResumptionUpdate,
           update.resumable,
           !update.newHandle.isEmpty {
            continuation.yield(.session(.resumableHandle(update.newHandle)))
        }
        if message.setupComplete != nil {
            continuation.yield(.session(.setupComplete))
        }
        if let content = message.serverContent {
            handleServerContent(content)
        }
    }

    private func handleServerContent(_ content: GeminiServerContent) {
        var turn: ActiveTurn
        if let activeTurn {
            turn = activeTurn
        } else {
            guard !pendingBindings.isEmpty else {
                continuation.yield(.fault(.protocolViolation))
                return
            }
            let binding = pendingBindings.removeFirst()
            responseSequence &+= 1
            turn = ActiveTurn(
                binding: binding,
                responseSequence: responseSequence,
                inputTranscription: .unavailable,
                outputTranscription: .unavailable
            )
        }

        var pcm = Data()
        for part in content.modelTurn?.parts ?? [] {
            guard let inlineData = part.inlineData else { continue }
            guard
                inlineData.mimeType == Self.outputMIMEType,
                let decoded = Data(base64Encoded: inlineData.data)
            else {
                continuation.yield(.fault(.protocolViolation))
                return
            }
            pcm.append(decoded)
        }
        guard pcm.count.isMultiple(of: MemoryLayout<Int16>.size) else {
            continuation.yield(.fault(.invalidOutputPCM(byteCount: pcm.count)))
            finishTurnIfNeeded(&turn, content: content)
            return
        }

        if let transcription = content.inputTranscription {
            turn.inputTranscription = .partial(transcription.text)
        }
        if let transcription = content.outputTranscription {
            turn.outputTranscription = .partial(transcription.text)
        }
        let generationComplete = content.generationComplete ?? false
        let turnComplete = content.turnComplete ?? false
        if generationComplete || turnComplete {
            turn.inputTranscription = finalized(turn.inputTranscription)
            turn.outputTranscription = finalized(turn.outputTranscription)
        }

        continuation.yield(.output(TranslationOutput(
            generationID: turn.binding.generationID,
            sourceSegmentID: turn.binding.segmentID,
            sourceMediaRange: turn.binding.mediaRange,
            responseSequence: turn.responseSequence,
            pcm: pcm,
            inputTranscription: turn.inputTranscription,
            outputTranscription: turn.outputTranscription
        )))
        finishTurnIfNeeded(&turn, content: content)
    }

    private func register(_ binding: SourceBinding) throws -> Bool {
        if completedSegmentIDs.contains(binding.segmentID) {
            throw TranslationEngineError.segmentContractViolation
        }
        if let existing = pendingBindings.first(where: { $0.segmentID == binding.segmentID })
            ?? (activeTurn?.binding.segmentID == binding.segmentID ? activeTurn?.binding : nil) {
            guard existing == binding else {
                throw TranslationEngineError.segmentContractViolation
            }
            return false
        }
        pendingBindings.append(binding)
        return true
    }

    private func finalized(_ state: TranscriptionState) -> TranscriptionState {
        guard case let .partial(text) = state else { return state }
        return .final(text)
    }

    private func finishTurnIfNeeded(_ turn: inout ActiveTurn, content: GeminiServerContent) {
        if content.turnComplete == true || content.interrupted == true {
            completedSegmentIDs.insert(turn.binding.segmentID)
            segmentChunkCounts.removeValue(forKey: turn.binding.segmentID)
            activeTurn = nil
        } else {
            activeTurn = turn
        }
    }

    private func duration(from value: String?) -> Duration? {
        guard
            let value,
            value.hasSuffix("s"),
            let seconds = Double(value.dropLast()),
            seconds.isFinite,
            seconds >= 0
        else { return nil }
        return .seconds(seconds)
    }

    private func data(
        from message: URLSessionWebSocketTask.Message
    ) throws -> Data {
        switch message {
        case let .data(data):
            data
        case let .string(string):
            Data(string.utf8)
        @unknown default:
            throw TranslationEngineError.setupRejected
        }
    }

    private func closeConnection(discardSessionState: Bool = true) {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        session?.invalidateAndCancel()
        session = nil
        if discardSessionState {
            pendingBindings.removeAll(keepingCapacity: true)
            activeTurn = nil
            completedSegmentIDs.removeAll(keepingCapacity: true)
            segmentChunkCounts.removeAll(keepingCapacity: true)
        }
    }
}

private struct SourceBinding: Equatable, Sendable {
    let segmentID: UInt64
    let generationID: UInt64
    let mediaRange: Range<Double>
}

private struct ActiveTurn: Sendable {
    let binding: SourceBinding
    let responseSequence: UInt64
    var inputTranscription: TranscriptionState
    var outputTranscription: TranscriptionState
}
