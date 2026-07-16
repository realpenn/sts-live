import Foundation
import STSProtocol
import STSService
import Testing

@Suite("HTTPClientRegistryTests", .serialized)
struct HTTPClientRegistryTests {
    @Test func duplicateCursorReplaysTheSameEvent() async throws {
        let clock = ManualRegistryClock()
        let registry = HTTPClientRegistry(clock: { clock.now })
        let client = await registry.openClient()
        let message = ServerMessage.sessionReady(.init(
            playableStart: 12,
            coverageEnd: 20,
            generationID: 1
        ))

        try await registry.enqueue(message, for: client.id)
        let first = try await registry.events(for: client.id, after: 0)
        let replay = try await registry.events(for: client.id, after: 0)

        #expect(first == replay)
        #expect(first.events.map(\.sequence) == [1])
        #expect(first.events.map(\.message) == [message])
        #expect(first.nextSequence == 1)
    }

    @Test func acknowledgedCursorKeepsOnlyOneReplayBoundary() async throws {
        let registry = HTTPClientRegistry(pollTimeout: .milliseconds(10))
        let client = await registry.openClient()

        for generation in 1...3 {
            try await registry.enqueue(
                .sessionReady(.init(
                    playableStart: 0,
                    coverageEnd: 8,
                    generationID: UInt64(generation)
                )),
                for: client.id
            )
        }

        _ = try await registry.events(for: client.id, after: 3)
        await #expect(throws: HTTPClientRegistryError.cursorInvalid) {
            _ = try await registry.events(for: client.id, after: 0)
        }
    }

    @Test func onlyOneLongPollMayBeInFlight() async throws {
        let registry = HTTPClientRegistry(pollTimeout: .seconds(30))
        let client = await registry.openClient()
        let firstPoll = Task {
            try await registry.events(for: client.id, after: 0)
        }
        await Task.yield()

        await #expect(throws: HTTPClientRegistryError.duplicatePoll) {
            _ = try await registry.events(for: client.id, after: 0)
        }
        await #expect(throws: HTTPClientRegistryError.duplicatePoll) {
            _ = try await firstPoll.value
        }
    }

    @Test func longPollReturnsWhenAnEventArrives() async throws {
        let registry = HTTPClientRegistry(pollTimeout: .seconds(30))
        let client = await registry.openClient()
        let poll = Task {
            try await registry.events(for: client.id, after: 0)
        }
        await Task.yield()

        let message = ServerMessage.sessionState(.init(
            state: .prebuffering,
            bufferSeconds: 0,
            degradationReason: nil
        ))
        try await registry.enqueue(message, for: client.id)

        let batch = try await poll.value
        #expect(batch.events.map(\.message) == [message])
        #expect(batch.nextSequence == 1)
    }

    @Test func emptyLongPollTimesOutWithoutLosingTheLease() async throws {
        let clock = ManualRegistryClock()
        let registry = HTTPClientRegistry(
            clock: { clock.now },
            leaseTimeout: .seconds(5),
            pollTimeout: .milliseconds(10)
        )
        let client = await registry.openClient()

        let poll = Task {
            try await registry.events(for: client.id, after: 0)
        }
        await Task.yield()
        clock.advance(by: .seconds(10))
        #expect(await registry.expireInactiveClients().isEmpty)
        let batch = try await poll.value
        #expect(batch == HTTPEventBatch(events: [], nextSequence: 0))
    }

    @Test func inactiveClientExpiresAfterFiveSecondsButActivityRenewsIt() async throws {
        let clock = ManualRegistryClock()
        let registry = HTTPClientRegistry(
            clock: { clock.now },
            leaseTimeout: .seconds(5),
            pollTimeout: .milliseconds(10)
        )
        let client = await registry.openClient()

        clock.advance(by: .seconds(4))
        try await registry.recordActivity(for: client.id)
        clock.advance(by: .seconds(4))
        #expect(await registry.expireInactiveClients().isEmpty)

        clock.advance(by: .seconds(1))
        #expect(await registry.expireInactiveClients() == [client.id])
        await #expect(throws: HTTPClientRegistryError.clientNotFound) {
            try await registry.recordActivity(for: client.id)
        }
    }

    @Test func closingAClientCompletesItsPollAndRemovesTheLease() async throws {
        let registry = HTTPClientRegistry(pollTimeout: .seconds(30))
        let client = await registry.openClient()
        let poll = Task {
            try await registry.events(for: client.id, after: 0)
        }
        await Task.yield()

        try await registry.closeClient(client.id)
        await #expect(throws: HTTPClientRegistryError.clientNotFound) {
            _ = try await poll.value
        }
        await #expect(throws: HTTPClientRegistryError.clientNotFound) {
            try await registry.closeClient(client.id)
        }
    }

    @Test func queueOverflowTerminatesTheClient() async throws {
        let registry = HTTPClientRegistry(maxQueueDepth: 2)
        let client = await registry.openClient()
        let message = ServerMessage.sessionState(.init(
            state: .prebuffering,
            bufferSeconds: 0,
            degradationReason: nil
        ))

        try await registry.enqueue(message, for: client.id)
        try await registry.enqueue(message, for: client.id)
        await #expect(throws: HTTPClientRegistryError.queueOverflow) {
            try await registry.enqueue(message, for: client.id)
        }
        await #expect(throws: HTTPClientRegistryError.queueOverflow) {
            _ = try await registry.events(for: client.id, after: 0)
        }
    }

    @Test func stopCompletesOutstandingPolls() async throws {
        let registry = HTTPClientRegistry(pollTimeout: .seconds(30))
        let client = await registry.openClient()
        let poll = Task {
            try await registry.events(for: client.id, after: 0)
        }
        await Task.yield()

        await registry.stop()
        await #expect(throws: HTTPClientRegistryError.stopped) {
            _ = try await poll.value
        }
    }
}

private final class ManualRegistryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Duration = .zero

    var now: Duration {
        lock.withLock { value }
    }

    func advance(by duration: Duration) {
        lock.withLock { value += duration }
    }
}
