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

        try await RendezvousStore().write(expected, to: url)

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = attributes[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathExtension("tmp").path))
        #expect(try await RendezvousStore().read(from: url) == expected)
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
    func authenticatedWebSocketYieldsProtocolMessages() async throws {
        let server = LoopbackServer(sessionToken: "local-secret")
        var connection: AuthorizedTestConnection?

        do {
            let endpoint = try await server.start()
            let expected = ClientMessage.playerTime(.init(
                timePosition: 12.5,
                eventSequence: 41,
                generationID: 7
            ))
            let received = Task { () -> ClientMessage? in
                var iterator = server.messages.makeAsyncIterator()
                return await iterator.next()
            }

            connection = try await openAuthorizedConnectionAndSend(
                expected,
                endpoint: endpoint,
                sessionToken: "local-secret"
            )

            #expect(await received.value == expected)
            try await connection?.close()
            try await server.stop()
        } catch {
            try? await connection?.close()
            try? await server.stop()
            throw error
        }
    }

    @Test func idleLeaseSignalsAfterSixtySecondsWithoutClients() {
        var lease = ClientLease(idleTimeout: .seconds(60), now: .zero)
        lease.clientConnected(at: .seconds(1))
        lease.clientDisconnected(at: .seconds(10))

        #expect(!lease.shouldShutDown(at: .seconds(69)))
        #expect(lease.shouldShutDown(at: .seconds(70)))
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "sts-live-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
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

    private func openAuthorizedConnectionAndSend(
        _ message: ClientMessage,
        endpoint: LoopbackEndpoint,
        sessionToken: String
    ) async throws -> AuthorizedTestConnection {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let upgraded = group.next().makePromise(of: Void.self)
        let requestHandler = AuthorizedUpgradeRequestHandler(
            sessionToken: sessionToken,
            upgraded: upgraded
        )
        let upgrader = NIOWebSocketClientUpgrader(
            upgradePipelineHandler: { channel, _ in
                channel.eventLoop.makeSucceededVoidFuture()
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
            return AuthorizedTestConnection(channel: channel, group: group)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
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
}

private struct AuthorizedTestConnection: Sendable {
    let channel: any Channel
    let group: MultiThreadedEventLoopGroup

    func close() async throws {
        try await channel.close().get()
        try await group.shutdownGracefully()
    }
}
