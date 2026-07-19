import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import STSSecurity

public enum FakeGeminiScenario: String, Equatable, Sendable {
    case normal
    case delay
    case outOfOrder
    case disconnect
    case rateLimit
    case goAway
    case lateResponse
    case overlappingOpen
    case invalidPCM
    case transcriptionOnly
    case silentOutput
}

public struct FakeGeminiSetupObservation: Equatable, Sendable {
    public let requestPath: String
    public let authorizedWithTokenScheme: Bool
    public let wasFirstClientMessage: Bool
    public let model: String
    public let responseModalities: [String]
    public let targetLanguageCode: String
    public let echoTargetLanguage: Bool
    public let inputAudioTranscription: Bool
    public let outputAudioTranscription: Bool
    public let sessionResumption: Bool
    public let contextWindowCompression: Bool
    public let resumptionHandle: String?
}

public struct FakeGeminiChunkObservation: Equatable, Sendable {
    public let byteCount: Int
    public let mimeType: String
    public let arrivedBeforeSetupComplete: Bool
}

public enum FakeGeminiServerError: Error, Equatable, Sendable {
    case invalidFixture
    case invalidBoundAddress
    case timeout
}

public actor FakeGeminiServer {
    public static let constrainedPath = "/ws/google.ai.generativelanguage.v1alpha."
        + "GenerativeService.BidiGenerateContentConstrained"

    public nonisolated let endpoint: URL
    private nonisolated let broker: EphemeralTokenBroker
    private nonisolated let tokenIssueGate: FakeTokenIssueGate?
    private let state: FakeGeminiState
    private let group: MultiThreadedEventLoopGroup
    private let serverChannel: any Channel
    private let childChannels: FakeChannelRegistry
    private var stopped = false

    private init(
        endpoint: URL,
        broker: EphemeralTokenBroker,
        tokenIssueGate: FakeTokenIssueGate?,
        state: FakeGeminiState,
        group: MultiThreadedEventLoopGroup,
        serverChannel: any Channel,
        childChannels: FakeChannelRegistry
    ) {
        self.endpoint = endpoint
        self.broker = broker
        self.tokenIssueGate = tokenIssueGate
        self.state = state
        self.group = group
        self.serverChannel = serverChannel
        self.childChannels = childChannels
    }

    public static func start(_ scenario: FakeGeminiScenario) async throws -> FakeGeminiServer {
        let script = try loadScript(for: scenario)
        let issuedToken = UUID().uuidString
        let keyMaterial = Data(UUID().uuidString.utf8)
        let state = FakeGeminiState(
            scenario: scenario,
            script: script,
            expectedToken: issuedToken
        )
        let tokenIssueGate = scenario == .overlappingOpen ? FakeTokenIssueGate() : nil
        let broker = EphemeralTokenBroker(
            keychain: KeychainStore(backend: FakeKeychainBackend(value: keyMaterial)),
            http: FakeTokenHTTPClient(
                token: issuedToken,
                issueGate: tokenIssueGate
            )
        )
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let children = FakeChannelRegistry()
        let upgrader = NIOWebSocketServerUpgrader(
            shouldUpgrade: { channel, head in
                let accepted = state.accepts(head)
                return channel.eventLoop.makeSucceededFuture(accepted ? HTTPHeaders() : nil)
            },
            upgradePipelineHandler: { channel, head in
                let connection = state.registerConnection(head)
                return channel.pipeline.addHandler(FakeGeminiWebSocketHandler(
                    connection: connection,
                    state: state
                ))
            }
        )

        do {
            let channel = try await ServerBootstrap(group: group)
                .serverChannelOption(
                    ChannelOptions.socketOption(.so_reuseaddr),
                    value: 1
                )
                .childChannelInitializer { channel in
                    children.insert(channel)
                    return channel.pipeline.configureHTTPServerPipeline(
                        withServerUpgrade: (
                            upgraders: [upgrader],
                            completionHandler: { _ in }
                        )
                    ).flatMap {
                        channel.pipeline.addHandler(FakeChildLifecycleHandler(
                            registry: children
                        ))
                    }
                }
                .childChannelOption(
                    ChannelOptions.socketOption(.tcp_nodelay),
                    value: 1
                )
                .bind(host: "127.0.0.1", port: 0)
                .get()

            guard
                let address = channel.localAddress,
                let port = address.port,
                let endpoint = URL(string: "ws://127.0.0.1:\(port)\(constrainedPath)")
            else {
                try await channel.close().get()
                try await group.shutdownGracefully()
                throw FakeGeminiServerError.invalidBoundAddress
            }
            return FakeGeminiServer(
                endpoint: endpoint,
                broker: broker,
                tokenIssueGate: tokenIssueGate,
                state: state,
                group: group,
                serverChannel: channel,
                childChannels: children
            )
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    public nonisolated func tokenBroker() -> EphemeralTokenBroker {
        broker
    }

    public var receivedChunkCount: Int {
        state.receivedChunkCount
    }

    public var sentLateResponse: Bool {
        state.sentLateResponse
    }

    public func setupObservation() -> FakeGeminiSetupObservation? {
        state.latestSetup
    }

    public func waitForSetup(count: Int) async throws -> FakeGeminiSetupObservation {
        try await state.waitForSetup(count: count)
        guard let observation = state.latestSetup else {
            throw FakeGeminiServerError.timeout
        }
        return observation
    }

    public func waitForChunk(count: Int) async throws -> FakeGeminiChunkObservation {
        try await state.waitForChunk(count: count)
        guard let observation = state.latestChunk else {
            throw FakeGeminiServerError.timeout
        }
        return observation
    }

    public func waitForEndStream() async throws -> Bool {
        try await state.waitForEndStream()
        return true
    }

    public func waitForLateResponse() async throws {
        try await state.waitForLateResponse()
    }

    public func waitForFirstTokenIssue() async throws {
        guard let tokenIssueGate else { throw FakeGeminiServerError.invalidFixture }
        try await tokenIssueGate.waitForFirstIssue()
    }

    public nonisolated func releaseFirstTokenIssue() {
        tokenIssueGate?.releaseFirstIssue()
    }

    public func stop() async throws {
        guard !stopped else { return }
        stopped = true
        tokenIssueGate?.releaseFirstIssue()
        state.cancelWaiters()
        var firstError: Error?
        do {
            try await serverChannel.close().get()
        } catch {
            firstError = error
        }
        for channel in childChannels.channels() {
            try? await channel.close().get()
        }
        childChannels.removeAll()
        do {
            try await group.shutdownGracefully()
        } catch {
            firstError = firstError ?? error
        }
        if let firstError { throw firstError }
    }

    private static func loadScript(for scenario: FakeGeminiScenario) throws -> FakeScript {
        let fixtureName: String?
        switch scenario {
        case .normal:
            fixtureName = "normal"
        case .lateResponse:
            fixtureName = "late-response"
        case .outOfOrder:
            fixtureName = "out-of-order"
        case .overlappingOpen:
            fixtureName = "normal"
        default:
            fixtureName = nil
        }
        guard let fixtureName else {
            return FakeScript(
                name: scenario.rawValue,
                setupDelayMilliseconds: scenario == .delay ? 75 : 0,
                responses: []
            )
        }

        let source = URL(fileURLWithPath: #filePath)
        let fixture = source
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/gemini/\(fixtureName).json")
        guard
            let data = try? Data(contentsOf: fixture),
            let script = try? JSONDecoder().decode(FakeScript.self, from: data),
            script.name == fixtureName
        else {
            throw FakeGeminiServerError.invalidFixture
        }
        return script
    }
}

private final class FakeGeminiState: @unchecked Sendable {
    private enum WaitCondition {
        case setupCount(Int)
        case chunkCount(Int)
        case endStream
        case lateResponse
    }

    private struct StateWaiter {
        let condition: WaitCondition
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private let scenario: FakeGeminiScenario
    private let script: FakeScript
    private let expectedToken: String
    private var nextConnection = 0
    private var clientMessageCounts: [Int: Int] = [:]
    private var connectionChunkCounts: [Int: Int] = [:]
    private var setupCompleteConnections: Set<Int> = []
    private var setups: [FakeGeminiSetupObservation] = []
    private var chunks: [FakeGeminiChunkObservation] = []
    private var endStream = false
    private var didSendLateResponse = false
    private var waiters: [UUID: StateWaiter] = [:]
    private var waitersCancelled = false

    init(scenario: FakeGeminiScenario, script: FakeScript, expectedToken: String) {
        self.scenario = scenario
        self.script = script
        self.expectedToken = expectedToken
    }

    var setupCount: Int {
        withLock { setups.count }
    }

    var latestSetup: FakeGeminiSetupObservation? {
        withLock { setups.last }
    }

    var receivedChunkCount: Int {
        withLock { chunks.count }
    }

    var latestChunk: FakeGeminiChunkObservation? {
        withLock { chunks.last }
    }

    var receivedEndStream: Bool {
        withLock { endStream }
    }

    var sentLateResponse: Bool {
        withLock { didSendLateResponse }
    }

    func waitForSetup(count: Int) async throws {
        try await wait(for: .setupCount(count))
    }

    func waitForChunk(count: Int) async throws {
        try await wait(for: .chunkCount(count))
    }

    func waitForEndStream() async throws {
        try await wait(for: .endStream)
    }

    func waitForLateResponse() async throws {
        try await wait(for: .lateResponse)
    }

    func cancelWaiters() {
        let continuations = withLock {
            waitersCancelled = true
            let current = waiters.values.map(\.continuation)
            waiters.removeAll()
            return current
        }
        continuations.forEach { $0.resume(throwing: CancellationError()) }
    }

    func accepts(_ head: HTTPRequestHead) -> Bool {
        withLock {
            head.uri == FakeGeminiServer.constrainedPath
                && head.headers.first(name: "Authorization") == "Token \(expectedToken)"
        }
    }

    func registerConnection(_ head: HTTPRequestHead) -> Int {
        withLock {
            nextConnection += 1
            clientMessageCounts[nextConnection] = 0
            connectionChunkCounts[nextConnection] = 0
            return nextConnection
        }
    }

    func actions(connection: Int, data: Data) -> [FakeAction] {
        let result: [FakeAction] = withLock {
            clientMessageCounts[connection, default: 0] += 1
            guard
                let object = try? JSONSerialization.jsonObject(with: data),
                let envelope = object as? [String: Any]
            else {
                return [.send(serverError(code: 400), delayMilliseconds: 0)]
            }

            if let setup = envelope["setup"] as? [String: Any] {
                recordSetup(connection: connection, setup: setup)
                return [
                    .setupComplete(delayMilliseconds: script.setupDelayMilliseconds),
                    .send(
                        resumableHandle(resumable: scenario != .goAway),
                        delayMilliseconds: script.setupDelayMilliseconds
                    ),
                ]
            }
            guard let realtime = envelope["realtimeInput"] as? [String: Any] else {
                return [.send(serverError(code: 400), delayMilliseconds: 0)]
            }
            if realtime["audioStreamEnd"] as? Bool == true {
                endStream = true
                return []
            }
            guard
                let audio = realtime["audio"] as? [String: Any],
                let mimeType = audio["mimeType"] as? String,
                let encoded = audio["data"] as? String,
                let pcm = Data(base64Encoded: encoded)
            else {
                return [.send(serverError(code: 400), delayMilliseconds: 0)]
            }

            let localChunk = connectionChunkCounts[connection, default: 0] + 1
            connectionChunkCounts[connection] = localChunk
            let arrivedBeforeSetupComplete = !setupCompleteConnections.contains(connection)
            chunks.append(FakeGeminiChunkObservation(
                byteCount: pcm.count,
                mimeType: mimeType,
                arrivedBeforeSetupComplete: arrivedBeforeSetupComplete
            ))
            if arrivedBeforeSetupComplete {
                return [.send(serverError(code: 400), delayMilliseconds: 0)]
            }
            return responseActions(connection: connection, chunk: localChunk)
        }
        resumeSatisfiedWaiters()
        return result
    }

    func markSetupComplete(connection: Int) {
        _ = withLock { setupCompleteConnections.insert(connection) }
        resumeSatisfiedWaiters()
    }

    func markLateResponseSent() {
        withLock { didSendLateResponse = true }
        resumeSatisfiedWaiters()
    }

    private func wait(for condition: WaitCondition) async throws {
        let id = UUID()
        try await withCheckedThrowingContinuation { continuation in
            let immediateResult: Result<Void, Error>? = withLock {
                if waitersCancelled {
                    return .failure(CancellationError())
                }
                if isSatisfied(condition) {
                    return .success(())
                }
                waiters[id] = StateWaiter(
                    condition: condition,
                    continuation: continuation
                )
                return nil
            }
            if let immediateResult {
                continuation.resume(with: immediateResult)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.timeoutWaiter(id)
            }
        }
    }

    private func resumeSatisfiedWaiters() {
        let continuations = withLock {
            let ready = waiters.filter { isSatisfied($0.value.condition) }
            for id in ready.keys {
                waiters.removeValue(forKey: id)
            }
            return ready.values.map(\.continuation)
        }
        continuations.forEach { $0.resume() }
    }

    private func timeoutWaiter(_ id: UUID) {
        let continuation = withLock {
            waiters.removeValue(forKey: id)?.continuation
        }
        continuation?.resume(throwing: FakeGeminiServerError.timeout)
    }

    private func isSatisfied(_ condition: WaitCondition) -> Bool {
        switch condition {
        case let .setupCount(count):
            setups.count >= count
        case let .chunkCount(count):
            chunks.count >= count
        case .endStream:
            endStream
        case .lateResponse:
            didSendLateResponse
        }
    }

    private func recordSetup(connection: Int, setup: [String: Any]) {
        let generation = setup["generationConfig"] as? [String: Any]
        let translation = generation?["translationConfig"] as? [String: Any]
        let resumption = setup["sessionResumption"] as? [String: Any]
        setups.append(FakeGeminiSetupObservation(
            requestPath: FakeGeminiServer.constrainedPath,
            authorizedWithTokenScheme: true,
            wasFirstClientMessage: clientMessageCounts[connection] == 1,
            model: setup["model"] as? String ?? "",
            responseModalities: generation?["responseModalities"] as? [String] ?? [],
            targetLanguageCode: translation?["targetLanguageCode"] as? String ?? "",
            echoTargetLanguage: translation?["echoTargetLanguage"] as? Bool ?? true,
            inputAudioTranscription: setup["inputAudioTranscription"] != nil,
            outputAudioTranscription: setup["outputAudioTranscription"] != nil,
            sessionResumption: resumption != nil,
            contextWindowCompression: setup["contextWindowCompression"] != nil,
            resumptionHandle: resumption?["handle"] as? String
        ))
    }

    private func responseActions(connection: Int, chunk: Int) -> [FakeAction] {
        switch scenario {
        case .normal, .outOfOrder, .lateResponse, .overlappingOpen:
            return script.responses.compactMap { response in
                guard
                    response.triggerChunk == chunk,
                    response.connection == nil || response.connection == connection
                else { return nil }
                return .send(
                    serverContent(response),
                    delayMilliseconds: response.delayMilliseconds,
                    marksLateResponse: scenario == .lateResponse && connection == 1
                )
            }
        case .delay:
            return [.send(
                serverContent(audioBase64: "AAABAA=="),
                delayMilliseconds: 0
            )]
        case .disconnect:
            return [.close(delayMilliseconds: 0)]
        case .rateLimit:
            return [.send(serverError(code: 429), delayMilliseconds: 0)]
        case .goAway:
            return [.send(goAway(), delayMilliseconds: 0)]
        case .invalidPCM:
            return [.send(
                serverContent(audioBase64: "AQID"),
                delayMilliseconds: 0
            )]
        case .transcriptionOnly:
            return [.send(
                serverContent(
                    audioBase64: nil,
                    inputTranscription: "input-only",
                    outputTranscription: "translated-only"
                ),
                delayMilliseconds: 0
            )]
        case .silentOutput:
            return [.send(serverContent(audioBase64: nil), delayMilliseconds: 0)]
        }
    }

    private func withLock<Result>(_ body: () -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private enum FakeAction: Sendable {
    case setupComplete(delayMilliseconds: Int)
    case send(Data, delayMilliseconds: Int, marksLateResponse: Bool = false)
    case close(delayMilliseconds: Int)
}

private final class FakeGeminiWebSocketHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let connection: Int
    private let state: FakeGeminiState

    init(connection: Int, state: FakeGeminiState) {
        self.connection = connection
        self.state = state
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text, .binary:
            var buffer = frame.unmaskedData
            guard let bytes = buffer.readBytes(length: buffer.readableBytes) else { return }
            for action in state.actions(connection: connection, data: Data(bytes)) {
                schedule(action, channel: context.channel)
            }
        case .ping:
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(
                fin: true,
                opcode: .pong,
                data: frame.unmaskedData
            )), promise: nil)
        case .connectionClose:
            context.close(promise: nil)
        default:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private func schedule(_ action: FakeAction, channel: any Channel) {
        let delay: Int
        switch action {
        case let .setupComplete(milliseconds),
             let .send(_, milliseconds, _),
             let .close(milliseconds):
            delay = milliseconds
        }
        channel.eventLoop.scheduleTask(in: .milliseconds(Int64(delay))) { [state, connection] in
            switch action {
            case .setupComplete:
                state.markSetupComplete(connection: connection)
                write(setupComplete(), to: channel)
            case let .send(data, _, marksLateResponse):
                if marksLateResponse { state.markLateResponseSent() }
                write(data, to: channel)
            case .close:
                channel.close(promise: nil)
            }
        }
    }
}

private final class FakeChannelRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ObjectIdentifier: any Channel] = [:]

    func insert(_ channel: any Channel) {
        lock.lock()
        storage[ObjectIdentifier(channel)] = channel
        lock.unlock()
    }

    func remove(_ channel: any Channel) {
        lock.lock()
        storage.removeValue(forKey: ObjectIdentifier(channel))
        lock.unlock()
    }

    func channels() -> [any Channel] {
        lock.lock()
        defer { lock.unlock() }
        return Array(storage.values)
    }

    func removeAll() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }
}

private final class FakeChildLifecycleHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Never
    private let registry: FakeChannelRegistry

    init(registry: FakeChannelRegistry) {
        self.registry = registry
    }

    func channelInactive(context: ChannelHandlerContext) {
        registry.remove(context.channel)
        context.fireChannelInactive()
    }
}

private struct FakeScript: Decodable, Sendable {
    let name: String
    let setupDelayMilliseconds: Int
    let responses: [FakeScriptResponse]
}

private struct FakeScriptResponse: Decodable, Sendable {
    let connection: Int?
    let triggerChunk: Int
    let delayMilliseconds: Int
    let serverSequence: Int
    let audioBase64: String?
    let inputTranscription: String?
    let outputTranscription: String?
    let generationComplete: Bool?
    let turnComplete: Bool?
}

private struct FakeKeychainBackend: KeychainBackend, CustomStringConvertible, CustomDebugStringConvertible {
    let value: Data

    func read(service: String, account: String) throws -> Data? { value }
    func write(_ data: Data, service: String, account: String) throws {}
    func delete(service: String, account: String) throws {}
    var description: String { "FakeKeychainBackend(value: [REDACTED])" }
    var debugDescription: String { description }
}

private struct FakeTokenHTTPClient: EphemeralTokenHTTPClient, CustomStringConvertible, CustomDebugStringConvertible {
    let token: String
    let issueGate: FakeTokenIssueGate?

    func send(_ request: TokenHTTPRequest) async throws -> TokenHTTPResponse {
        await issueGate?.blockFirstIssue()
        let body = try JSONEncoder().encode(FakeTokenResponse(name: token))
        return TokenHTTPResponse(statusCode: 200, body: body)
    }

    var description: String { "FakeTokenHTTPClient(token: [REDACTED])" }
    var debugDescription: String { description }
}

private final class FakeTokenIssueGate: @unchecked Sendable {
    private let lock = NSLock()
    private var issueCount = 0
    private var firstIssueStarted = false
    private var firstIssueReleased = false
    private var startWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var releaseWaiters = [CheckedContinuation<Void, Never>]()

    func blockFirstIssue() async {
        let (isFirstIssue, started) = lock.withLock {
            issueCount += 1
            let isFirstIssue = issueCount == 1
            if isFirstIssue {
                firstIssueStarted = true
            }
            let started = isFirstIssue ? Array(startWaiters.values) : []
            if isFirstIssue { startWaiters.removeAll() }
            return (isFirstIssue, started)
        }
        started.forEach { $0.resume() }

        guard isFirstIssue else { return }
        await withCheckedContinuation { continuation in
            lock.lock()
            if firstIssueReleased {
                lock.unlock()
                continuation.resume()
            } else {
                releaseWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func waitForFirstIssue() async throws {
        let id = UUID()
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if firstIssueStarted {
                lock.unlock()
                continuation.resume()
                return
            }
            startWaiters[id] = continuation
            lock.unlock()

            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.timeoutStartWaiter(id)
            }
        }
    }

    func releaseFirstIssue() {
        lock.lock()
        guard !firstIssueReleased else {
            lock.unlock()
            return
        }
        firstIssueReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        lock.unlock()
        waiters.forEach { $0.resume() }
    }

    private func timeoutStartWaiter(_ id: UUID) {
        lock.lock()
        let waiter = startWaiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume(throwing: FakeGeminiServerError.timeout)
    }
}

private struct FakeTokenResponse: Encodable {
    let name: String
}

private func write(_ data: Data, to channel: any Channel) {
    let buffer = channel.allocator.buffer(bytes: data)
    channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, data: buffer), promise: nil)
}

private func setupComplete() -> Data {
    json(["setupComplete": [:] as [String: String]])
}

private func resumableHandle(resumable: Bool) -> Data {
    json(["sessionResumptionUpdate": [
        "newHandle": resumable ? "resume-handle" : "",
        "resumable": resumable,
    ]])
}

private func goAway() -> Data {
    json(["goAway": ["timeLeft": "1s"]])
}

private func serverError(code: Int) -> Data {
    json(["error": ["code": code]])
}

private func serverContent(_ response: FakeScriptResponse) -> Data {
    serverContent(
        serverSequence: response.serverSequence,
        audioBase64: response.audioBase64,
        inputTranscription: response.inputTranscription,
        outputTranscription: response.outputTranscription,
        generationComplete: response.generationComplete ?? false,
        turnComplete: response.turnComplete ?? true
    )
}

private func serverContent(
    serverSequence: Int = 1,
    audioBase64: String?,
    inputTranscription: String? = nil,
    outputTranscription: String? = nil,
    generationComplete: Bool = false,
    turnComplete: Bool = true
) -> Data {
    var content: [String: Any] = [
        "generationComplete": generationComplete,
        "turnComplete": turnComplete,
        "serverSequence": serverSequence,
    ]
    if let audioBase64 {
        content["modelTurn"] = [
            "parts": [[
                "inlineData": [
                    "mimeType": "audio/pcm;rate=24000",
                    "data": audioBase64,
                ],
            ]],
        ]
    }
    if let inputTranscription {
        content["inputTranscription"] = ["text": inputTranscription]
    }
    if let outputTranscription {
        content["outputTranscription"] = ["text": outputTranscription]
    }
    return json(["serverContent": content])
}

private func json(_ object: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
}
