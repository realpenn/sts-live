import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import STSProtocol

public struct LoopbackEndpoint: Equatable, Sendable {
    public let host: String
    public let port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }
}

public enum LoopbackServerError: Error, Equatable, Sendable {
    case emptySessionToken
    case invalidBoundAddress
}

public enum LocalAuthorization {
    public static func accepts(header: String?, sessionToken: String) -> Bool {
        guard
            !sessionToken.isEmpty,
            let header,
            header.hasPrefix("Bearer ")
        else {
            return false
        }

        let candidate = String(header.dropFirst("Bearer ".count))
        return constantTimeEquals(candidate, sessionToken)
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        let count = max(left.count, right.count)
        var difference = left.count ^ right.count

        for index in 0..<count {
            let leftByte = index < left.count ? left[index] : 0
            let rightByte = index < right.count ? right[index] : 0
            difference |= Int(leftByte ^ rightByte)
        }

        return difference == 0
    }
}

public actor LoopbackServer {
    public nonisolated let messages: AsyncStream<ClientMessage>

    private let sessionToken: String
    private let continuation: AsyncStream<ClientMessage>.Continuation
    private var group: MultiThreadedEventLoopGroup?
    private var serverChannel: (any Channel)?
    private var endpoint: LoopbackEndpoint?

    public init(sessionToken: String) {
        self.sessionToken = sessionToken
        let stream = AsyncStream.makeStream(
            of: ClientMessage.self,
            bufferingPolicy: .bufferingNewest(64)
        )
        messages = stream.stream
        continuation = stream.continuation
    }

    public func start() async throws -> LoopbackEndpoint {
        if let endpoint {
            return endpoint
        }
        guard !sessionToken.isEmpty else { throw LoopbackServerError.emptySessionToken }

        let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let sessionToken = self.sessionToken
        let continuation = self.continuation
        let fallbackHandlerName = "sts-http-fallback"

        let upgrader = NIOWebSocketServerUpgrader(
            shouldUpgrade: { channel, request in
                let authorized = LocalAuthorization.accepts(
                    header: request.headers.first(name: "Authorization"),
                    sessionToken: sessionToken
                )
                return channel.eventLoop.makeSucceededFuture(authorized ? HTTPHeaders() : nil)
            },
            upgradePipelineHandler: { channel, _ in
                channel.pipeline.removeHandler(name: fallbackHandlerName).flatMap {
                    channel.pipeline.addHandler(
                        ClientMessageWebSocketHandler(continuation: continuation)
                    )
                }
            }
        )
        let upgradeConfiguration: NIOHTTPServerUpgradeSendableConfiguration = (
            upgraders: [upgrader],
            completionHandler: { _ in }
        )

        do {
            let channel = try await ServerBootstrap(group: eventLoopGroup)
                .serverChannelOption(
                    ChannelOptions.socketOption(.so_reuseaddr),
                    value: 1
                )
                .childChannelInitializer { channel in
                    channel.pipeline.configureHTTPServerPipeline(
                        withServerUpgrade: upgradeConfiguration
                    ).flatMap {
                        channel.pipeline.addHandler(
                            HTTPFallbackHandler(sessionToken: sessionToken),
                            name: fallbackHandlerName
                        )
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
                address.ipAddress == "127.0.0.1",
                let port = address.port
            else {
                try await channel.close().get()
                try await eventLoopGroup.shutdownGracefully()
                throw LoopbackServerError.invalidBoundAddress
            }

            let endpoint = LoopbackEndpoint(host: "127.0.0.1", port: port)
            group = eventLoopGroup
            serverChannel = channel
            self.endpoint = endpoint
            return endpoint
        } catch {
            try? await eventLoopGroup.shutdownGracefully()
            throw error
        }
    }

    public func stop() async throws {
        var firstError: Error?

        if let serverChannel {
            do {
                try await serverChannel.close().get()
            } catch {
                firstError = error
            }
        }
        serverChannel = nil
        endpoint = nil

        if let group {
            do {
                try await group.shutdownGracefully()
            } catch {
                firstError = firstError ?? error
            }
        }
        group = nil
        continuation.finish()

        if let firstError {
            throw firstError
        }
    }
}

private final class HTTPFallbackHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let sessionToken: String
    private var responseStatus = HTTPResponseStatus.notFound

    init(sessionToken: String) {
        self.sessionToken = sessionToken
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(request):
            responseStatus = LocalAuthorization.accepts(
                header: request.headers.first(name: "Authorization"),
                sessionToken: sessionToken
            ) ? .upgradeRequired : .unauthorized

        case .body:
            break

        case .end:
            var headers = HTTPHeaders()
            headers.add(name: "Content-Length", value: "0")
            headers.add(name: "Connection", value: "close")
            let head = HTTPResponseHead(
                version: .http1_1,
                status: responseStatus,
                headers: headers
            )
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(.end(nil))).flatMap {
                channel.close()
            }
            .whenFailure { _ in }
        }
    }
}

private final class ClientMessageWebSocketHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let continuation: AsyncStream<ClientMessage>.Continuation

    init(continuation: AsyncStream<ClientMessage>.Continuation) {
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)

        switch frame.opcode {
        case .text:
            var buffer = frame.unmaskedData
            guard
                let text = buffer.readString(length: buffer.readableBytes),
                let payload = text.data(using: .utf8),
                let message = try? JSONDecoder.sts.decode(ClientMessage.self, from: payload)
            else {
                context.close(promise: nil)
                return
            }
            continuation.yield(message)

        case .ping:
            let pong = WebSocketFrame(
                fin: true,
                opcode: .pong,
                data: frame.unmaskedData
            )
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)

        case .connectionClose:
            context.close(promise: nil)

        default:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
