import Foundation
import STSProtocol

public enum HTTPClientRegistryError: Error, Equatable, Sendable {
    case clientNotFound
    case duplicatePoll
    case cursorInvalid
    case queueOverflow
    case stopped
}

public struct HTTPOpenClient: Encodable, Equatable, Sendable {
    public let id: LoopbackConnectionID
    public let nextSequence: UInt64

    public init(id: LoopbackConnectionID, nextSequence: UInt64) {
        self.id = id
        self.nextSequence = nextSequence
    }

    private enum CodingKeys: String, CodingKey {
        case id = "client_id"
        case nextSequence = "next_sequence"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id.headerValue, forKey: .id)
        try container.encode(nextSequence, forKey: .nextSequence)
    }
}

public struct HTTPEvent: Codable, Equatable, Sendable {
    public let sequence: UInt64
    public let message: ServerMessage

    public init(sequence: UInt64, message: ServerMessage) {
        self.sequence = sequence
        self.message = message
    }
}

public struct HTTPEventBatch: Codable, Equatable, Sendable {
    public let events: [HTTPEvent]
    public let nextSequence: UInt64

    public init(events: [HTTPEvent], nextSequence: UInt64) {
        self.events = events
        self.nextSequence = nextSequence
    }

    private enum CodingKeys: String, CodingKey {
        case events
        case nextSequence = "next_sequence"
    }
}

public actor HTTPClientRegistry {
    public typealias Clock = @Sendable () -> Duration

    private struct PendingPoll {
        let id: UUID
        let cursor: UInt64
        let continuation: CheckedContinuation<HTTPEventBatch, any Error>
    }

    private struct ClientState {
        var events: [HTTPEvent]
        var nextSequence: UInt64
        var acknowledgedSequence: UInt64
        var lastActivity: Duration
        var pendingPoll: PendingPoll?
    }

    private let clock: Clock
    private let leaseTimeout: Duration
    private let pollTimeout: Duration
    private let maxQueueDepth: Int
    private var clients: [LoopbackConnectionID: ClientState] = [:]
    private var terminalErrors: [LoopbackConnectionID: HTTPClientRegistryError] = [:]
    private var isStopped = false

    public init(
        clock: @escaping Clock = { SystemMonotonicClock().now },
        leaseTimeout: Duration = .seconds(5),
        pollTimeout: Duration = .seconds(20),
        maxQueueDepth: Int = 256
    ) {
        precondition(leaseTimeout > .zero)
        precondition(pollTimeout > .zero)
        precondition(maxQueueDepth > 0)
        self.clock = clock
        self.leaseTimeout = leaseTimeout
        self.pollTimeout = pollTimeout
        self.maxQueueDepth = maxQueueDepth
    }

    public func openClient() -> HTTPOpenClient {
        let id = LoopbackConnectionID()
        clients[id] = ClientState(
            events: [],
            nextSequence: 0,
            acknowledgedSequence: 0,
            lastActivity: clock(),
            pendingPoll: nil
        )
        return HTTPOpenClient(id: id, nextSequence: 0)
    }

    public func recordActivity(for id: LoopbackConnectionID) throws {
        var client = try activeClient(for: id)
        client.lastActivity = clock()
        clients[id] = client
    }

    public func closeClient(_ id: LoopbackConnectionID) throws {
        if let terminal = terminalErrors[id] {
            throw terminal
        }
        guard let client = clients.removeValue(forKey: id) else {
            throw HTTPClientRegistryError.clientNotFound
        }
        client.pendingPoll?.continuation.resume(throwing: HTTPClientRegistryError.clientNotFound)
    }

    public func enqueue(
        _ message: ServerMessage,
        for id: LoopbackConnectionID
    ) throws {
        var client = try activeClient(for: id)
        let unacknowledgedCount = client.events.count {
            $0.sequence > client.acknowledgedSequence
        }
        guard unacknowledgedCount < maxQueueDepth else {
            terminate(id, error: .queueOverflow)
            throw HTTPClientRegistryError.queueOverflow
        }

        client.nextSequence += 1
        client.events.append(HTTPEvent(sequence: client.nextSequence, message: message))

        if let pending = client.pendingPoll {
            client.pendingPoll = nil
            client.lastActivity = clock()
            let batch = batch(for: client, after: pending.cursor)
            clients[id] = client
            pending.continuation.resume(returning: batch)
        } else {
            clients[id] = client
        }
    }

    public func events(
        for id: LoopbackConnectionID,
        after cursor: UInt64
    ) async throws -> HTTPEventBatch {
        if isStopped { throw HTTPClientRegistryError.stopped }
        var client = try activeClient(for: id)

        guard client.pendingPoll == nil else {
            terminate(id, error: .duplicatePoll)
            throw HTTPClientRegistryError.duplicatePoll
        }
        guard isValid(cursor: cursor, for: client) else {
            terminate(id, error: .cursorInvalid)
            throw HTTPClientRegistryError.cursorInvalid
        }

        if cursor > client.acknowledgedSequence {
            client.acknowledgedSequence = cursor
            client.events.removeAll { $0.sequence < cursor }
        }
        client.lastActivity = clock()

        let immediate = batch(for: client, after: cursor)
        if !immediate.events.isEmpty {
            clients[id] = client
            return immediate
        }

        let pollID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                client.pendingPoll = PendingPoll(
                    id: pollID,
                    cursor: cursor,
                    continuation: continuation
                )
                clients[id] = client
                let timeout = pollTimeout
                Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    await self?.finishPoll(id: id, pollID: pollID)
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPoll(id: id, pollID: pollID)
            }
        }
    }

    public func expireInactiveClients() -> [LoopbackConnectionID] {
        let now = clock()
        let expired = clients.compactMap { entry -> LoopbackConnectionID? in
            let (id, client) = entry
            guard
                client.pendingPoll == nil,
                now - client.lastActivity >= leaseTimeout
            else {
                return nil
            }
            return id
        }

        for id in expired {
            if let client = clients.removeValue(forKey: id) {
                client.pendingPoll?.continuation.resume(
                    throwing: HTTPClientRegistryError.clientNotFound
                )
            }
        }
        return expired.sorted { $0.headerValue < $1.headerValue }
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        let continuations = clients.values.compactMap(\.pendingPoll?.continuation)
        clients.removeAll()
        terminalErrors.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: HTTPClientRegistryError.stopped)
        }
    }

    private func activeClient(for id: LoopbackConnectionID) throws -> ClientState {
        if isStopped { throw HTTPClientRegistryError.stopped }
        if let terminal = terminalErrors[id] { throw terminal }
        guard let client = clients[id] else {
            throw HTTPClientRegistryError.clientNotFound
        }
        return client
    }

    private func isValid(cursor: UInt64, for client: ClientState) -> Bool {
        guard cursor <= client.nextSequence else { return false }
        guard let earliest = client.events.first?.sequence else {
            return cursor == client.nextSequence
        }
        return cursor >= earliest - 1
    }

    private func batch(for client: ClientState, after cursor: UInt64) -> HTTPEventBatch {
        let events = client.events.filter { $0.sequence > cursor }
        return HTTPEventBatch(
            events: events,
            nextSequence: events.last?.sequence ?? cursor
        )
    }

    private func finishPoll(id: LoopbackConnectionID, pollID: UUID) {
        guard
            var client = clients[id],
            let pending = client.pendingPoll,
            pending.id == pollID
        else {
            return
        }

        client.pendingPoll = nil
        client.lastActivity = clock()
        clients[id] = client
        pending.continuation.resume(
            returning: HTTPEventBatch(events: [], nextSequence: pending.cursor)
        )
    }

    private func cancelPoll(id: LoopbackConnectionID, pollID: UUID) {
        guard
            var client = clients[id],
            let pending = client.pendingPoll,
            pending.id == pollID
        else {
            return
        }
        client.pendingPoll = nil
        clients[id] = client
        pending.continuation.resume(throwing: CancellationError())
    }

    private func terminate(
        _ id: LoopbackConnectionID,
        error: HTTPClientRegistryError
    ) {
        let client = clients.removeValue(forKey: id)
        terminalErrors[id] = error
        client?.pendingPoll?.continuation.resume(throwing: error)
    }
}
