import Foundation
import STSSecurity

protocol GeminiLiveTransport: Sendable {
    func connect(request: URLRequest) async throws -> any GeminiLiveConnection
}

protocol GeminiLiveConnection: AnyObject, Sendable {
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func close()
}

public actor GeminiLiveEngine: TranslationEngine {
    fileprivate static let productionEndStreamQuietPeriod: Duration = .milliseconds(750)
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
    private let transport: any GeminiLiveTransport
    private let endStreamQuietPeriod: Duration

    private var configuration: TranslationConfiguration?
    private var connection: (any GeminiLiveConnection)?
    private var receiveTask: Task<Void, Never>?
    private var connectionEpoch: UInt64 = 0
    private var pendingBindings: [SourceBinding] = []
    private var activeTurn: ActiveTurn?
    private var endStreamDrainRequest: EndStreamDrainRequest?
    private var endStreamDrainTask: Task<Void, Never>?
    private var endStreamSendInFlight = false
    private var endStreamSendWaiters: [CheckedContinuation<Void, Never>] = []
    private var nextEndStreamRequestID: UInt64 = 0
    private var completedSegmentIDs: Set<UInt64> = []
    private var segmentChunkCounts: [UInt64: Int] = [:]
    private var responseSequence: UInt64 = 0
    private var emittedEventCount: UInt64 = 0
    private var eventStreamTerminated = false
    private var handoffFrozen = false
    private var handoffWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        endpoint: URL = GeminiLiveEngine.productionEndpoint,
        tokens: EphemeralTokenBroker = EphemeralTokenBroker()
    ) {
        self.endpoint = endpoint
        self.tokens = tokens
        transport = URLSessionGeminiLiveTransport()
        endStreamQuietPeriod = Self.productionEndStreamQuietPeriod
        let pair = AsyncThrowingStream.makeStream(of: TranslationEvent.self)
        eventStream = pair.stream
        continuation = pair.continuation
    }

    init(
        endpoint: URL,
        tokens: EphemeralTokenBroker,
        transport: any GeminiLiveTransport,
        endStreamQuietPeriod: Duration = GeminiLiveEngine.productionEndStreamQuietPeriod
    ) {
        self.endpoint = endpoint
        self.tokens = tokens
        self.transport = transport
        self.endStreamQuietPeriod = endStreamQuietPeriod
        let pair = AsyncThrowingStream.makeStream(of: TranslationEvent.self)
        eventStream = pair.stream
        continuation = pair.continuation
    }

    deinit {
        receiveTask?.cancel()
        endStreamDrainTask?.cancel()
        connection?.close()
        eventStreamTerminated = true
        continuation.finish()
    }

    public nonisolated func events() -> AsyncThrowingStream<TranslationEvent, Error> {
        eventStream
    }

    public func open(_ configuration: TranslationConfiguration) async throws {
        try await openConfigured(
            configuration,
            resumeHandle: nil,
            startReceiving: true
        )
    }

    func openConfigured(
        _ configuration: TranslationConfiguration,
        resumeHandle: String?,
        startReceiving: Bool
    ) async throws {
        guard
            configuration.sourceLanguageCode == "ja",
            configuration.targetLanguageCode == "zh-Hans",
            resumeHandle?.isEmpty != true
        else {
            throw TranslationEngineError.invalidConfiguration
        }

        self.configuration = configuration
        try await connect(
            generationID: configuration.generationID,
            resumptionHandle: resumeHandle,
            resetSessionState: true,
            startReceiving: startReceiving
        )
    }

    fileprivate func prepareForPromotion(
        afterResponseSequence sequence: UInt64,
        restoring checkpoint: GeminiSessionCheckpoint?
    ) {
        if let checkpoint {
            pendingBindings = checkpoint.pendingBindings
            activeTurn = checkpoint.activeTurn
            endStreamDrainRequest = checkpoint.endStreamDrainRequest.map {
                EndStreamDrainRequest(
                    id: $0.id,
                    segmentID: $0.segmentID,
                    epoch: connectionEpoch,
                    sent: $0.sent
                )
            }
            nextEndStreamRequestID = max(
                nextEndStreamRequestID,
                checkpoint.nextEndStreamRequestID
            )
            completedSegmentIDs = checkpoint.completedSegmentIDs
            segmentChunkCounts = checkpoint.segmentChunkCounts
            responseSequence = max(checkpoint.responseSequence, sequence)
            emittedEventCount = checkpoint.emittedEventCount &+ emittedEventCount
        } else {
            responseSequence = max(responseSequence, sequence)
        }
        startReceivingAfterCandidateSetup()
        scheduleEndStreamDrainIfNeeded()
    }

    fileprivate func freezeForHandoff() async -> GeminiSessionCheckpoint {
        while endStreamSendInFlight {
            await withCheckedContinuation { endStreamSendWaiters.append($0) }
        }
        handoffFrozen = true
        endStreamDrainTask?.cancel()
        endStreamDrainTask = nil
        return GeminiSessionCheckpoint(
            pendingBindings: pendingBindings,
            activeTurn: activeTurn,
            endStreamDrainRequest: endStreamDrainRequest,
            nextEndStreamRequestID: nextEndStreamRequestID,
            completedSegmentIDs: completedSegmentIDs,
            segmentChunkCounts: segmentChunkCounts,
            responseSequence: responseSequence,
            emittedEventCount: emittedEventCount
        )
    }

    fileprivate func resumeAfterCancelledHandoff() {
        handoffFrozen = false
        resumeHandoffWaiters()
        scheduleEndStreamDrainIfNeeded()
    }

    func currentActivitySnapshot() -> TranslationEngineCandidateActivitySnapshot {
        TranslationEngineCandidateActivitySnapshot(
            emittedEventCount: emittedEventCount,
            streamTerminated: eventStreamTerminated
        )
    }

    public func sendAudio(_ chunk: TranslationInput) async throws {
        guard let configuration, let connection else {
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
            try await connection.send(payload)
        } catch {
            guard isCurrent(connection, epoch: epoch) else {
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
        guard let connection else { throw TranslationEngineError.notOpen }
        guard !endStreamSendInFlight, endStreamDrainRequest == nil else {
            throw TranslationEngineError.segmentContractViolation
        }
        let epoch = connectionEpoch
        nextEndStreamRequestID &+= 1
        let requestID = nextEndStreamRequestID
        if let segmentID = activeTurn?.binding.segmentID
            ?? pendingBindings.first?.segmentID {
            endStreamDrainRequest = EndStreamDrainRequest(
                id: requestID,
                segmentID: segmentID,
                epoch: epoch,
                sent: false
            )
        }
        endStreamSendInFlight = true
        do {
            try await connection.send(try GeminiMessageCodec.endStream())
            guard isCurrent(connection, epoch: epoch) else {
                throw TranslationEngineError.setupRejected
            }
            if var request = endStreamDrainRequest, request.id == requestID {
                request.sent = true
                endStreamDrainRequest = request
                scheduleEndStreamDrainIfNeeded()
            }
            finishEndStreamSend()
        } catch {
            if endStreamDrainRequest?.id == requestID {
                clearEndStreamDrainRequest()
            }
            finishEndStreamSend()
            throw error
        }
    }

    public func resume(handle: String) async throws {
        guard let configuration else { throw TranslationEngineError.notOpen }
        try await connect(
            generationID: configuration.generationID,
            resumptionHandle: handle,
            resetSessionState: false,
            startReceiving: true
        )
    }

    public func close() async {
        if let configuration {
            emit(.session(
                generationID: configuration.generationID,
                .closed
            ))
        }
        connectionEpoch &+= 1
        closeConnection()
        configuration = nil
        eventStreamTerminated = true
        continuation.finish()
    }

    private func connect(
        generationID: UInt64,
        resumptionHandle: String?,
        resetSessionState: Bool,
        startReceiving: Bool
    ) async throws {
        closeConnection(discardSessionState: resetSessionState)
        connectionEpoch &+= 1
        let epoch = connectionEpoch
        if resetSessionState {
            responseSequence = 0
            emittedEventCount = 0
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

        let candidate = try await transport.connect(request: request)
        guard epoch == connectionEpoch else {
            candidate.close()
            throw TranslationEngineError.setupRejected
        }
        connection = candidate

        do {
            try await withTaskCancellationHandler {
                try await candidate.send(try GeminiMessageCodec.setup(handle: resumptionHandle))
                guard isCurrent(candidate, epoch: epoch) else {
                    throw TranslationEngineError.setupRejected
                }
                try await waitForSetupComplete(
                    connection: candidate,
                    epoch: epoch,
                    generationID: generationID
                )
            } onCancel: {
                candidate.close()
            }
        } catch {
            if epoch == connectionEpoch {
                if Task.isCancelled {
                    connection = nil
                } else {
                    closeConnection(discardSessionState: false)
                }
            }
            throw error
        }

        guard isCurrent(candidate, epoch: epoch) else {
            throw TranslationEngineError.setupRejected
        }
        if !resetSessionState, var request = endStreamDrainRequest {
            request.epoch = epoch
            endStreamDrainRequest = request
        }
        emit(.session(generationID: generationID, .setupComplete))
        if startReceiving {
            startReceiveLoop(
                connection: candidate,
                epoch: epoch,
                generationID: generationID
            )
            scheduleEndStreamDrainIfNeeded()
        }
    }

    private func startReceivingAfterCandidateSetup() {
        guard
            receiveTask == nil,
            let connection,
            let configuration
        else { return }
        startReceiveLoop(
            connection: connection,
            epoch: connectionEpoch,
            generationID: configuration.generationID
        )
    }

    private func startReceiveLoop(
        connection: any GeminiLiveConnection,
        epoch: UInt64,
        generationID: UInt64
    ) {
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(
                connection: connection,
                epoch: epoch,
                generationID: generationID
            )
        }
    }

    private func waitForSetupComplete(
        connection: any GeminiLiveConnection,
        epoch: UInt64,
        generationID: UInt64
    ) async throws {
        while isCurrent(connection, epoch: epoch) {
            let data = try await connection.receive()
            guard isCurrent(connection, epoch: epoch) else {
                throw TranslationEngineError.setupRejected
            }
            let message = try GeminiMessageCodec.decodeServer(data)
            if message.error != nil {
                throw TranslationEngineError.setupRejected
            }
            if let update = message.sessionResumptionUpdate,
               update.resumable,
               !update.newHandle.isEmpty {
                guard isCurrent(connection, epoch: epoch) else {
                    throw TranslationEngineError.setupRejected
                }
                emit(.session(
                    generationID: generationID,
                    .resumableHandle(update.newHandle)
                ))
            }
            if message.setupComplete != nil {
                guard isCurrent(connection, epoch: epoch) else {
                    throw TranslationEngineError.setupRejected
                }
                return
            }
        }
        throw TranslationEngineError.setupRejected
    }

    private func receiveLoop(
        connection: any GeminiLiveConnection,
        epoch: UInt64,
        generationID: UInt64
    ) async {
        do {
            while !Task.isCancelled {
                let data = try await connection.receive()
                await waitWhileHandoffFrozen()
                guard isCurrent(connection, epoch: epoch) else { return }
                do {
                    try handleServerMessage(
                        data,
                        epoch: epoch,
                        generationID: generationID
                    )
                } catch {
                    emit(.fault(
                        generationID: generationID,
                        .protocolViolation
                    ))
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(connection, epoch: epoch) else { return }
            emit(.fault(generationID: generationID, .disconnected))
        }
    }

    private func handleServerMessage(
        _ data: Data,
        epoch: UInt64,
        generationID: UInt64
    ) throws {
        guard epoch == connectionEpoch else { return }
        let message = try GeminiMessageCodec.decodeServer(data)

        if let error = message.error {
            emit(.fault(
                generationID: generationID,
                error.code == 429 ? .rateLimited : .protocolViolation
            ))
        }
        if message.goAway != nil {
            emit(.session(
                generationID: generationID,
                .goAway(timeLeft: duration(from: message.goAway?.timeLeft))
            ))
        }
        if let update = message.sessionResumptionUpdate,
           update.resumable,
           !update.newHandle.isEmpty {
            emit(.session(
                generationID: generationID,
                .resumableHandle(update.newHandle)
            ))
        }
        if message.setupComplete != nil {
            emit(.session(generationID: generationID, .setupComplete))
        }
        if let content = message.serverContent {
            handleServerContent(content, generationID: generationID)
        }
    }

    private func emit(_ event: TranslationEvent) {
        emittedEventCount &+= 1
        continuation.yield(event)
    }

    private func handleServerContent(
        _ content: GeminiServerContent,
        generationID: UInt64
    ) {
        let turnComplete = content.turnComplete ?? false
        let interrupted = content.interrupted ?? false

        var pcm = Data()
        for part in content.modelTurn?.parts ?? [] {
            guard let inlineData = part.inlineData else { continue }
            guard
                inlineData.mimeType == Self.outputMIMEType,
                let decoded = Data(base64Encoded: inlineData.data)
            else {
                emit(.fault(
                    generationID: generationID,
                    .protocolViolation
                ))
                return
            }
            pcm.append(decoded)
        }
        guard pcm.count.isMultiple(of: MemoryLayout<Int16>.size) else {
            emit(.fault(
                generationID: generationID,
                .invalidOutputPCM(byteCount: pcm.count)
            ))
            return
        }

        var turn: ActiveTurn
        if let activeTurn {
            turn = activeTurn
        } else {
            guard !pendingBindings.isEmpty else {
                emit(.fault(
                    generationID: generationID,
                    .protocolViolation
                ))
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

        if let transcription = content.inputTranscription {
            turn.inputTranscription = merging(
                turn.inputTranscription,
                fragment: transcription.text
            )
        }
        if let transcription = content.outputTranscription {
            turn.outputTranscription = merging(
                turn.outputTranscription,
                fragment: transcription.text
            )
        }
        let inputTranscriptionBeforeCompletion = turn.inputTranscription
        let outputTranscriptionBeforeCompletion = turn.outputTranscription
        let responseComplete = turnComplete || interrupted
        if responseComplete {
            turn.inputTranscription = finalized(turn.inputTranscription)
            turn.outputTranscription = finalized(turn.outputTranscription)
        }
        let finalizedExistingTranscription =
            turn.inputTranscription != inputTranscriptionBeforeCompletion
            || turn.outputTranscription != outputTranscriptionBeforeCompletion

        if content.modelTurn != nil
            || content.inputTranscription != nil
            || content.outputTranscription != nil
            || finalizedExistingTranscription
        {
            emit(.output(TranslationOutput(
                generationID: turn.binding.generationID,
                sourceSegmentID: turn.binding.segmentID,
                sourceMediaRange: turn.binding.mediaRange,
                responseSequence: turn.responseSequence,
                pcm: pcm,
                inputTranscription: turn.inputTranscription,
                outputTranscription: turn.outputTranscription
            )))
        }
        if responseComplete {
            emit(.responseCompleted(
                generationID: turn.binding.generationID,
                responseSequence: turn.responseSequence,
                reason: interrupted ? .interrupted : .normal
            ))
        }
        finishTurnIfNeeded(&turn, responseComplete: responseComplete)
        scheduleEndStreamDrainIfNeeded()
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

    private func merging(
        _ state: TranscriptionState,
        fragment: String
    ) -> TranscriptionState {
        let existing: String
        let isFinal: Bool
        switch state {
        case .unavailable:
            existing = ""
            isFinal = false
        case let .partial(text):
            existing = text
            isFinal = false
        case let .final(text):
            existing = text
            isFinal = true
        }

        let text = mergeTranscriptionText(existing: existing, fragment: fragment)
        return isFinal ? .final(text) : .partial(text)
    }

    private func mergeTranscriptionText(existing: String, fragment: String) -> String {
        guard !existing.isEmpty else { return fragment }
        guard !fragment.isEmpty else { return existing }
        if fragment.hasPrefix(existing) { return fragment }
        if existing.hasPrefix(fragment) || existing.hasSuffix(fragment) { return existing }

        let existingCharacters = Array(existing)
        let fragmentCharacters = Array(fragment)
        let maximumOverlap = min(existingCharacters.count, fragmentCharacters.count)
        for overlap in stride(from: maximumOverlap, through: 1, by: -1) {
            if existingCharacters.suffix(overlap) == fragmentCharacters.prefix(overlap) {
                return existing + String(fragmentCharacters.dropFirst(overlap))
            }
        }
        return existing + fragment
    }

    private func finishTurnIfNeeded(
        _ turn: inout ActiveTurn,
        responseComplete: Bool
    ) {
        if responseComplete {
            completedSegmentIDs.insert(turn.binding.segmentID)
            segmentChunkCounts.removeValue(forKey: turn.binding.segmentID)
            activeTurn = nil
            if endStreamDrainRequest?.segmentID == turn.binding.segmentID {
                clearEndStreamDrainRequest()
            }
        } else {
            activeTurn = turn
        }
    }

    private func scheduleEndStreamDrainIfNeeded() {
        guard
            !handoffFrozen,
            let request = endStreamDrainRequest,
            request.sent,
            request.epoch == connectionEpoch,
            activeTurn?.binding.segmentID == request.segmentID
                || pendingBindings.contains(where: { $0.segmentID == request.segmentID })
        else { return }
        let quietPeriod = endStreamQuietPeriod
        endStreamDrainTask?.cancel()
        endStreamDrainTask = Task { [weak self] in
            do {
                try await Task.sleep(for: quietPeriod)
            } catch {
                return
            }
            await self?.finishEndStreamDrain(
                requestID: request.id,
                epoch: request.epoch
            )
        }
    }

    private func finishEndStreamDrain(requestID: UInt64, epoch: UInt64) {
        guard
            epoch == connectionEpoch,
            let request = endStreamDrainRequest,
            request.id == requestID,
            request.sent
        else { return }

        let binding: SourceBinding
        let completedSequence: UInt64
        if var turn = activeTurn, turn.binding.segmentID == request.segmentID {
            let previousInputTranscription = turn.inputTranscription
            let previousOutputTranscription = turn.outputTranscription
            turn.inputTranscription = finalized(turn.inputTranscription)
            turn.outputTranscription = finalized(turn.outputTranscription)
            if turn.inputTranscription != previousInputTranscription
                || turn.outputTranscription != previousOutputTranscription {
                emit(.output(TranslationOutput(
                    generationID: turn.binding.generationID,
                    sourceSegmentID: turn.binding.segmentID,
                    sourceMediaRange: turn.binding.mediaRange,
                    responseSequence: turn.responseSequence,
                    pcm: Data(),
                    inputTranscription: turn.inputTranscription,
                    outputTranscription: turn.outputTranscription
                )))
            }
            binding = turn.binding
            completedSequence = turn.responseSequence
            activeTurn = nil
        } else if let index = pendingBindings.firstIndex(where: {
            $0.segmentID == request.segmentID
        }) {
            binding = pendingBindings.remove(at: index)
            responseSequence &+= 1
            completedSequence = responseSequence
        } else {
            clearEndStreamDrainRequest()
            return
        }
        emit(.responseCompleted(
            generationID: binding.generationID,
            responseSequence: completedSequence,
            reason: .normal
        ))
        completedSegmentIDs.insert(binding.segmentID)
        segmentChunkCounts.removeValue(forKey: binding.segmentID)
        endStreamDrainRequest = nil
        endStreamDrainTask = nil
    }

    private func clearEndStreamDrainRequest() {
        endStreamDrainTask?.cancel()
        endStreamDrainTask = nil
        endStreamDrainRequest = nil
    }

    private func finishEndStreamSend() {
        endStreamSendInFlight = false
        let waiters = endStreamSendWaiters
        endStreamSendWaiters.removeAll()
        waiters.forEach { $0.resume() }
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

    private func isCurrent(
        _ candidate: any GeminiLiveConnection,
        epoch: UInt64
    ) -> Bool {
        guard let connection else { return false }
        return epoch == connectionEpoch
            && ObjectIdentifier(connection) == ObjectIdentifier(candidate)
    }

    private func waitWhileHandoffFrozen() async {
        while handoffFrozen, !Task.isCancelled {
            await withCheckedContinuation { handoffWaiters.append($0) }
        }
    }

    private func resumeHandoffWaiters() {
        let waiters = handoffWaiters
        handoffWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func closeConnection(discardSessionState: Bool = true) {
        handoffFrozen = false
        resumeHandoffWaiters()
        receiveTask?.cancel()
        receiveTask = nil
        endStreamDrainTask?.cancel()
        endStreamDrainTask = nil
        connection?.close()
        connection = nil
        if discardSessionState {
            pendingBindings.removeAll(keepingCapacity: true)
            activeTurn = nil
            endStreamDrainRequest = nil
            completedSegmentIDs.removeAll(keepingCapacity: true)
            segmentChunkCounts.removeAll(keepingCapacity: true)
        }
    }
}

public actor GeminiLiveEngineFactory: TranslationEngineFactory {
    private let endpoint: URL
    private let tokens: EphemeralTokenBroker
    private let transport: (any GeminiLiveTransport)?
    private let endStreamQuietPeriod: Duration
    private var promotedEngines: [UUID: WeakGeminiLiveEngine] = [:]

    public init(
        endpoint: URL = GeminiLiveEngine.productionEndpoint,
        tokens: EphemeralTokenBroker = EphemeralTokenBroker()
    ) {
        self.endpoint = endpoint
        self.tokens = tokens
        transport = nil
        endStreamQuietPeriod = GeminiLiveEngine.productionEndStreamQuietPeriod
    }

    init(
        endpoint: URL,
        tokens: EphemeralTokenBroker,
        transport: any GeminiLiveTransport,
        endStreamQuietPeriod: Duration = GeminiLiveEngine.productionEndStreamQuietPeriod
    ) {
        self.endpoint = endpoint
        self.tokens = tokens
        self.transport = transport
        self.endStreamQuietPeriod = endStreamQuietPeriod
    }

    public func makeCandidate(
        _ request: TranslationEngineCandidateRequest
    ) async throws -> TranslationEngineCandidate {
        promotedEngines = promotedEngines.filter { $0.value.engine != nil }
        let engine: GeminiLiveEngine
        if let transport {
            engine = GeminiLiveEngine(
                endpoint: endpoint,
                tokens: tokens,
                transport: transport,
                endStreamQuietPeriod: endStreamQuietPeriod
            )
        } else {
            engine = GeminiLiveEngine(endpoint: endpoint, tokens: tokens)
        }
        try await engine.openConfigured(
            request.configuration,
            resumeHandle: request.resumeHandle,
            startReceiving: false
        )
        let predecessor = promotedEngines[request.sessionID]?.engine
        let promotion = GeminiCandidatePromotion(
            candidate: engine,
            predecessor: predecessor,
            factory: self,
            sessionID: request.sessionID,
            restoresCheckpoint: request.resumeHandle != nil
        )
        return TranslationEngineCandidate(
            engine: engine,
            currentActivitySnapshot: {
                await engine.currentActivitySnapshot()
            },
            prepareForPromotion: { sequence in
                await promotion.prepare(afterResponseSequence: sequence)
            },
            commitPromotion: {
                await promotion.commit()
            },
            cancelPromotion: {
                await promotion.cancel()
            }
        )
    }

    fileprivate func recordPromotion(_ engine: GeminiLiveEngine, sessionID: UUID) {
        promotedEngines[sessionID] = WeakGeminiLiveEngine(engine)
    }
}

private actor GeminiCandidatePromotion {
    private let candidate: GeminiLiveEngine
    private let predecessor: GeminiLiveEngine?
    private weak var factory: GeminiLiveEngineFactory?
    private let sessionID: UUID
    private let restoresCheckpoint: Bool
    private var checkpoint: GeminiSessionCheckpoint?
    private var replayFloor: UInt64 = 0
    private var completed = false

    init(
        candidate: GeminiLiveEngine,
        predecessor: GeminiLiveEngine?,
        factory: GeminiLiveEngineFactory,
        sessionID: UUID,
        restoresCheckpoint: Bool
    ) {
        self.candidate = candidate
        self.predecessor = predecessor
        self.factory = factory
        self.sessionID = sessionID
        self.restoresCheckpoint = restoresCheckpoint
    }

    func prepare(afterResponseSequence sequence: UInt64) async -> TranslationHandoffWatermark {
        replayFloor = sequence
        checkpoint = restoresCheckpoint
            ? await predecessor?.freezeForHandoff()
            : nil
        await candidate.prepareForPromotion(
            afterResponseSequence: replayFloor,
            restoring: restoresCheckpoint ? checkpoint : nil
        )
        return TranslationHandoffWatermark(
            responseSequence: max(checkpoint?.responseSequence ?? sequence, sequence),
            emittedEventCount: checkpoint?.emittedEventCount ?? 0
        )
    }

    func commit() async {
        guard !completed else { return }
        completed = true
        await factory?.recordPromotion(candidate, sessionID: sessionID)
        checkpoint = nil
    }

    func cancel() async {
        guard !completed else { return }
        completed = true
        if checkpoint != nil {
            await predecessor?.resumeAfterCancelledHandoff()
        }
        checkpoint = nil
    }
}

private final class WeakGeminiLiveEngine: @unchecked Sendable {
    weak var engine: GeminiLiveEngine?

    init(_ engine: GeminiLiveEngine) {
        self.engine = engine
    }
}

private struct URLSessionGeminiLiveTransport: GeminiLiveTransport {
    func connect(request: URLRequest) async throws -> any GeminiLiveConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        let task = session.webSocketTask(with: request)
        task.resume()
        return URLSessionGeminiLiveConnection(session: session, task: task)
    }
}

private final class URLSessionGeminiLiveConnection: GeminiLiveConnection, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(session: URLSession, task: URLSessionWebSocketTask) {
        self.session = session
        self.task = task
    }

    func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func receive() async throws -> Data {
        switch try await task.receive() {
        case let .data(data):
            data
        case let .string(string):
            Data(string.utf8)
        @unknown default:
            throw TranslationEngineError.setupRejected
        }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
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

private struct EndStreamDrainRequest: Sendable {
    let id: UInt64
    let segmentID: UInt64
    var epoch: UInt64
    var sent: Bool
}

private struct GeminiSessionCheckpoint: Sendable {
    let pendingBindings: [SourceBinding]
    let activeTurn: ActiveTurn?
    let endStreamDrainRequest: EndStreamDrainRequest?
    let nextEndStreamRequestID: UInt64
    let completedSegmentIDs: Set<UInt64>
    let segmentChunkCounts: [UInt64: Int]
    let responseSequence: UInt64
    let emittedEventCount: UInt64
}
