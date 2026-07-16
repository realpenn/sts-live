import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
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
    case connectionNotFound(LoopbackConnectionID)
}

public struct LoopbackConnectionID: Hashable, Equatable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public init?(headerValue: String) {
        guard let rawValue = UUID(uuidString: headerValue) else { return nil }
        self.rawValue = rawValue
    }

    public var headerValue: String {
        rawValue.uuidString.lowercased()
    }
}

public enum LoopbackEvent: Equatable, Sendable {
    case connected(LoopbackConnectionID)
    case message(connectionID: LoopbackConnectionID, message: ClientMessage)
    case disconnected(LoopbackConnectionID)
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
    public nonisolated let events: AsyncStream<LoopbackEvent>

    private let sessionToken: String
    private let continuation: AsyncStream<LoopbackEvent>.Continuation
    private let eventEmitter: LoopbackEventEmitter
    private let registry: HTTPClientRegistry
    private let maxRequestBodyBytes: Int
    private let leaseSweepInterval: Duration
    private let childChannels = ChildChannelRegistry()
    private var leaseSweepTask: Task<Void, Never>?
    private var group: MultiThreadedEventLoopGroup?
    private var serverChannel: (any Channel)?
    private var endpoint: LoopbackEndpoint?

    public init(
        sessionToken: String,
        leaseTimeout: Duration = .seconds(5),
        pollTimeout: Duration = .seconds(20),
        leaseSweepInterval: Duration = .seconds(1),
        maxRequestBodyBytes: Int = 256 * 1_024,
        maxQueueDepth: Int = 256
    ) {
        precondition(leaseSweepInterval > .zero)
        precondition(maxRequestBodyBytes > 0)
        self.sessionToken = sessionToken
        self.leaseSweepInterval = leaseSweepInterval
        self.maxRequestBodyBytes = maxRequestBodyBytes
        registry = HTTPClientRegistry(
            leaseTimeout: leaseTimeout,
            pollTimeout: pollTimeout,
            maxQueueDepth: maxQueueDepth
        )
        let stream = AsyncStream.makeStream(of: LoopbackEvent.self)
        events = stream.stream
        continuation = stream.continuation
        eventEmitter = LoopbackEventEmitter(continuation: stream.continuation)
    }

    public func start() async throws -> LoopbackEndpoint {
        if let endpoint {
            return endpoint
        }
        guard !sessionToken.isEmpty else { throw LoopbackServerError.emptySessionToken }

        let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let sessionToken = self.sessionToken
        let eventEmitter = self.eventEmitter
        let registry = self.registry
        let maxRequestBodyBytes = self.maxRequestBodyBytes
        let childChannels = self.childChannels

        do {
            let channel = try await ServerBootstrap(group: eventLoopGroup)
                .serverChannelOption(
                    ChannelOptions.socketOption(.so_reuseaddr),
                    value: 1
                )
                .childChannelInitializer { channel in
                    childChannels.insert(channel)
                    return channel.pipeline.configureHTTPServerPipeline().flatMap {
                        channel.pipeline.addHandlers(
                            HTTPControlHandler(
                                sessionToken: sessionToken,
                                registry: registry,
                                eventEmitter: eventEmitter,
                                maxRequestBodyBytes: maxRequestBodyBytes
                            ),
                            ChildChannelLifecycleHandler(registry: childChannels)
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
            startLeaseSweep()
            return endpoint
        } catch {
            try? await eventLoopGroup.shutdownGracefully()
            throw error
        }
    }

    public func send(
        _ message: ServerMessage,
        to connectionID: LoopbackConnectionID
    ) async throws {
        do {
            try await registry.enqueue(message, for: connectionID)
        } catch HTTPClientRegistryError.clientNotFound {
            throw LoopbackServerError.connectionNotFound(connectionID)
        } catch HTTPClientRegistryError.queueOverflow {
            eventEmitter.emit(.disconnected(connectionID))
            throw HTTPClientRegistryError.queueOverflow
        }
    }

    public func stop() async throws {
        var firstError: Error?
        leaseSweepTask?.cancel()
        leaseSweepTask = nil
        await registry.stop()

        if let serverChannel {
            do {
                try await serverChannel.close().get()
            } catch {
                firstError = error
            }
        }
        serverChannel = nil
        endpoint = nil

        for channel in childChannels.channels() {
            do {
                try await channel.close().get()
            } catch {
                firstError = firstError ?? error
            }
        }
        childChannels.removeAll()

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

    private func startLeaseSweep() {
        let registry = self.registry
        let eventEmitter = self.eventEmitter
        let interval = leaseSweepInterval
        leaseSweepTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                let expired = await registry.expireInactiveClients()
                for id in expired {
                    eventEmitter.emit(.disconnected(id))
                }
            }
        }
    }
}

final class LoopbackEventEmitter: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncStream<LoopbackEvent>.Continuation
    private var connected: Set<LoopbackConnectionID> = []

    init(continuation: AsyncStream<LoopbackEvent>.Continuation) {
        self.continuation = continuation
    }

    func emit(_ event: LoopbackEvent) {
        let shouldYield = lock.withLock {
            switch event {
            case let .connected(id):
                return connected.insert(id).inserted
            case let .disconnected(id):
                return connected.remove(id) != nil
            case let .message(id, _):
                return connected.contains(id)
            }
        }
        if shouldYield { continuation.yield(event) }
    }
}

private final class ChildChannelRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [ObjectIdentifier: any Channel] = [:]

    func insert(_ channel: any Channel) {
        lock.withLock {
            values[ObjectIdentifier(channel as AnyObject)] = channel
        }
    }

    func remove(_ channel: any Channel) {
        _ = lock.withLock {
            values.removeValue(forKey: ObjectIdentifier(channel as AnyObject))
        }
    }

    func channels() -> [any Channel] {
        lock.withLock { Array(values.values) }
    }

    func removeAll() {
        lock.withLock { values.removeAll() }
    }
}

private final class ChildChannelLifecycleHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart

    private let registry: ChildChannelRegistry

    init(registry: ChildChannelRegistry) {
        self.registry = registry
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.fireChannelRead(data)
    }

    func channelInactive(context: ChannelHandlerContext) {
        registry.remove(context.channel)
        context.fireChannelInactive()
    }
}
