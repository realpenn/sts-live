import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import STSProtocol
import STSService
import Testing

@Suite("LoopbackServerTests", .serialized)
struct LoopbackServerTests {
    @Test func rendezvousIsPrivateAndAtomic() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "run/sidecar.json")
        let expected = Rendezvous(
            port: 54_321,
            processID: 9,
            sessionToken: "local-secret"
        )

        let previousMask = Darwin.umask(0)
        defer { Darwin.umask(previousMask) }
        try await RendezvousStore().write(expected, to: url)

        let directoryAttributes = try FileManager.default.attributesOfItem(
            atPath: url.deletingLastPathComponent().path
        )
        let directoryMode = directoryAttributes[.posixPermissions] as? NSNumber
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = attributes[.posixPermissions] as? NSNumber
        #expect(directoryMode?.intValue == 0o700)
        #expect(mode?.intValue == 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(
            at: url.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.contains(".tmp") }
        #expect(leftovers.isEmpty)
        #expect(try await RendezvousStore().read(from: url) == expected)
    }

    @Test func rendezvousLockIsExclusiveAndCleanupRequiresOwnership() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "run/sidecar.json")
        let store = RendezvousStore()
        let owner = Rendezvous(port: 1, processID: 10, sessionToken: "owner")
        let stranger = Rendezvous(port: 2, processID: 11, sessionToken: "stranger")

        let lock = try await store.acquireExclusiveLock(for: url)
        do {
            _ = try await store.acquireExclusiveLock(for: url)
            Issue.record("Expected the second sidecar lock to fail")
        } catch let error as RendezvousStoreError {
            #expect(error == .alreadyRunning)
        }

        try await store.write(owner, to: url)
        #expect(try await !store.remove(ifMatching: stranger, from: url))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try await store.remove(ifMatching: owner, from: url))
        #expect(!FileManager.default.fileExists(atPath: url.path))

        lock.release()
        let replacement = try await store.acquireExclusiveLock(for: url)
        replacement.release()
    }

    @Test func authorizationRequiresExactBearerToken() {
        #expect(LocalAuthorization.accepts(
            header: "Bearer local-secret",
            sessionToken: "local-secret"
        ))
        #expect(!LocalAuthorization.accepts(
            header: "Bearer wrong",
            sessionToken: "local-secret"
        ))
        #expect(!LocalAuthorization.accepts(
            header: "Token local-secret",
            sessionToken: "local-secret"
        ))
        #expect(!LocalAuthorization.accepts(header: nil, sessionToken: "local-secret"))
    }

    @Test func serverBindsLoopbackAndRejectsUnauthorizedUpgrade() async throws {
        let server = LoopbackServer(sessionToken: "local-secret")

        do {
            let endpoint = try await server.start()
            #expect(endpoint.host == "127.0.0.1")
            #expect(endpoint.port > 0)

            let status = try await unauthorizedUpgradeStatus(endpoint: endpoint)
            #expect(status == .unauthorized)
            try await server.stop()
        } catch {
            try? await server.stop()
            throw error
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func authenticatedWebSocketIsConnectionAwareAndBidirectional() async throws {
        let server = LoopbackServer(sessionToken: "local-secret")
        var connection: AuthorizedTestConnection?

        do {
            let endpoint = try await server.start()
            var events = server.events.makeAsyncIterator()
            let expected = ClientMessage.playerTime(.init(
                timePosition: 12.5,
                eventSequence: 41,
                generationID: 7
            ))

            connection = try await openAuthorizedConnection(
                endpoint: endpoint,
                sessionToken: "local-secret"
            )
            try await connection?.send(expected)

            let connected = try #require(await events.next())
            guard case let .connected(connectionID) = connected else {
                Issue.record("Expected a connected event, got \(connected)")
                return
            }
            let received = try #require(await events.next())
            #expect(received == .message(connectionID: connectionID, message: expected))

            let reply = ServerMessage.sessionReady(.init(
                playableStart: 12.5,
                coverageEnd: 20.5,
                generationID: 7
            ))
            try await server.send(reply, to: connectionID)
            #expect(try await connection?.receiveServerMessage() == reply)

            try await connection?.close()
            #expect(await events.next() == .disconnected(connectionID))
            try await server.stop()
        } catch {
            try? await connection?.close()
            try? await server.stop()
            throw error
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func orderedControlMessagesAreNeverSilentlyDropped() async throws {
        let server = LoopbackServer(sessionToken: "local-secret")
        var connection: AuthorizedTestConnection?

        do {
            let endpoint = try await server.start()
            var events = server.events.makeAsyncIterator()
            connection = try await openAuthorizedConnection(
                endpoint: endpoint,
                sessionToken: "local-secret"
            )

            let connected = try #require(await events.next())
            guard case let .connected(connectionID) = connected else {
                Issue.record("Expected a connected event")
                return
            }

            for sequence in 0..<100 {
                try await connection?.send(.transportSeek(.init(
                    mediaTime: Double(sequence),
                    generationID: UInt64(sequence)
                )))
            }

            var observed: [Double] = []
            for _ in 0..<100 {
                guard case let .message(id, .transportSeek(anchor)) = await events.next() else {
                    Issue.record("Expected an ordered transport.seek event")
                    return
                }
                #expect(id == connectionID)
                observed.append(anchor.mediaTime)
            }
            #expect(observed == (0..<100).map(Double.init))

            try await connection?.close()
            try await server.stop()
        } catch {
            try? await connection?.close()
            try? await server.stop()
            throw error
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func executableOwnsRendezvousServesSessionsAndCleansUp() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let rendezvousURL = directory.appending(path: "run/sidecar.json")
        let executableURL = try sidecarExecutableURL()
        let preSessionProcess = sidecarProcess(
            executableURL: executableURL,
            rendezvousURL: rendezvousURL
        )
        defer {
            if preSessionProcess.isRunning { preSessionProcess.terminate() }
        }

        try preSessionProcess.run()
        let rendezvous = try await waitForRendezvous(at: rendezvousURL)
        let endpoint = LoopbackEndpoint(host: "127.0.0.1", port: Int(rendezvous.port))

        let preSessionClient = try await openAuthorizedConnection(
            endpoint: endpoint,
            sessionToken: rendezvous.sessionToken
        )
        try await preSessionClient.send(.serviceShutdown)
        #expect(await waitForExit(preSessionProcess))
        #expect(preSessionProcess.terminationStatus == EXIT_SUCCESS)
        try await preSessionClient.close()

        let primary = sidecarProcess(executableURL: executableURL, rendezvousURL: rendezvousURL)
        defer {
            if primary.isRunning { primary.terminate() }
        }
        try primary.run()
        let restartedRendezvous = try await waitForRendezvous(at: rendezvousURL)
        #expect(restartedRendezvous != rendezvous)
        let restartedEndpoint = LoopbackEndpoint(
            host: "127.0.0.1",
            port: Int(restartedRendezvous.port)
        )

        let duplicate = sidecarProcess(
            executableURL: executableURL,
            rendezvousURL: rendezvousURL
        )
        try duplicate.run()
        #expect(await waitForExit(duplicate))
        #expect(duplicate.terminationStatus != EXIT_SUCCESS)
        #expect(primary.isRunning)
        #expect(try await RendezvousStore().read(from: rendezvousURL) == restartedRendezvous)

        let owner = try await openAuthorizedConnection(
            endpoint: restartedEndpoint,
            sessionToken: restartedRendezvous.sessionToken
        )
        let contender = try await openAuthorizedConnection(
            endpoint: restartedEndpoint,
            sessionToken: restartedRendezvous.sessionToken
        )

        try await owner.send(.sessionOpen(.init(
            filePath: "/tmp/movie.mkv",
            trackID: 1,
            mediaTime: 10,
            targetLanguage: .simplifiedChinese,
            generationID: 1
        )))
        #expect(try await owner.receiveServerMessage() == .sessionState(.init(
            state: .connecting,
            bufferSeconds: 0,
            degradationReason: nil
        )))

        try await contender.send(.sessionOpen(.init(
            filePath: "/tmp/second.mkv",
            trackID: 2,
            mediaTime: 20,
            targetLanguage: .simplifiedChinese,
            generationID: 1
        )))
        guard case let .sessionError(error) = try await contender.receiveServerMessage() else {
            Issue.record("Expected session_in_use from the second client")
            return
        }
        #expect(error.code == .sessionInUse)
        #expect(!error.retryable)

        try await contender.send(.serviceShutdown)
        try await Task.sleep(for: .milliseconds(100))
        #expect(primary.isRunning)

        try await contender.close()
        for index in 0..<10 {
            let transient = try await openAuthorizedConnection(
                endpoint: restartedEndpoint,
                sessionToken: restartedRendezvous.sessionToken
            )
            try await transient.send(.sessionOpen(.init(
                filePath: "/tmp/transient-\(index).mkv",
                trackID: index,
                mediaTime: 0,
                targetLanguage: .simplifiedChinese,
                generationID: UInt64(index + 2)
            )))
            try await transient.close()
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(primary.isRunning)

        try await owner.send(.serviceShutdown)
        #expect(await waitForExit(primary))
        #expect(primary.terminationStatus == EXIT_SUCCESS)
        #expect(!FileManager.default.fileExists(atPath: rendezvousURL.path))

        try await owner.close()
    }

    @Test func idleLeaseSignalsAfterSixtySecondsWithoutClients() {
        var lease = ClientLease(idleTimeout: .seconds(60), now: .zero)
        lease.clientConnected(at: .seconds(1))
        lease.clientDisconnected(at: .seconds(10))

        #expect(!lease.shouldShutDown(at: .seconds(69)))
        #expect(lease.shouldShutDown(at: .seconds(70)))
    }

    @Test func activeSessionPreventsIdleShutdownAfterClientDisconnects() {
        var lease = ClientLease(idleTimeout: .seconds(60), now: .zero)
        lease.clientConnected(at: .seconds(1))
        lease.sessionStarted(at: .seconds(2))
        lease.clientDisconnected(at: .seconds(10))

        #expect(!lease.shouldShutDown(at: .seconds(100)))
        lease.sessionEnded(at: .seconds(101))
        #expect(!lease.shouldShutDown(at: .seconds(160)))
        #expect(lease.shouldShutDown(at: .seconds(161)))
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "sts-live-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func sidecarExecutableURL() throws -> URL {
        let executable = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        ).appending(path: ".build/debug/sts-live-sidecar")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw SidecarIntegrationTestError.executableNotFound(executable.path)
        }
        return executable
    }

    private func sidecarProcess(executableURL: URL, rendezvousURL: URL) -> Process {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["--rendezvous", rendezvousURL.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        return process
    }

    private func waitForRendezvous(at url: URL) async throws -> Rendezvous {
        for _ in 0..<200 {
            if let rendezvous = try? await RendezvousStore().read(from: url) {
                return rendezvous
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SidecarIntegrationTestError.rendezvousTimedOut
    }

    private func waitForExit(_ process: Process) async -> Bool {
        for _ in 0..<200 {
            if !process.isRunning { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return !process.isRunning
    }

    private func unauthorizedUpgradeStatus(endpoint: LoopbackEndpoint) async throws -> HTTPResponseStatus {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        do {
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { channel in
                    channel.pipeline.addHTTPClientHandlers()
                }
                .connect(host: endpoint.host, port: endpoint.port)
                .get()
            let promise = channel.eventLoop.makePromise(of: HTTPResponseStatus.self)
            try await channel.pipeline.addHandler(ResponseStatusHandler(promise: promise)).get()

            var headers = HTTPHeaders()
            headers.add(name: "Host", value: "\(endpoint.host):\(endpoint.port)")
            headers.add(name: "Connection", value: "Upgrade")
            headers.add(name: "Upgrade", value: "websocket")
            headers.add(name: "Sec-WebSocket-Version", value: "13")
            headers.add(name: "Sec-WebSocket-Key", value: "dGhlIHNhbXBsZSBub25jZQ==")
            let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/", headers: headers)

            try await channel.writeAndFlush(HTTPClientRequestPart.head(head)).get()
            try await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
            let status = try await promise.futureResult.get()
            try? await channel.close().get()
            try await group.shutdownGracefully()
            return status
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    private func openAuthorizedConnection(
        endpoint: LoopbackEndpoint,
        sessionToken: String
    ) async throws -> AuthorizedTestConnection {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let upgraded = group.next().makePromise(of: Void.self)
        let serverMessage = group.next().makePromise(of: ServerMessage.self)
        let requestHandler = AuthorizedUpgradeRequestHandler(
            sessionToken: sessionToken,
            upgraded: upgraded
        )
        let upgrader = NIOWebSocketClientUpgrader(
            upgradePipelineHandler: { channel, _ in
                channel.pipeline.addHandler(
                    ServerMessageHandler(promise: serverMessage)
                )
            }
        )
        let configuration: NIOHTTPClientUpgradeSendableConfiguration = (
            upgraders: [upgrader],
            completionHandler: { context in
                context.pipeline.removeHandler(requestHandler, promise: nil)
                upgraded.succeed()
            }
        )

        do {
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { channel in
                    channel.pipeline.addHTTPClientHandlers(
                        withClientUpgrade: configuration
                    ).flatMap {
                        channel.pipeline.addHandler(requestHandler)
                    }
                }
                .connect(host: endpoint.host, port: endpoint.port)
                .get()
            try await upgraded.futureResult.get()
            return AuthorizedTestConnection(
                channel: channel,
                group: group,
                serverMessage: serverMessage.futureResult
            )
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

private enum SidecarIntegrationTestError: Error {
    case executableNotFound(String)
    case rendezvousTimedOut
}

private final class ResponseStatusHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let promise: EventLoopPromise<HTTPResponseStatus>

    init(promise: EventLoopPromise<HTTPResponseStatus>) {
        self.promise = promise
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case let .head(head) = unwrapInboundIn(data) {
            promise.succeed(head.status)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        promise.fail(error)
        context.close(promise: nil)
    }
}

private final class AuthorizedUpgradeRequestHandler: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let sessionToken: String
    private let upgraded: EventLoopPromise<Void>

    init(sessionToken: String, upgraded: EventLoopPromise<Void>) {
        self.sessionToken = sessionToken
        self.upgraded = upgraded
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "127.0.0.1")
        headers.add(name: "Authorization", value: "Bearer \(sessionToken)")
        headers.add(name: "Content-Length", value: "0")
        let head = HTTPRequestHead(
            version: .http1_1,
            method: .GET,
            uri: "/",
            headers: headers
        )

        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case let .head(head) = unwrapInboundIn(data), head.status != .switchingProtocols {
            upgraded.fail(AuthorizedUpgradeError.rejected(head.status))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        upgraded.fail(error)
        context.fireErrorCaught(error)
    }
}

private enum AuthorizedUpgradeError: Error {
    case rejected(HTTPResponseStatus)
    case disconnectedBeforeServerMessage
}

private final class ServerMessageHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame

    private let promise: EventLoopPromise<ServerMessage>
    private var completed = false

    init(promise: EventLoopPromise<ServerMessage>) {
        self.promise = promise
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.opcode == .text else { return }
        var buffer = frame.unmaskedData
        guard
            let text = buffer.readString(length: buffer.readableBytes),
            let payload = text.data(using: .utf8)
        else {
            return
        }

        do {
            let message = try JSONDecoder.sts.decode(ServerMessage.self, from: payload)
            if !completed {
                completed = true
                promise.succeed(message)
            }
        } catch {
            if !completed {
                completed = true
                promise.fail(error)
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !completed {
            completed = true
            promise.fail(AuthorizedUpgradeError.disconnectedBeforeServerMessage)
        }
        context.fireChannelInactive()
    }
}

private struct AuthorizedTestConnection: Sendable {
    let channel: any Channel
    let group: MultiThreadedEventLoopGroup
    let serverMessage: EventLoopFuture<ServerMessage>

    func send(_ message: ClientMessage) async throws {
        let data = try JSONEncoder.sts.encode(message)
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        let frame = WebSocketFrame(
            fin: true,
            opcode: .text,
            maskKey: .random(),
            data: buffer
        )
        try await channel.writeAndFlush(frame).get()
    }

    func receiveServerMessage() async throws -> ServerMessage {
        try await serverMessage.get()
    }

    func close() async throws {
        try? await channel.close().get()
        try await group.shutdownGracefully()
    }
}
