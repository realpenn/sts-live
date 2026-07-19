import Foundation
import STSCore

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

public struct TranslationEngineCandidate: Sendable {
    let engine: any TranslationEngine
    private let preparation: CandidatePreparation

    public init(
        engine: any TranslationEngine,
        prepareForPromotion: @escaping @Sendable (UInt64) async -> Void = { _ in }
    ) {
        self.engine = engine
        preparation = CandidatePreparation(prepareForPromotion)
    }

    func prepareForPromotion(afterResponseSequence sequence: UInt64) async {
        await preparation.run(afterResponseSequence: sequence)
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
    public static let candidateSetupTimeout: Duration = .seconds(4)

    private nonisolated let eventStream: AsyncThrowingStream<TranslationEvent, Error>
    private let continuation: AsyncThrowingStream<TranslationEvent, Error>.Continuation
    private let factory: any TranslationEngineFactory
    private let clock: any ResilientSessionClock
    private let rotationInterval: Duration
    private let backoff: ReconnectBackoff
    private let sessionID = UUID()

    private var configuration: TranslationConfiguration?
    private var terminated = false
    private var lifecycle: UInt64 = 0
    private var nextConnectionID: UInt64 = 0
    private var active: ActiveConnection?
    private var eventTasks: [UInt64: Task<Void, Never>] = [:]
    private var rotationTimerTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var failureDeadlineTask: Task<Void, Never>?
    private var nextRecoveryID: UInt64 = 0
    private var recoveryID: UInt64?
    private var failureStartedAt: Duration?
    private var coverage: BufferCoverage?
    private var requestedProtectivePause = false
    private var emittedOriginalDegradation = false
    private var latestHandle: StoredResumeHandle?

    private var highestResponseSequence: UInt64 = 0
    private var currentSequenceOutputs: [TranslationOutput] = []
    private var pendingOutputs: [UInt64: [TranslationOutput]] = [:]

    private var promotionPending = false
    private var inFlightSends = 0
    private var promotionWaiters: [CheckedContinuation<Void, Never>] = []
    private var sendDrainWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        factory: any TranslationEngineFactory,
        clock: any ResilientSessionClock = ContinuousResilientSessionClock()
    ) {
        self.factory = factory
        self.clock = clock
        rotationInterval = Self.proactiveRotationInterval
        backoff = ReconnectBackoff()
        let pair = AsyncThrowingStream.makeStream(of: TranslationEvent.self)
        eventStream = pair.stream
        continuation = pair.continuation
    }

    init(
        factory: any TranslationEngineFactory,
        clock: any ResilientSessionClock,
        rotationInterval: Duration
    ) {
        self.factory = factory
        self.clock = clock
        self.rotationInterval = rotationInterval
        backoff = ReconnectBackoff()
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
        currentSequenceOutputs.removeAll(keepingCapacity: true)
        pendingOutputs.removeAll(keepingCapacity: true)
        latestHandle = nil
        coverage = nil
        do {
            try await install(candidate, lifecycle: expectedLifecycle)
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
        while promotionPending {
            await withCheckedContinuation { promotionWaiters.append($0) }
        }
        guard
            let configuration,
            chunk.generationID == configuration.generationID,
            let active
        else {
            throw configuration == nil
                ? TranslationEngineError.notOpen
                : TranslationEngineError.generationMismatch
        }

        inFlightSends += 1
        do {
            try await active.candidate.engine.sendAudio(chunk)
            sendFinished()
        } catch {
            sendFinished()
            if self.active?.id == active.id {
                await startRecovery(for: .fault)
            }
            throw error
        }
    }

    public func endStream() async throws {
        while promotionPending {
            await withCheckedContinuation { promotionWaiters.append($0) }
        }
        guard let active else { throw TranslationEngineError.notOpen }
        inFlightSends += 1
        do {
            try await active.candidate.engine.endStream()
            sendFinished()
        } catch {
            sendFinished()
            if self.active?.id == active.id {
                await startRecovery(for: .fault)
            }
            throw error
        }
    }

    public func resume(handle: String) async throws {
        guard
            !handle.isEmpty,
            let configuration,
            recoveryID == nil
        else {
            throw configuration == nil
                ? TranslationEngineError.notOpen
                : TranslationEngineError.setupRejected
        }

        nextRecoveryID &+= 1
        let id = nextRecoveryID
        recoveryID = id
        let expectedLifecycle = lifecycle
        do {
            let candidate = try await makeCandidate(TranslationEngineCandidateRequest(
                sessionID: sessionID,
                configuration: configuration,
                resumeHandle: handle
            ))
            guard recoveryID == id, lifecycle == expectedLifecycle else {
                await candidate.engine.close()
                throw TranslationEngineError.setupRejected
            }
            try await install(candidate, lifecycle: expectedLifecycle)
            await finishRecovery(id: id, generationID: configuration.generationID)
        } catch {
            if recoveryID == id { recoveryID = nil }
            throw error
        }
    }

    public func close() async {
        guard !terminated else { return }
        terminated = true
        lifecycle &+= 1
        recoveryID = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        failureDeadlineTask?.cancel()
        failureDeadlineTask = nil
        rotationTimerTask?.cancel()
        rotationTimerTask = nil

        promotionPending = false
        resumePromotionWaiters()
        let closing = active
        active = nil
        for task in eventTasks.values { task.cancel() }
        eventTasks.removeAll()
        let generationID = configuration?.generationID
        configuration = nil
        latestHandle = nil
        currentSequenceOutputs.removeAll()
        pendingOutputs.removeAll()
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
        lifecycle expectedLifecycle: UInt64
    ) async throws {
        promotionPending = true
        await waitForSendsToDrain()
        guard lifecycle == expectedLifecycle, configuration != nil else {
            promotionPending = false
            resumePromotionWaiters()
            await candidate.engine.close()
            throw TranslationEngineError.setupRejected
        }

        let replayFloor = highestResponseSequence
        let replayOutputsAtFloor = currentSequenceOutputs
        await candidate.prepareForPromotion(afterResponseSequence: replayFloor)
        guard lifecycle == expectedLifecycle, configuration != nil else {
            promotionPending = false
            resumePromotionWaiters()
            await candidate.engine.close()
            throw TranslationEngineError.setupRejected
        }

        let rotationDeadline = await clock.now + rotationInterval
        guard lifecycle == expectedLifecycle, configuration != nil else {
            promotionPending = false
            resumePromotionWaiters()
            await candidate.engine.close()
            throw TranslationEngineError.setupRejected
        }

        let old = active
        nextConnectionID &+= 1
        let connection = ActiveConnection(
            id: nextConnectionID,
            candidate: candidate,
            replayFloor: replayFloor,
            replayOutputsAtFloor: replayOutputsAtFloor
        )
        active = connection
        startEventTask(for: connection, lifecycle: expectedLifecycle)
        scheduleRotation(
            for: connection.id,
            lifecycle: expectedLifecycle,
            deadline: rotationDeadline
        )
        promotionPending = false
        resumePromotionWaiters()

        if let old {
            eventTasks.removeValue(forKey: old.id)?.cancel()
            await old.candidate.engine.close()
        }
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

        switch event {
        case let .output(output):
            receive(
                output,
                replayFloor: active.replayFloor,
                replayOutputsAtFloor: active.replayOutputsAtFloor
            )

        case let .session(_, sessionEvent):
            switch sessionEvent {
            case let .resumableHandle(handle):
                guard !handle.isEmpty else { return }
                latestHandle = StoredResumeHandle(value: handle, receivedAt: await clock.now)
                continuation.yield(event)
            case .goAway:
                continuation.yield(event)
                await startRecovery(for: .goAway)
            case .setupComplete:
                return
            case .closed:
                continuation.yield(.fault(
                    generationID: configuration.generationID,
                    .disconnected
                ))
                await startRecovery(for: .fault)
            case .recovery:
                return
            }

        case let .fault(_, fault):
            continuation.yield(event)
            switch fault {
            case .disconnected, .rateLimited, .protocolViolation:
                await startRecovery(for: .fault)
            case .invalidOutputPCM:
                break
            }
        }
    }

    private func receive(
        _ output: TranslationOutput,
        replayFloor: UInt64,
        replayOutputsAtFloor: [TranslationOutput]
    ) {
        let sequence = output.responseSequence
        guard sequence >= replayFloor else { return }
        if sequence == replayFloor, replayOutputsAtFloor.contains(output) { return }
        if sequence < highestResponseSequence { return }
        if sequence == highestResponseSequence {
            yieldCurrentSequence(output)
            return
        }
        guard sequence == highestResponseSequence &+ 1 else {
            pendingOutputs[sequence, default: []].append(output)
            return
        }

        currentSequenceOutputs.removeAll(keepingCapacity: true)
        yieldCurrentSequence(output)
        highestResponseSequence = sequence
        flushPendingOutputs()
    }

    private func flushPendingOutputs() {
        while let outputs = pendingOutputs.removeValue(
            forKey: highestResponseSequence &+ 1
        ) {
            highestResponseSequence &+= 1
            currentSequenceOutputs.removeAll(keepingCapacity: true)
            for output in outputs { yieldCurrentSequence(output) }
        }
    }

    private func yieldCurrentSequence(_ output: TranslationOutput) {
        guard !currentSequenceOutputs.contains(output) else { return }
        currentSequenceOutputs.append(output)
        continuation.yield(.output(output))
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
        continuation.yield(.fault(
            generationID: configuration.generationID,
            .disconnected
        ))
        await startRecovery(for: .fault)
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
            guard reason != .proactive, failureStartedAt == nil else { return }
            await startFailureBudget(
                id: recoveryID,
                generationID: configuration.generationID
            )
            return
        }
        nextRecoveryID &+= 1
        let id = nextRecoveryID
        recoveryID = id
        let expectedLifecycle = lifecycle
        if reason != .proactive {
            await startFailureBudget(id: id, generationID: configuration.generationID)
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

    private func runRecovery(
        id: UInt64,
        lifecycle expectedLifecycle: UInt64,
        generationID: UInt64
    ) async {
        var retry = 0
        while isCurrentRecovery(id: id, lifecycle: expectedLifecycle) {
            guard let configuration else { return }
            let handle = await usableResumeHandle()
            do {
                let candidate = try await makeCandidate(
                    TranslationEngineCandidateRequest(
                        sessionID: sessionID,
                        configuration: configuration,
                        resumeHandle: handle
                    )
                )
                guard isCurrentRecovery(id: id, lifecycle: expectedLifecycle) else {
                    await candidate.engine.close()
                    return
                }
                guard handle != nil else {
                    await candidate.engine.close()
                    throw ResilientSessionInternalError.resumeHandleUnavailable
                }
                try await install(candidate, lifecycle: expectedLifecycle)
                await finishRecovery(id: id, generationID: generationID)
                return
            } catch is CancellationError {
                return
            } catch {
                guard isCurrentRecovery(id: id, lifecycle: expectedLifecycle) else { return }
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

    private func finishRecovery(id: UInt64, generationID: UInt64) async {
        guard recoveryID == id else { return }
        recoveryID = nil
        recoveryTask = nil
        failureDeadlineTask?.cancel()
        failureDeadlineTask = nil
        failureStartedAt = nil
        requestedProtectivePause = false
        emittedOriginalDegradation = false
        continuation.yield(.session(
            generationID: generationID,
            .recovery(.reconnected)
        ))
    }

    private func startFailureBudget(id: UInt64, generationID: UInt64) async {
        guard failureStartedAt == nil else {
            emitProtectivePauseIfNeeded()
            return
        }
        let startedAt = await clock.now
        failureStartedAt = startedAt
        emitProtectivePauseIfNeeded()
        failureDeadlineTask = Task { [clock, weak self] in
            do {
                try await clock.sleep(until: startedAt + Self.failureBudget)
                await self?.failureBudgetExpired(id: id, generationID: generationID)
            } catch {}
        }
    }

    private func failureBudgetExpired(id: UInt64, generationID: UInt64) {
        guard recoveryID == id, !emittedOriginalDegradation else { return }
        emittedOriginalDegradation = true
        continuation.yield(.session(
            generationID: generationID,
            .recovery(.originalAudioDegradation)
        ))
    }

    private func emitProtectivePauseIfNeeded() {
        guard
            recoveryID != nil,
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

    private func usableResumeHandle() async -> String? {
        guard let latestHandle else { return nil }
        let age = await clock.now - latestHandle.receivedAt
        guard age <= Self.maximumResumeHandleAge else {
            self.latestHandle = nil
            return nil
        }
        return latestHandle.value
    }

    private func makeCandidate(
        _ request: TranslationEngineCandidateRequest
    ) async throws -> TranslationEngineCandidate {
        let deadline = await clock.now + Self.candidateSetupTimeout
        return try await withCheckedThrowingContinuation { continuation in
            let race = CandidateSetupRace(continuation)
            let timeoutTask = Task { [clock] in
                do {
                    try await clock.sleep(until: deadline)
                    await race.fail(ResilientSessionInternalError.candidateSetupTimedOut)
                } catch {
                    await race.fail(error)
                }
            }
            Task { await race.setTimeoutTask(timeoutTask) }
            Task { [factory] in
                do {
                    let candidate = try await factory.makeCandidate(request)
                    guard await race.succeed(candidate) else {
                        await candidate.engine.close()
                        return
                    }
                } catch {
                    await race.fail(error)
                }
            }
        }
    }

    private func isCurrentRecovery(id: UInt64, lifecycle expectedLifecycle: UInt64) -> Bool {
        recoveryID == id && lifecycle == expectedLifecycle && configuration != nil
    }

    private func sendFinished() {
        inFlightSends -= 1
        guard inFlightSends == 0 else { return }
        let waiters = sendDrainWaiters
        sendDrainWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func waitForSendsToDrain() async {
        guard inFlightSends > 0 else { return }
        await withCheckedContinuation { sendDrainWaiters.append($0) }
    }

    private func resumePromotionWaiters() {
        let waiters = promotionWaiters
        promotionWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private struct ActiveConnection: Sendable {
    let id: UInt64
    let candidate: TranslationEngineCandidate
    let replayFloor: UInt64
    let replayOutputsAtFloor: [TranslationOutput]
}

private struct StoredResumeHandle: Sendable {
    let value: String
    let receivedAt: Duration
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

private actor CandidateSetupRace {
    private var continuation: CheckedContinuation<TranslationEngineCandidate, Error>?
    private var timeoutTask: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<TranslationEngineCandidate, Error>) {
        self.continuation = continuation
    }

    func setTimeoutTask(_ task: Task<Void, Never>) {
        guard continuation != nil else {
            task.cancel()
            return
        }
        timeoutTask = task
    }

    func succeed(_ candidate: TranslationEngineCandidate) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation.resume(returning: candidate)
        return true
    }

    func fail(_ error: any Error) {
        guard let continuation else { return }
        self.continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation.resume(throwing: error)
    }
}

private actor CandidatePreparation {
    private var action: (@Sendable (UInt64) async -> Void)?

    init(_ action: @escaping @Sendable (UInt64) async -> Void) {
        self.action = action
    }

    func run(afterResponseSequence sequence: UInt64) async {
        guard let action else { return }
        self.action = nil
        await action(sequence)
    }
}
