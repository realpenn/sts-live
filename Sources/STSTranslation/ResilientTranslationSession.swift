import Foundation
import STSCore

typealias CapacityRecoveryTriggerExecutor = @Sendable (
    _ operation: @escaping @Sendable () async -> Void
) async -> Void

public enum TranslationRecoveryEvent: Equatable, Sendable {
    case reconnecting(attempt: Int, retryDelay: Duration?)
    case reconnected
    case protectivePauseRequested
    case originalAudioDegradation
}

public struct TranslationEngineCandidateRequest: Equatable, Sendable {
    public let sessionID: UUID
    public let configuration: TranslationConfiguration
    public let resumeHandle: String?

    public init(
        sessionID: UUID,
        configuration: TranslationConfiguration,
        resumeHandle: String?
    ) {
        self.sessionID = sessionID
        self.configuration = configuration
        self.resumeHandle = resumeHandle
    }
}

public struct TranslationHandoffWatermark: Equatable, Sendable {
    public let responseSequence: UInt64
    public let emittedEventCount: UInt64

    public init(responseSequence: UInt64, emittedEventCount: UInt64) {
        self.responseSequence = responseSequence
        self.emittedEventCount = emittedEventCount
    }
}

/// A single linearized view of activity already published by a candidate source.
public struct TranslationEngineCandidateActivitySnapshot: Equatable, Sendable {
    /// The absolute event count, including the predecessor checkpoint count.
    public let emittedEventCount: UInt64
    /// Whether `events()` finished normally or by throwing before this snapshot.
    public let streamTerminated: Bool

    public init(emittedEventCount: UInt64, streamTerminated: Bool) {
        self.emittedEventCount = emittedEventCount
        self.streamTerminated = streamTerminated
    }
}

public struct TranslationEngineCandidate: Sendable {
    let engine: any TranslationEngine
    private let activitySnapshotProvider:
        @Sendable () async -> TranslationEngineCandidateActivitySnapshot
    private let preparation: CandidatePreparation

    /// Creates a promotable engine candidate.
    ///
    /// `currentActivitySnapshot` must take one linearized source snapshot. Its
    /// event count is absolute and monotonically includes any predecessor
    /// checkpoint count; `streamTerminated` is true when `events()` finished
    /// normally or by throwing before that same snapshot point.
    public init(
        engine: any TranslationEngine,
        currentActivitySnapshot: @escaping @Sendable () async
            -> TranslationEngineCandidateActivitySnapshot,
        prepareForPromotion: @escaping @Sendable (UInt64) async -> TranslationHandoffWatermark,
        commitPromotion: @escaping @Sendable () async -> Void = {},
        cancelPromotion: @escaping @Sendable () async -> Void = {}
    ) {
        self.engine = engine
        activitySnapshotProvider = currentActivitySnapshot
        preparation = CandidatePreparation(
            prepare: prepareForPromotion,
            commit: commitPromotion,
            cancel: cancelPromotion
        )
    }

    func prepareForPromotion(
        afterResponseSequence sequence: UInt64
    ) async -> TranslationHandoffWatermark {
        await preparation.run(afterResponseSequence: sequence)
    }

    func commitPromotion() async {
        await preparation.commit()
    }

    func cancelPromotion() async {
        await preparation.cancel()
    }

    func currentActivitySnapshot() async -> TranslationEngineCandidateActivitySnapshot {
        await activitySnapshotProvider()
    }
}

public protocol TranslationEngineFactory: Sendable {
    func makeCandidate(
        _ request: TranslationEngineCandidateRequest
    ) async throws -> TranslationEngineCandidate
}

public protocol ResilientSessionClock: Sendable {
    var now: Duration { get async }
    func sleep(until deadline: Duration) async throws
}

public struct ContinuousResilientSessionClock: ResilientSessionClock {
    private let clock: ContinuousClock
    private let origin: ContinuousClock.Instant

    public init() {
        let clock = ContinuousClock()
        self.clock = clock
        origin = clock.now
    }

    public var now: Duration {
        origin.duration(to: clock.now)
    }

    public func sleep(until deadline: Duration) async throws {
        try await clock.sleep(until: origin.advanced(by: deadline))
    }
}

public actor ResilientTranslationSession: TranslationEngine {
    public static let proactiveRotationInterval: Duration = .seconds(9 * 60)
    public static let maximumResumeHandleAge: Duration = .seconds(2 * 60 * 60)
    public static let protectivePauseCoverageSeconds = 3.0
    public static let failureBudget: Duration = .seconds(15)
    public static let candidateSetupTimeout: Duration = .seconds(30)

    private nonisolated let eventStream: AsyncThrowingStream<TranslationEvent, Error>
    private let continuation: AsyncThrowingStream<TranslationEvent, Error>.Continuation
    private let factory: any TranslationEngineFactory
    private let clock: any ResilientSessionClock
    private let rotationInterval: Duration
    private let candidateSetupTimeout: Duration
    private let backoff: ReconnectBackoff
    private let capacityRecoveryTriggerExecutor: CapacityRecoveryTriggerExecutor
    private let sessionID = UUID()

    private var configuration: TranslationConfiguration?
    private var terminated = false
    private var lifecycle: UInt64 = 0
    private var nextConnectionID: UInt64 = 0
    private var active: ActiveConnection?
    private var unhealthyConnectionIDs: Set<UInt64> = []
    private var installingConnectionID: UInt64?
    private var eventTasks: [UInt64: Task<Void, Never>] = [:]
    private var rotationTimerTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var failureDeadlineTask: Task<Void, Never>?
    private var nextRecoveryID: UInt64 = 0
    private var recoveryID: UInt64?
    private var recoveryReason: RecoveryReason?
    private var failureStartedAt: Duration?
    private var coverage: BufferCoverage?
    private var requestedProtectivePause = false
    private var emittedOriginalDegradation = false
    private var latestHandle: StoredResumeHandle?
    private var replayLedger: InputReplayLedger
    private var replayReservationQueue: [ReplayReservationRequest] = []
    private var pendingCapacityRecoveryTrigger: CapacityRecoveryTrigger?
    private var recoveryReplayCursor: RecoveryReplayCursor?

    private var highestResponseSequence: UInt64 = 0
    private var highestCompletedResponseSequence: UInt64 = 0
    private var receivedEventCount: UInt64 = 0
    private var processedEventCount: UInt64 = 0
    private var processedStreamTerminationConnectionIDs: Set<UInt64> = []
    private var currentSequenceEvents: [TranslationEvent] = []
    private var pendingResponseEvents: [UInt64: [TranslationEvent]] = [:]

    private var promotionPending = false
    private var inFlightSends = 0
    private var sendDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var handoffDrainWaiters: [HandoffDrainWaiter] = []
    private var candidateDrainWaiters: [CandidateDrainWaiter] = []

    public init(
        factory: any TranslationEngineFactory,
        clock: any ResilientSessionClock = ContinuousResilientSessionClock()
    ) {
        self.factory = factory
        self.clock = clock
        rotationInterval = Self.proactiveRotationInterval
        candidateSetupTimeout = Self.candidateSetupTimeout
        backoff = ReconnectBackoff()
        capacityRecoveryTriggerExecutor = { operation in await operation() }
        replayLedger = InputReplayLedger()
        let pair = AsyncThrowingStream.makeStream(of: TranslationEvent.self)
        eventStream = pair.stream
        continuation = pair.continuation
    }

    init(
        factory: any TranslationEngineFactory,
        clock: any ResilientSessionClock,
        rotationInterval: Duration,
        candidateSetupTimeout: Duration = ResilientTranslationSession.candidateSetupTimeout,
        replayLedgerMaximumBytes: Int = InputReplayLedger.productionMaximumBytes,
        replayLedgerMaximumCommands: Int = InputReplayLedger.productionMaximumCommands,
        capacityRecoveryTriggerExecutor: @escaping CapacityRecoveryTriggerExecutor = {
            operation in await operation()
        }
    ) {
        self.factory = factory
        self.clock = clock
        self.rotationInterval = rotationInterval
        self.candidateSetupTimeout = candidateSetupTimeout
        backoff = ReconnectBackoff()
        self.capacityRecoveryTriggerExecutor = capacityRecoveryTriggerExecutor
        replayLedger = InputReplayLedger(
            maximumBytes: replayLedgerMaximumBytes,
            maximumCommands: replayLedgerMaximumCommands
        )
        let pair = AsyncThrowingStream.makeStream(of: TranslationEvent.self)
        eventStream = pair.stream
        continuation = pair.continuation
    }

    public nonisolated func events() -> AsyncThrowingStream<TranslationEvent, Error> {
        eventStream
    }

    public func open(_ configuration: TranslationConfiguration) async throws {
        guard !terminated, self.configuration == nil else {
            throw TranslationEngineError.setupRejected
        }
        lifecycle &+= 1
        let expectedLifecycle = lifecycle
        let candidate = try await makeCandidate(TranslationEngineCandidateRequest(
            sessionID: sessionID,
            configuration: configuration,
            resumeHandle: nil
        ))
        guard lifecycle == expectedLifecycle, self.configuration == nil else {
            await candidate.engine.close()
            throw TranslationEngineError.setupRejected
        }

        self.configuration = configuration
        highestResponseSequence = 0
        highestCompletedResponseSequence = 0
        receivedEventCount = 0
        processedEventCount = 0
        processedStreamTerminationConnectionIDs.removeAll(keepingCapacity: true)
        currentSequenceEvents.removeAll(keepingCapacity: true)
        pendingResponseEvents.removeAll(keepingCapacity: true)
        latestHandle = nil
        replayLedger.removeAll()
        recoveryReplayCursor = nil
        coverage = nil
        do {
            _ = try await install(
                candidate,
                lifecycle: expectedLifecycle,
                recoveryReplayCursor: nil
            )
        } catch {
            self.configuration = nil
            throw error
        }
        continuation.yield(.session(
            generationID: configuration.generationID,
            .setupComplete
        ))
    }

    public func sendAudio(_ chunk: TranslationInput) async throws {
        guard let configuration, chunk.generationID == configuration.generationID else {
            throw configuration == nil
                ? TranslationEngineError.notOpen
                : TranslationEngineError.generationMismatch
        }

        let expectedLifecycle = lifecycle
        let submission = try await reserveReplayCommand(
            .audio(chunk),
            generationID: configuration.generationID,
            lifecycle: expectedLifecycle
        )
        do {
            try Task.checkCancellation()
            try await submission.connection.candidate.engine.sendAudio(chunk)
            let releasedCapacity = replayLedger.finish(
                submission.reservation,
                succeeded: true
            )
            sendFinished()
            pruneReplayLedger(capacityReleased: releasedCapacity)
        } catch {
            let releasedCapacity = replayLedger.finish(
                submission.reservation,
                succeeded: false
            )
            sendFinished()
            pruneReplayLedger(capacityReleased: releasedCapacity)
            if error is CancellationError { throw error }
            if self.active?.id == submission.connection.id {
                await startRecovery(for: .fault)
            }
            throw error
        }
    }

    public func endStream() async throws {
        guard let configuration else { throw TranslationEngineError.notOpen }
        let expectedLifecycle = lifecycle
        let submission = try await reserveReplayCommand(
            .endStream,
            generationID: configuration.generationID,
            lifecycle: expectedLifecycle
        )
        do {
            try Task.checkCancellation()
            try await submission.connection.candidate.engine.endStream()
            let releasedCapacity = replayLedger.finish(
                submission.reservation,
                succeeded: true
            )
            sendFinished()
            pruneReplayLedger(capacityReleased: releasedCapacity)
        } catch {
            let releasedCapacity = replayLedger.finish(
                submission.reservation,
                succeeded: false
            )
            sendFinished()
            pruneReplayLedger(capacityReleased: releasedCapacity)
            if error is CancellationError { throw error }
            if self.active?.id == submission.connection.id {
                await startRecovery(for: .fault)
            }
            throw error
        }
    }

    public func resume(handle: String) async throws {
        guard
            !handle.isEmpty,
            let configuration,
            let predecessor = active,
            recoveryID == nil
        else {
            throw configuration == nil
                ? TranslationEngineError.notOpen
                : TranslationEngineError.setupRejected
        }

        let expectedLifecycle = lifecycle
        guard let storedHandle = await validatedResumeHandle(
            value: handle,
            generationID: configuration.generationID,
            lifecycle: expectedLifecycle
        ), recoveryID == nil else {
            throw TranslationEngineError.setupRejected
        }

        nextRecoveryID &+= 1
        let id = nextRecoveryID
        recoveryID = id
        let replayCursor = RecoveryReplayCursor(
            recoveryID: id,
            predecessorConnectionID: predecessor.id,
            handle: storedHandle
        )
        recoveryReplayCursor = replayCursor
        pruneReplayLedger()
        do {
            let candidate = try await makeCandidate(TranslationEngineCandidateRequest(
                sessionID: sessionID,
                configuration: configuration,
                resumeHandle: storedHandle.value
            ))
            guard await validatedRecoveryReplayCursor(
                replayCursor,
                lifecycle: expectedLifecycle
            ) else {
                await candidate.engine.close()
                throw TranslationEngineError.setupRejected
            }
            let installedConnectionID = try await install(
                candidate,
                lifecycle: expectedLifecycle,
                recoveryReplayCursor: replayCursor
            )
            guard finishRecovery(
                id: id,
                generationID: configuration.generationID,
                installedConnectionID: installedConnectionID
            ) else {
                throw TranslationEngineError.setupRejected
            }
        } catch {
            await explicitRecoveryFailed(
                id: id,
                lifecycle: expectedLifecycle,
                generationID: configuration.generationID
            )
            throw error
        }
    }

    public func close() async {
        guard !terminated else { return }
        terminated = true
        lifecycle &+= 1
        recoveryID = nil
        recoveryReason = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        failureDeadlineTask?.cancel()
        failureDeadlineTask = nil
        rotationTimerTask?.cancel()
        rotationTimerTask = nil

        promotionPending = false
        let closing = active
        active = nil
        unhealthyConnectionIDs.removeAll(keepingCapacity: true)
        installingConnectionID = nil
        for task in eventTasks.values { task.cancel() }
        eventTasks.removeAll()
        let generationID = configuration?.generationID
        configuration = nil
        latestHandle = nil
        replayLedger.removeAll()
        recoveryReplayCursor = nil
        failReplayReservationQueue(with: TranslationEngineError.notOpen)
        failureStartedAt = nil
        requestedProtectivePause = false
        emittedOriginalDegradation = false
        currentSequenceEvents.removeAll()
        pendingResponseEvents.removeAll()
        highestCompletedResponseSequence = 0
        receivedEventCount = 0
        processedEventCount = 0
        processedStreamTerminationConnectionIDs.removeAll(keepingCapacity: true)
        let drainWaiters = handoffDrainWaiters
        handoffDrainWaiters.removeAll()
        drainWaiters.forEach { $0.continuation.resume() }
        let candidateWaiters = candidateDrainWaiters
        candidateDrainWaiters.removeAll()
        candidateWaiters.forEach { $0.continuation.resume() }
        if let closing { await closing.candidate.engine.close() }
        if let generationID {
            continuation.yield(.session(generationID: generationID, .closed))
        }
        continuation.finish()
    }

    public func updateBufferCoverage(_ coverage: BufferCoverage) {
        self.coverage = coverage
        emitProtectivePauseIfNeeded()
    }

    private func install(
        _ candidate: TranslationEngineCandidate,
        lifecycle expectedLifecycle: UInt64,
        recoveryReplayCursor expectedReplayCursor: RecoveryReplayCursor?
    ) async throws -> UInt64 {
        promotionPending = true
        await waitForSendsToDrain()
        guard lifecycle == expectedLifecycle, configuration != nil else {
            finishPromotion()
            await candidate.engine.close()
            throw TranslationEngineError.setupRejected
        }

        let old = active
        if old != nil {
            guard let expectedReplayCursor, await validatedRecoveryReplayCursor(
                expectedReplayCursor,
                lifecycle: expectedLifecycle
            ) else {
                finishPromotion()
                await candidate.engine.close()
                throw TranslationEngineError.setupRejected
            }
        }
        let startingReplayFloor = highestResponseSequence
        let handoffWatermark = await candidate.prepareForPromotion(
            afterResponseSequence: startingReplayFloor
        )
        guard lifecycle == expectedLifecycle, configuration != nil else {
            finishPromotion()
            await candidate.cancelPromotion()
            await candidate.engine.close()
            throw TranslationEngineError.setupRejected
        }
        if let old {
            await waitForPredecessorDrain(
                connectionID: old.id,
                through: handoffWatermark
            )
            guard
                lifecycle == expectedLifecycle,
                configuration != nil,
                active?.id == old.id
            else {
                finishPromotion()
                await candidate.cancelPromotion()
                await candidate.engine.close()
                throw TranslationEngineError.setupRejected
            }
        }

        let replayFloor = highestResponseSequence
        let replayEventsAtFloor = currentSequenceEvents

        let promotionTime = await clock.now
        let rotationDeadline = promotionTime + rotationInterval
        guard
            lifecycle == expectedLifecycle,
            configuration != nil,
            old == nil || validatedRecoveryReplayCursor(
                expectedReplayCursor,
                at: promotionTime,
                lifecycle: expectedLifecycle
            )
        else {
            finishPromotion()
            await candidate.cancelPromotion()
            await candidate.engine.close()
            throw TranslationEngineError.setupRejected
        }

        if let expectedReplayCursor {
            do {
                try await replayInputCommands(
                    replayLedger.successfulCommands(
                        after: expectedReplayCursor.handle.inputCheckpoint
                    ),
                    to: candidate
                )
            } catch {
                finishPromotion()
                await candidate.cancelPromotion()
                await candidate.engine.close()
                throw error
            }
            guard validatedRecoveryReplayCursor(
                expectedReplayCursor,
                at: promotionTime,
                lifecycle: expectedLifecycle
            ) else {
                finishPromotion()
                await candidate.cancelPromotion()
                await candidate.engine.close()
                throw TranslationEngineError.setupRejected
            }
        }

        await candidate.commitPromotion()
        guard lifecycle == expectedLifecycle, configuration != nil else {
            finishPromotion()
            await candidate.engine.close()
            throw TranslationEngineError.setupRejected
        }

        nextConnectionID &+= 1
        let connection = ActiveConnection(
            id: nextConnectionID,
            candidate: candidate,
            replayFloor: replayFloor,
            remainingReplayEventsAtFloor: replayEventsAtFloor
        )
        active = connection
        installingConnectionID = old == nil ? nil : connection.id
        startEventTask(for: connection, lifecycle: expectedLifecycle)
        scheduleRotation(
            for: connection.id,
            lifecycle: expectedLifecycle,
            deadline: rotationDeadline
        )
        finishPromotion()

        if let old {
            eventTasks.removeValue(forKey: old.id)?.cancel()
            await old.candidate.engine.close()
            guard
                lifecycle == expectedLifecycle,
                configuration != nil,
                active?.id == connection.id
            else {
                throw TranslationEngineError.setupRejected
            }
            unhealthyConnectionIDs.remove(old.id)
            processedStreamTerminationConnectionIDs.remove(old.id)
            let activitySnapshot = await candidate.currentActivitySnapshot()
            await waitForCandidateDrain(
                connectionID: connection.id,
                through: activitySnapshot,
                lifecycle: expectedLifecycle
            )
            guard
                lifecycle == expectedLifecycle,
                configuration != nil,
                active?.id == connection.id,
                !unhealthyConnectionIDs.contains(connection.id)
            else {
                throw TranslationEngineError.setupRejected
            }
            if installingConnectionID == connection.id {
                installingConnectionID = nil
            }
        }
        return connection.id
    }

    private func startEventTask(
        for connection: ActiveConnection,
        lifecycle expectedLifecycle: UInt64
    ) {
        let stream = connection.candidate.engine.events()
        eventTasks[connection.id] = Task { [weak self] in
            do {
                for try await event in stream {
                    guard !Task.isCancelled else { return }
                    await self?.receive(
                        event,
                        from: connection.id,
                        lifecycle: expectedLifecycle
                    )
                }
                await self?.eventStreamEnded(
                    connectionID: connection.id,
                    lifecycle: expectedLifecycle
                )
            } catch is CancellationError {
                return
            } catch {
                await self?.eventStreamEnded(
                    connectionID: connection.id,
                    lifecycle: expectedLifecycle
                )
            }
        }
    }

    private func receive(
        _ event: TranslationEvent,
        from connectionID: UInt64,
        lifecycle expectedLifecycle: UInt64
    ) async {
        guard
            lifecycle == expectedLifecycle,
            let configuration,
            let active,
            active.id == connectionID,
            event.generationID == configuration.generationID
        else { return }
        let countsAtAcceptance: Bool
        switch event {
        case .fault, .session(_, .goAway), .session(_, .closed):
            countsAtAcceptance = true
        default:
            countsAtAcceptance = false
        }
        if countsAtAcceptance {
            receivedEventCount &+= 1
            resumeHandoffDrainWaiters(for: connectionID)
        }
        defer {
            if lifecycle == expectedLifecycle {
                processedEventCount &+= 1
            }
            if
                !countsAtAcceptance,
                lifecycle == expectedLifecycle,
                self.active?.id == connectionID
            {
                receivedEventCount &+= 1
            }
            resumeHandoffDrainWaiters(for: connectionID)
            resumeCandidateDrainWaiters()
        }

        switch event {
        case let .output(output):
            receive(
                event,
                responseSequence: output.responseSequence,
                connectionID: connectionID,
                replayFloor: active.replayFloor
            )

        case let .responseCompleted(_, responseSequence, _):
            receive(
                event,
                responseSequence: responseSequence,
                connectionID: connectionID,
                replayFloor: active.replayFloor
            )

        case let .session(_, sessionEvent):
            switch sessionEvent {
            case let .resumableHandle(handle):
                guard !handle.isEmpty else { return }
                let generationID = configuration.generationID
                let receivedAt = await clock.now
                guard
                    lifecycle == expectedLifecycle,
                    self.configuration?.generationID == generationID,
                    self.active?.id == connectionID
                else { return }
                latestHandle = StoredResumeHandle(
                    value: handle,
                    sessionID: sessionID,
                    generationID: generationID,
                    receivedAt: receivedAt,
                    inputCheckpoint: replayLedger.checkpoint
                )
                pruneReplayLedger()
                continuation.yield(event)
            case .goAway:
                let beganDuringInstallation = installingConnectionID == connectionID
                unhealthyConnectionIDs.insert(connectionID)
                await startRecovery(for: .goAway)
                if beganDuringInstallation, let recoveryID {
                    await startFailureBudget(
                        id: recoveryID,
                        lifecycle: expectedLifecycle,
                        generationID: configuration.generationID
                    )
                }
                continuation.yield(event)
            case .setupComplete:
                return
            case .closed:
                unhealthyConnectionIDs.insert(connectionID)
                continuation.yield(.fault(
                    generationID: configuration.generationID,
                    .disconnected
                ))
                await startRecovery(for: .fault)
            case .recovery:
                return
            }

        case let .fault(_, fault):
            switch fault {
            case .disconnected, .rateLimited, .protocolViolation:
                unhealthyConnectionIDs.insert(connectionID)
                continuation.yield(event)
                await startRecovery(for: .fault)
            case .invalidOutputPCM:
                continuation.yield(event)
                break
            }
        }
    }

    private func receive(
        _ event: TranslationEvent,
        responseSequence sequence: UInt64,
        connectionID: UInt64,
        replayFloor: UInt64
    ) {
        guard sequence > highestCompletedResponseSequence else { return }
        guard sequence >= replayFloor else { return }
        if sequence == replayFloor, consumeReplayOccurrence(event, from: connectionID) {
            return
        }
        if sequence < highestResponseSequence { return }
        if sequence == highestResponseSequence {
            yieldCurrentSequence(event)
            return
        }
        guard sequence == highestResponseSequence &+ 1 else {
            pendingResponseEvents[sequence, default: []].append(event)
            return
        }

        currentSequenceEvents.removeAll(keepingCapacity: true)
        yieldCurrentSequence(event)
        highestResponseSequence = sequence
        flushPendingResponseEvents()
    }

    private func consumeReplayOccurrence(
        _ event: TranslationEvent,
        from connectionID: UInt64
    ) -> Bool {
        guard
            var active,
            active.id == connectionID,
            let index = active.remainingReplayEventsAtFloor.firstIndex(of: event)
        else { return false }
        active.remainingReplayEventsAtFloor.remove(at: index)
        self.active = active
        return true
    }

    private func flushPendingResponseEvents() {
        while let events = pendingResponseEvents.removeValue(
            forKey: highestResponseSequence &+ 1
        ) {
            highestResponseSequence &+= 1
            currentSequenceEvents.removeAll(keepingCapacity: true)
            for event in events { yieldCurrentSequence(event) }
        }
    }

    private func yieldCurrentSequence(_ event: TranslationEvent) {
        let sequence: UInt64
        switch event {
        case let .output(output):
            sequence = output.responseSequence
        case let .responseCompleted(_, responseSequence, _):
            sequence = responseSequence
        default:
            return
        }
        guard sequence > highestCompletedResponseSequence else { return }
        currentSequenceEvents.append(event)
        continuation.yield(event)
        if case .responseCompleted = event {
            highestCompletedResponseSequence = sequence
        }
    }

    private func eventStreamEnded(
        connectionID: UInt64,
        lifecycle expectedLifecycle: UInt64
    ) async {
        guard
            lifecycle == expectedLifecycle,
            let configuration,
            active?.id == connectionID
        else { return }
        unhealthyConnectionIDs.insert(connectionID)
        continuation.yield(.fault(
            generationID: configuration.generationID,
            .disconnected
        ))
        await startRecovery(for: .fault)
        guard lifecycle == expectedLifecycle else { return }
        processedStreamTerminationConnectionIDs.insert(connectionID)
        resumeCandidateDrainWaiters()
    }

    private func scheduleRotation(
        for connectionID: UInt64,
        lifecycle expectedLifecycle: UInt64,
        deadline: Duration
    ) {
        rotationTimerTask?.cancel()
        rotationTimerTask = Task { [clock, weak self] in
            do {
                try await clock.sleep(until: deadline)
                await self?.rotationTimerFired(
                    connectionID: connectionID,
                    lifecycle: expectedLifecycle
                )
            } catch {}
        }
    }

    private func rotationTimerFired(
        connectionID: UInt64,
        lifecycle expectedLifecycle: UInt64
    ) async {
        guard
            lifecycle == expectedLifecycle,
            active?.id == connectionID
        else { return }
        await startRecovery(for: .proactive)
    }

    private func startRecovery(for reason: RecoveryReason) async {
        guard let configuration, active != nil else { return }
        if let recoveryID {
            switch reason {
            case .proactive:
                return
            case .goAway:
                if recoveryReason != .fault { recoveryReason = .goAway }
            case .fault:
                recoveryReason = .fault
                await startFailureBudget(
                    id: recoveryID,
                    lifecycle: lifecycle,
                    generationID: configuration.generationID
                )
            }
            return
        }
        nextRecoveryID &+= 1
        let id = nextRecoveryID
        recoveryID = id
        recoveryReason = reason
        let expectedLifecycle = lifecycle
        if reason == .fault {
            await startFailureBudget(
                id: id,
                lifecycle: expectedLifecycle,
                generationID: configuration.generationID
            )
            guard isCurrentRecovery(id: id, lifecycle: expectedLifecycle) else { return }
        }
        continuation.yield(.session(
            generationID: configuration.generationID,
            .recovery(.reconnecting(attempt: 1, retryDelay: nil))
        ))
        recoveryTask = Task { [weak self] in
            await self?.runRecovery(
                id: id,
                lifecycle: expectedLifecycle,
                generationID: configuration.generationID
            )
        }
    }

    private func explicitRecoveryFailed(
        id: UInt64,
        lifecycle expectedLifecycle: UInt64,
        generationID: UInt64
    ) async {
        guard isCurrentRecovery(id: id, lifecycle: expectedLifecycle) else { return }
        switch recoveryReason {
        case .fault, .goAway:
            await startFailureBudget(
                id: id,
                lifecycle: expectedLifecycle,
                generationID: generationID
            )
            guard isCurrentRecovery(id: id, lifecycle: expectedLifecycle) else { return }
            continuation.yield(.session(
                generationID: generationID,
                .recovery(.reconnecting(attempt: 1, retryDelay: nil))
            ))
            recoveryTask = Task { [weak self] in
                await self?.runRecovery(
                    id: id,
                    lifecycle: expectedLifecycle,
                    generationID: generationID
                )
            }
        case .proactive, nil:
            recoveryID = nil
            recoveryReason = nil
            recoveryTask = nil
            recoveryReplayCursor = nil
            pruneReplayLedger()
            failureDeadlineTask?.cancel()
            failureDeadlineTask = nil
            failureStartedAt = nil
            requestedProtectivePause = false
            emittedOriginalDegradation = false
        }
    }

    private func runRecovery(
        id: UInt64,
        lifecycle expectedLifecycle: UInt64,
        generationID: UInt64
    ) async {
        var retry = 0
        while isCurrentRecovery(id: id, lifecycle: expectedLifecycle) {
            guard let configuration else { return }
            let handle = await usableResumeHandle(
                generationID: generationID,
                lifecycle: expectedLifecycle
            )
            let replayCursor = handle.flatMap { handle in
                active.map {
                    RecoveryReplayCursor(
                        recoveryID: id,
                        predecessorConnectionID: $0.id,
                        handle: handle
                    )
                }
            }
            recoveryReplayCursor = replayCursor
            pruneReplayLedger()
            do {
                let candidate = try await makeCandidate(
                    TranslationEngineCandidateRequest(
                        sessionID: sessionID,
                        configuration: configuration,
                        resumeHandle: handle?.value
                    )
                )
                guard isCurrentRecovery(id: id, lifecycle: expectedLifecycle) else {
                    await candidate.engine.close()
                    return
                }
                guard let replayCursor else {
                    await candidate.engine.close()
                    throw ResilientSessionInternalError.resumeHandleUnavailable
                }
                guard await validatedRecoveryReplayCursor(
                    replayCursor,
                    lifecycle: expectedLifecycle
                ) else {
                    await candidate.engine.close()
                    throw ResilientSessionInternalError.resumeHandleUnavailable
                }
                let installedConnectionID = try await install(
                    candidate,
                    lifecycle: expectedLifecycle,
                    recoveryReplayCursor: replayCursor
                )
                guard finishRecovery(
                    id: id,
                    generationID: generationID,
                    installedConnectionID: installedConnectionID
                ) else {
                    throw TranslationEngineError.setupRejected
                }
                return
            } catch is CancellationError {
                return
            } catch {
                guard isCurrentRecovery(id: id, lifecycle: expectedLifecycle) else { return }
                if recoveryReason == .goAway || recoveryReason == .fault {
                    await startFailureBudget(
                        id: id,
                        lifecycle: expectedLifecycle,
                        generationID: generationID
                    )
                    guard isCurrentRecovery(id: id, lifecycle: expectedLifecycle) else { return }
                }
                let delay = backoff.delay(retry)
                retry += 1
                continuation.yield(.session(
                    generationID: generationID,
                    .recovery(.reconnecting(
                        attempt: retry + 1,
                        retryDelay: delay
                    ))
                ))
                do {
                    try await clock.sleep(until: await clock.now + delay)
                } catch {
                    return
                }
            }
        }
    }

    private func finishRecovery(
        id: UInt64,
        generationID: UInt64,
        installedConnectionID: UInt64
    ) -> Bool {
        guard
            recoveryID == id,
            active?.id == installedConnectionID,
            installingConnectionID != installedConnectionID,
            !unhealthyConnectionIDs.contains(installedConnectionID)
        else { return false }
        recoveryID = nil
        recoveryReason = nil
        recoveryTask = nil
        recoveryReplayCursor = nil
        pruneReplayLedger()
        failureDeadlineTask?.cancel()
        failureDeadlineTask = nil
        failureStartedAt = nil
        requestedProtectivePause = false
        emittedOriginalDegradation = false
        continuation.yield(.session(
            generationID: generationID,
            .recovery(.reconnected)
        ))
        return true
    }

    private func startFailureBudget(
        id: UInt64,
        lifecycle expectedLifecycle: UInt64,
        generationID: UInt64
    ) async {
        guard isCurrentRecovery(id: id, lifecycle: expectedLifecycle) else { return }
        guard failureStartedAt == nil else {
            emitProtectivePauseIfNeeded()
            return
        }
        let startedAt = await clock.now
        guard
            isCurrentRecovery(id: id, lifecycle: expectedLifecycle),
            failureStartedAt == nil
        else { return }
        failureStartedAt = startedAt
        emitProtectivePauseIfNeeded()
        failureDeadlineTask = Task { [clock, weak self] in
            do {
                try await clock.sleep(until: startedAt + Self.failureBudget)
                await self?.failureBudgetExpired(
                    id: id,
                    lifecycle: expectedLifecycle,
                    generationID: generationID
                )
            } catch {}
        }
    }

    private func failureBudgetExpired(
        id: UInt64,
        lifecycle expectedLifecycle: UInt64,
        generationID: UInt64
    ) {
        guard
            isCurrentRecovery(id: id, lifecycle: expectedLifecycle),
            !emittedOriginalDegradation
        else { return }
        emittedOriginalDegradation = true
        continuation.yield(.session(
            generationID: generationID,
            .recovery(.originalAudioDegradation)
        ))
    }

    private func emitProtectivePauseIfNeeded() {
        guard
            recoveryID != nil,
            failureStartedAt != nil,
            !requestedProtectivePause,
            let coverage,
            coverage.common < Self.protectivePauseCoverageSeconds,
            let configuration
        else { return }
        requestedProtectivePause = true
        continuation.yield(.session(
            generationID: configuration.generationID,
            .recovery(.protectivePauseRequested)
        ))
    }

    private func usableResumeHandle(
        generationID: UInt64,
        lifecycle expectedLifecycle: UInt64
    ) async -> StoredResumeHandle? {
        let now = await clock.now
        guard
            lifecycle == expectedLifecycle,
            configuration?.generationID == generationID,
            let latestHandle,
            latestHandle.sessionID == sessionID,
            latestHandle.generationID == generationID
        else { return nil }
        let age = now - latestHandle.receivedAt
        guard age <= Self.maximumResumeHandleAge else {
            self.latestHandle = nil
            return nil
        }
        return latestHandle
    }

    private func validatedResumeHandle(
        value: String,
        generationID: UInt64,
        lifecycle expectedLifecycle: UInt64
    ) async -> StoredResumeHandle? {
        let now = await clock.now
        guard
            lifecycle == expectedLifecycle,
            configuration?.generationID == generationID,
            let latestHandle,
            latestHandle.value == value,
            latestHandle.sessionID == sessionID,
            latestHandle.generationID == generationID,
            now - latestHandle.receivedAt <= Self.maximumResumeHandleAge
        else { return nil }
        return latestHandle
    }

    private func validatedRecoveryReplayCursor(
        _ expected: RecoveryReplayCursor?,
        lifecycle expectedLifecycle: UInt64
    ) async -> Bool {
        let now = await clock.now
        return validatedRecoveryReplayCursor(
            expected,
            at: now,
            lifecycle: expectedLifecycle
        )
    }

    private func validatedRecoveryReplayCursor(
        _ expected: RecoveryReplayCursor?,
        at now: Duration,
        lifecycle expectedLifecycle: UInt64
    ) -> Bool {
        guard let expected else { return false }
        return recoveryReplayCursor == expected
            && recoveryID == expected.recoveryID
            && lifecycle == expectedLifecycle
            && configuration?.generationID == expected.handle.generationID
            && active?.id == expected.predecessorConnectionID
            && expected.handle.sessionID == sessionID
            && now - expected.handle.receivedAt <= Self.maximumResumeHandleAge
    }

    private func replayInputCommands(
        _ commands: [InputReplayLedger.SequencedCommand],
        to candidate: TranslationEngineCandidate
    ) async throws {
        for item in commands {
            switch item.command {
            case let .audio(input):
                try await candidate.engine.sendAudio(input)
            case .endStream:
                try await candidate.engine.endStream()
            }
        }
    }

    private func waitForPredecessorDrain(
        connectionID: UInt64,
        through watermark: TranslationHandoffWatermark
    ) async {
        guard !handoffDrainSatisfied(watermark) else { return }
        await withCheckedContinuation { continuation in
            handoffDrainWaiters.append(HandoffDrainWaiter(
                connectionID: connectionID,
                watermark: watermark,
                continuation: continuation
            ))
        }
    }

    private func waitForCandidateDrain(
        connectionID: UInt64,
        through activitySnapshot: TranslationEngineCandidateActivitySnapshot,
        lifecycle expectedLifecycle: UInt64
    ) async {
        guard
            lifecycle == expectedLifecycle,
            configuration != nil,
            active?.id == connectionID,
            !candidateDrainSatisfied(
                connectionID: connectionID,
                activitySnapshot: activitySnapshot
            )
        else { return }
        await withCheckedContinuation { continuation in
            candidateDrainWaiters.append(CandidateDrainWaiter(
                connectionID: connectionID,
                activitySnapshot: activitySnapshot,
                continuation: continuation
            ))
        }
    }

    private func resumeCandidateDrainWaiters() {
        let ready = candidateDrainWaiters.filter {
            candidateDrainSatisfied(
                connectionID: $0.connectionID,
                activitySnapshot: $0.activitySnapshot
            )
        }
        candidateDrainWaiters.removeAll {
            candidateDrainSatisfied(
                connectionID: $0.connectionID,
                activitySnapshot: $0.activitySnapshot
            )
        }
        ready.forEach { $0.continuation.resume() }
    }

    private func candidateDrainSatisfied(
        connectionID: UInt64,
        activitySnapshot: TranslationEngineCandidateActivitySnapshot
    ) -> Bool {
        guard processedEventCount >= activitySnapshot.emittedEventCount else { return false }
        return !activitySnapshot.streamTerminated
            || processedStreamTerminationConnectionIDs.contains(connectionID)
    }

    private func resumeHandoffDrainWaiters(for connectionID: UInt64) {
        let ready = handoffDrainWaiters.filter {
            $0.connectionID == connectionID
                && handoffDrainSatisfied($0.watermark)
        }
        handoffDrainWaiters.removeAll {
            $0.connectionID == connectionID
                && handoffDrainSatisfied($0.watermark)
        }
        ready.forEach { $0.continuation.resume() }
    }

    private func handoffDrainSatisfied(_ watermark: TranslationHandoffWatermark) -> Bool {
        guard highestResponseSequence >= watermark.responseSequence else { return false }
        return receivedEventCount >= watermark.emittedEventCount
    }

    private func makeCandidate(
        _ request: TranslationEngineCandidateRequest
    ) async throws -> TranslationEngineCandidate {
        let deadline = await clock.now + candidateSetupTimeout
        return try await withThrowingTaskGroup(
            of: CandidateSetupResult.self,
            returning: TranslationEngineCandidate.self
        ) { group in
            group.addTask { [factory] in
                .candidate(try await factory.makeCandidate(request))
            }
            group.addTask { [clock] in
                try await clock.sleep(until: deadline)
                return .timedOut
            }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            switch result {
            case let .candidate(candidate):
                return candidate
            case .timedOut:
                do {
                    while let lateResult = try await group.next() {
                        if case let .candidate(candidate) = lateResult {
                            await candidate.engine.close()
                        }
                    }
                } catch {
                    // Cancellation is the normal result for an in-progress setup task.
                }
                throw ResilientSessionInternalError.candidateSetupTimedOut
            }
        }
    }

    private func isCurrentRecovery(id: UInt64, lifecycle expectedLifecycle: UInt64) -> Bool {
        recoveryID == id && lifecycle == expectedLifecycle && configuration != nil
    }

    private func reserveReplayCommand(
        _ command: InputReplayLedger.Command,
        generationID: UInt64,
        lifecycle expectedLifecycle: UInt64
    ) async throws -> ReplaySubmission {
        _ = try validateReplaySubmission(
            generationID: generationID,
            lifecycle: expectedLifecycle
        )
        let requestID = UUID()
        let cancellationState = ReplayReservationCancellationState()

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                replayReservationQueue.append(ReplayReservationRequest(
                    id: requestID,
                    command: command,
                    generationID: generationID,
                    lifecycle: expectedLifecycle,
                    cancellationState: cancellationState,
                    continuation: continuation
                ))
                drainReplayReservationQueue()
            }
        } onCancel: {
            cancellationState.cancel()
            Task { await self.cancelReplayReservation(id: requestID) }
        }
    }

    private func drainReplayReservationQueue() {
        guard !promotionPending else { return }

        while let request = replayReservationQueue.first {
            if request.cancellationState.isCancelled {
                invalidateCapacityRecoveryTrigger(for: request.id)
                replayReservationQueue.removeFirst()
                request.continuation.resume(throwing: CancellationError())
                continue
            }

            let connection: ActiveConnection
            do {
                connection = try validateReplaySubmission(
                    generationID: request.generationID,
                    lifecycle: request.lifecycle
                )
            } catch {
                invalidateCapacityRecoveryTrigger(for: request.id)
                replayReservationQueue.removeFirst()
                request.continuation.resume(throwing: error)
                continue
            }

            guard replayLedger.canReserve(request.command) else {
                scheduleCapacityRecoveryTrigger(for: request)
                return
            }
            guard inFlightSends == 0 else { return }
            guard let reservation = replayLedger.reserve(request.command) else {
                assertionFailure("Replay capacity changed during actor-isolated grant")
                return
            }

            invalidateCapacityRecoveryTrigger(for: request.id)
            replayReservationQueue.removeFirst()
            inFlightSends += 1
            request.continuation.resume(returning: ReplaySubmission(
                reservation: reservation,
                connection: connection
            ))
            return
        }
    }

    private func cancelReplayReservation(id: UUID) {
        guard let index = replayReservationQueue.firstIndex(where: { $0.id == id }) else {
            return
        }
        let request = replayReservationQueue.remove(at: index)
        invalidateCapacityRecoveryTrigger(for: request.id)
        request.continuation.resume(throwing: CancellationError())
        drainReplayReservationQueue()
    }

    private func failReplayReservationQueue(with error: any Error) {
        pendingCapacityRecoveryTrigger = nil
        let requests = replayReservationQueue
        replayReservationQueue.removeAll()
        requests.forEach { $0.continuation.resume(throwing: error) }
    }

    private func scheduleCapacityRecoveryTrigger(for request: ReplayReservationRequest) {
        if pendingCapacityRecoveryTrigger?.matches(request) == true { return }

        let trigger = CapacityRecoveryTrigger(
            id: UUID(),
            requestID: request.id,
            lifecycle: request.lifecycle,
            generationID: request.generationID
        )
        pendingCapacityRecoveryTrigger = trigger
        Task { [self, capacityRecoveryTriggerExecutor] in
            await capacityRecoveryTriggerExecutor {
                await self.capacityRecoveryTriggerFired(trigger)
            }
        }
    }

    private func capacityRecoveryTriggerFired(_ trigger: CapacityRecoveryTrigger) async {
        guard pendingCapacityRecoveryTrigger == trigger else { return }
        pendingCapacityRecoveryTrigger = nil
        guard
            !terminated,
            !promotionPending,
            let configuration,
            configuration.generationID == trigger.generationID,
            active != nil,
            lifecycle == trigger.lifecycle,
            let request = replayReservationQueue.first,
            request.id == trigger.requestID,
            request.lifecycle == trigger.lifecycle,
            request.generationID == trigger.generationID,
            !request.cancellationState.isCancelled,
            !replayLedger.canReserve(request.command)
        else { return }
        await startRecovery(for: .fault)
    }

    private func invalidateCapacityRecoveryTrigger(for requestID: UUID) {
        guard pendingCapacityRecoveryTrigger?.requestID == requestID else { return }
        pendingCapacityRecoveryTrigger = nil
    }

    private func finishPromotion() {
        promotionPending = false
        drainReplayReservationQueue()
    }

    private func validateReplaySubmission(
        generationID: UInt64,
        lifecycle expectedLifecycle: UInt64
    ) throws -> ActiveConnection {
        guard let configuration else { throw TranslationEngineError.notOpen }
        guard configuration.generationID == generationID else {
            throw TranslationEngineError.generationMismatch
        }
        guard
            lifecycle == expectedLifecycle,
            let active
        else { throw TranslationEngineError.setupRejected }
        return active
    }

    private func pruneReplayLedger(capacityReleased: Bool = false) {
        guard let latestHandle else {
            if capacityReleased { drainReplayReservationQueue() }
            return
        }
        let protectedCheckpoint = recoveryReplayCursor.map {
            min(latestHandle.inputCheckpoint, $0.handle.inputCheckpoint)
        } ?? latestHandle.inputCheckpoint
        let prunedCommands = replayLedger.prune(through: protectedCheckpoint)
        if capacityReleased || prunedCommands {
            drainReplayReservationQueue()
        }
    }

    private func sendFinished() {
        inFlightSends -= 1
        guard inFlightSends == 0 else { return }
        let waiters = sendDrainWaiters
        sendDrainWaiters.removeAll()
        waiters.forEach { $0.resume() }
        drainReplayReservationQueue()
    }

    private func waitForSendsToDrain() async {
        guard inFlightSends > 0 else { return }
        await withCheckedContinuation { sendDrainWaiters.append($0) }
    }
}

private struct ActiveConnection: Sendable {
    let id: UInt64
    let candidate: TranslationEngineCandidate
    let replayFloor: UInt64
    var remainingReplayEventsAtFloor: [TranslationEvent]
}

private struct ReplaySubmission: Sendable {
    let reservation: InputReplayLedger.Reservation
    let connection: ActiveConnection
}

private struct ReplayReservationRequest {
    let id: UUID
    let command: InputReplayLedger.Command
    let generationID: UInt64
    let lifecycle: UInt64
    let cancellationState: ReplayReservationCancellationState
    let continuation: CheckedContinuation<ReplaySubmission, any Error>
}

private struct CapacityRecoveryTrigger: Equatable, Sendable {
    let id: UUID
    let requestID: UUID
    let lifecycle: UInt64
    let generationID: UInt64

    func matches(_ request: ReplayReservationRequest) -> Bool {
        requestID == request.id
            && lifecycle == request.lifecycle
            && generationID == request.generationID
    }
}

private final class ReplayReservationCancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}

private struct StoredResumeHandle: Equatable, Sendable {
    let value: String
    let sessionID: UUID
    let generationID: UInt64
    let receivedAt: Duration
    let inputCheckpoint: UInt64
}

private struct RecoveryReplayCursor: Equatable, Sendable {
    let recoveryID: UInt64
    let predecessorConnectionID: UInt64
    let handle: StoredResumeHandle
}

private struct HandoffDrainWaiter: Sendable {
    let connectionID: UInt64
    let watermark: TranslationHandoffWatermark
    let continuation: CheckedContinuation<Void, Never>
}

private struct CandidateDrainWaiter: Sendable {
    let connectionID: UInt64
    let activitySnapshot: TranslationEngineCandidateActivitySnapshot
    let continuation: CheckedContinuation<Void, Never>
}

private enum RecoveryReason: Equatable, Sendable {
    case proactive
    case goAway
    case fault
}

private enum ResilientSessionInternalError: Error, Sendable {
    case candidateSetupTimedOut
    case resumeHandleUnavailable
}

private enum CandidateSetupResult: Sendable {
    case candidate(TranslationEngineCandidate)
    case timedOut
}

private actor CandidatePreparation {
    private var prepareAction: (@Sendable (UInt64) async -> TranslationHandoffWatermark)?
    private var commitAction: (@Sendable () async -> Void)?
    private var cancelAction: (@Sendable () async -> Void)?
    private var watermark: TranslationHandoffWatermark?
    private var isCommitted = false
    private var isCancelled = false

    init(
        prepare: @escaping @Sendable (UInt64) async -> TranslationHandoffWatermark,
        commit: @escaping @Sendable () async -> Void,
        cancel: @escaping @Sendable () async -> Void
    ) {
        prepareAction = prepare
        commitAction = commit
        cancelAction = cancel
    }

    func run(afterResponseSequence sequence: UInt64) async -> TranslationHandoffWatermark {
        if let watermark { return watermark }
        guard let action = prepareAction else {
            preconditionFailure("candidate promotion preparation may only run once")
        }
        prepareAction = nil
        let watermark = await action(sequence)
        self.watermark = watermark
        return watermark
    }

    func commit() async {
        guard !isCommitted, !isCancelled, let action = commitAction else { return }
        isCommitted = true
        commitAction = nil
        cancelAction = nil
        await action()
    }

    func cancel() async {
        guard !isCommitted, !isCancelled, let action = cancelAction else { return }
        isCancelled = true
        commitAction = nil
        cancelAction = nil
        await action()
    }
}
