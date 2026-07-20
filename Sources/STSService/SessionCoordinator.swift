import Foundation
import STSAudio
import STSCore
import STSProtocol

public actor SessionCoordinator {
    public typealias MessageSink = @Sendable (
        _ message: ServerMessage,
        _ connectionID: LoopbackConnectionID
    ) async -> Void

    private let pipeline: AudioPipeline
    private let send: MessageSink
    private let targetSeconds: Double
    private let lowSeconds: Double
    private let protectionBudget: Duration
    private var stateMachine: SessionStateMachine
    private var owner: LoopbackConnectionID?
    private var currentOpen: SessionOpen?
    private var currentMediaTime = 0.0
    private var coverage: AudioPipelineCoverage?
    private var degradationReason: StableError?
    private var eventTask: Task<Void, Never>?
    private var protectionTask: Task<Void, Never>?

    public init(
        pipeline: AudioPipeline,
        targetSeconds: Double = 8,
        lowSeconds: Double = 3,
        protectionBudget: Duration = .seconds(15),
        send: @escaping MessageSink
    ) {
        precondition(targetSeconds >= 5 && targetSeconds <= 15)
        precondition(lowSeconds > 0 && lowSeconds < targetSeconds)
        precondition(protectionBudget > .zero)
        self.pipeline = pipeline
        self.targetSeconds = targetSeconds
        self.lowSeconds = lowSeconds
        self.protectionBudget = protectionBudget
        self.send = send
        stateMachine = SessionStateMachine(
            targetSeconds: targetSeconds,
            lowSeconds: lowSeconds
        )
    }

    public func start() {
        guard eventTask == nil else { return }
        let events = pipeline.events
        eventTask = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { return }
                await self?.receive(event)
            }
        }
    }

    public func handle(
        connectionID: LoopbackConnectionID,
        message: ClientMessage
    ) async {
        switch message {
        case let .sessionOpen(request):
            await open(request, connectionID: connectionID)

        case let .transportPause(anchor):
            guard owns(connectionID, generationID: anchor.generationID) else { return }
            do {
                _ = try stateMachine.handle(.userPause)
                try await pipeline.pause()
                await publishState(.userPaused)
            } catch {
                await publishError(.sidecarUnavailable, retryable: true)
            }

        case let .transportResume(anchor):
            guard owns(connectionID, generationID: anchor.generationID) else { return }
            do {
                _ = try stateMachine.handle(.userResume)
                try await pipeline.resume()
                await publishState(.synchronized)
            } catch {
                await publishError(.sidecarUnavailable, retryable: true)
            }

        case let .transportSeek(anchor):
            guard owner == connectionID,
                  let request = currentOpen,
                  anchor.generationID > request.generationID
            else { return }
            await seek(anchor)

        case let .playerTime(playerTime):
            guard owns(connectionID, generationID: playerTime.generationID) else { return }
            currentMediaTime = playerTime.timePosition
            await evaluateCoverage()

        case let .playerHeartbeat(heartbeat):
            guard owns(connectionID, generationID: heartbeat.generationID) else { return }
            if heartbeat.speed != 1 {
                degradationReason = .unsupportedSpeed
                do {
                    let transition = try stateMachine.handle(.serviceFailure)
                    if transition == .requestPause {
                        await enterProtection(bufferSeconds: currentBufferSeconds)
                    }
                    await protectionBudgetElapsed(
                        generationID: heartbeat.generationID
                    )
                } catch {
                    await publishError(.sidecarUnavailable, retryable: true)
                }
            } else if stateMachine.state == .originalFallback {
                await evaluateCoverage()
            }

        case .serviceShutdown:
            break
        }
    }

    public func disconnected(_ connectionID: LoopbackConnectionID) async {
        guard owner == connectionID else { return }
        await endSession()
    }

    public func protectionBudgetElapsed(generationID: UInt64) async {
        guard
            currentOpen?.generationID == generationID,
            stateMachine.state == .protectionPaused
        else { return }
        do {
            let transition = try stateMachine.handle(.protectionElapsed(
                seconds: protectionBudget.secondsValue
            ))
            guard transition == .degradeToOriginal else { return }
            protectionTask?.cancel()
            protectionTask = nil
            degradationReason = degradationReason ?? .translationUnavailable
            await pipeline.setDubbingMode(.japanese)
            await publishState(.originalFallback)
        } catch {
            await publishError(.sidecarUnavailable, retryable: true)
        }
    }

    public func stop() async {
        eventTask?.cancel()
        eventTask = nil
        await endSession()
    }

    private func open(
        _ request: SessionOpen,
        connectionID: LoopbackConnectionID
    ) async {
        if let owner, owner != connectionID {
            await send(.sessionError(.init(
                code: .sessionInUse,
                retryable: false,
                userMessage: "Another player session is already active."
            )), connectionID)
            return
        }

        if owner == connectionID {
            await endSession()
        }
        owner = connectionID
        currentOpen = request
        currentMediaTime = request.mediaTime
        coverage = nil
        degradationReason = nil
        stateMachine = SessionStateMachine(
            targetSeconds: targetSeconds,
            lowSeconds: lowSeconds
        )
        do {
            _ = try stateMachine.handle(.enable)
            await publishState(.connecting)
            try await pipeline.start(request)
            _ = try stateMachine.handle(.connected)
            await publishState(.prebuffering)
        } catch {
            await publishError(error.stableSessionError, retryable: false)
            await pipeline.setDubbingMode(.japanese)
            degradationReason = error.stableSessionError
            await publishState(.originalFallback)
        }
    }

    private func seek(_ anchor: MediaAnchor) async {
        do {
            _ = try stateMachine.handle(.seek)
            protectionTask?.cancel()
            protectionTask = nil
            coverage = nil
            currentMediaTime = anchor.mediaTime
            await publishState(.relocating)
            try await pipeline.seek(anchor)
            guard let previous = currentOpen else { return }
            currentOpen = SessionOpen(
                filePath: previous.filePath,
                trackID: previous.trackID,
                mediaTime: anchor.mediaTime,
                targetLanguage: previous.targetLanguage,
                generationID: anchor.generationID
            )
            _ = try stateMachine.handle(.relocationPrepared)
            await publishState(.prebuffering)
        } catch {
            await publishError(error.stableSessionError, retryable: false)
        }
    }

    private func receive(_ event: AudioPipelineEvent) async {
        switch event {
        case let .coverage(coverage):
            guard coverage.generationID == currentOpen?.generationID else { return }
            self.coverage = coverage
            await evaluateCoverage()

        case let .failure(generationID, stableError):
            guard generationID == currentOpen?.generationID else { return }
            degradationReason = stableError
            do {
                let transition = try stateMachine.handle(.serviceFailure)
                if transition == .requestPause {
                    await enterProtection(bufferSeconds: currentBufferSeconds)
                }
            } catch {
                await publishError(stableError, retryable: true)
            }

        case .finished:
            break
        }
    }

    private func evaluateCoverage() async {
        guard let coverage,
              coverage.generationID == currentOpen?.generationID
        else { return }
        let buffer = currentBufferSeconds
        do {
            switch stateMachine.state {
            case .prebuffering, .synchronized, .protectionPaused:
                let transition = try stateMachine.handle(.coverage(.init(
                    chinese: max(0, coverage.chineseEnd - currentMediaTime),
                    bed: max(0, coverage.bedEnd - currentMediaTime)
                )))
                await apply(
                    transition,
                    coverage: coverage,
                    bufferSeconds: buffer
                )

            case .originalFallback:
                let transition = try stateMachine.handle(.fallbackRecovery(
                    coverage: .init(
                        chinese: max(0, coverage.chineseEnd - currentMediaTime),
                        bed: max(0, coverage.bedEnd - currentMediaTime)
                    ),
                    isSafeGap: coverage.isDialogueGap
                ))
                await apply(
                    transition,
                    coverage: coverage,
                    bufferSeconds: buffer
                )

            default:
                break
            }
        } catch {
            await publishError(.sidecarUnavailable, retryable: true)
        }
    }

    private func apply(
        _ transition: SessionTransition,
        coverage: AudioPipelineCoverage,
        bufferSeconds: Double
    ) async {
        switch transition {
        case .ready:
            protectionTask?.cancel()
            protectionTask = nil
            degradationReason = nil
            await publishState(.synchronized, bufferSeconds: bufferSeconds)
            await publishReady(coverage)

        case .requestPause:
            await enterProtection(bufferSeconds: bufferSeconds)

        case .restoreDubbing:
            protectionTask?.cancel()
            protectionTask = nil
            degradationReason = nil
            await pipeline.setDubbingMode(.chinese)
            await publishState(.synchronized, bufferSeconds: bufferSeconds)
            await publishReady(coverage)

        default:
            break
        }
    }

    private func enterProtection(bufferSeconds: Double) async {
        if stateMachine.state == .synchronized {
            _ = try? stateMachine.handle(.coverage(.init(
                chinese: min(bufferSeconds, lowSeconds.nextDown),
                bed: min(bufferSeconds, lowSeconds.nextDown)
            )))
        }
        guard stateMachine.state == .protectionPaused else { return }
        await publishState(.protectionPaused, bufferSeconds: bufferSeconds)
        guard protectionTask == nil, let generationID = currentOpen?.generationID else {
            return
        }
        let budget = protectionBudget
        protectionTask = Task { [weak self] in
            do {
                try await Task.sleep(for: budget)
                await self?.protectionBudgetElapsed(generationID: generationID)
            } catch {
                return
            }
        }
    }

    private func publishReady(_ coverage: AudioPipelineCoverage) async {
        guard let owner else { return }
        await send(.sessionReady(.init(
            playableStart: coverage.playableStart,
            coverageEnd: coverage.commonEnd,
            generationID: coverage.generationID
        )), owner)
    }

    private func publishState(
        _ phase: SessionPhase,
        bufferSeconds: Double? = nil
    ) async {
        guard let owner else { return }
        await send(.sessionState(.init(
            state: phase,
            bufferSeconds: bufferSeconds ?? currentBufferSeconds,
            degradationReason: degradationReason
        )), owner)
    }

    private func publishError(
        _ error: StableError,
        retryable: Bool
    ) async {
        guard let owner else { return }
        await send(.sessionError(.init(
            code: error,
            retryable: retryable,
            userMessage: error.userMessage
        )), owner)
    }

    private var currentBufferSeconds: Double {
        guard let coverage else { return 0 }
        return max(0, coverage.commonEnd - currentMediaTime)
    }

    private func owns(
        _ connectionID: LoopbackConnectionID,
        generationID: UInt64
    ) -> Bool {
        owner == connectionID && currentOpen?.generationID == generationID
    }

    private func endSession() async {
        protectionTask?.cancel()
        protectionTask = nil
        await pipeline.stop()
        owner = nil
        currentOpen = nil
        coverage = nil
        currentMediaTime = 0
        degradationReason = nil
        stateMachine = SessionStateMachine(
            targetSeconds: targetSeconds,
            lowSeconds: lowSeconds
        )
    }
}

private extension Duration {
    var secondsValue: Double {
        let parts = components
        return Double(parts.seconds)
            + Double(parts.attoseconds) / 1_000_000_000_000_000_000
    }
}

private extension Error {
    var stableSessionError: StableError {
        switch self {
        case is AudioPipelineError:
            .decodeFailed
        default:
            .sidecarUnavailable
        }
    }
}

private extension StableError {
    var userMessage: String {
        switch self {
        case .unsupportedSource:
            "This source is not supported."
        case .nonJapaneseTrack:
            "Select or confirm a Japanese audio track."
        case .unsupportedSpeed:
            "Chinese dubbing requires 1.0× playback speed."
        case .sidecarUnavailable:
            "The local dubbing service is unavailable."
        case .decodeFailed:
            "The selected audio track could not be decoded."
        case .modelGateFailed:
            "Required local audio models are unavailable."
        case .authenticationFailed:
            "Gemini credentials are unavailable."
        case .translationUnavailable:
            "Live translation is temporarily unavailable."
        case .cacheCorrupt:
            "A cached audio shard was invalid and will be regenerated."
        case .sessionInUse:
            "Another player session is already active."
        }
    }
}
