import STSAudio
import STSMedia
import STSProtocol
@testable import STSService
import Testing

@Suite("SessionCoordinatorTests")
struct SessionCoordinatorTests {
    @Test
    func secondConnectionReceivesStableSessionInUseError() async throws {
        let harness = CoordinatorHarness()
        await harness.coordinator.start()
        let first = LoopbackConnectionID()
        let second = LoopbackConnectionID()

        await harness.coordinator.handle(
            connectionID: first,
            message: .sessionOpen(open(generationID: 1, mediaTime: 0))
        )
        await harness.coordinator.handle(
            connectionID: second,
            message: .sessionOpen(open(generationID: 2, mediaTime: 10))
        )

        let messages = await harness.sink.messages(for: second)
        #expect(messages == [
            .sessionError(.init(
                code: .sessionInUse,
                retryable: false,
                userMessage: "Another player session is already active."
            )),
        ])
        await harness.coordinator.stop()
    }

    @Test
    func lowWatermarkFallsBackAfterBudgetAndRestoresOnlyAtSafeGap() async throws {
        let harness = CoordinatorHarness()
        let connection = LoopbackConnectionID()
        await harness.coordinator.start()
        await harness.coordinator.handle(
            connectionID: connection,
            message: .sessionOpen(open(generationID: 1, mediaTime: 0))
        )
        await harness.streams.waitUntilOpened(generationID: 1)

        harness.streams.yield(
            block(generationID: 1, range: 0..<8),
            generationID: 1
        )
        await harness.sink.waitForMessage(
            .sessionReady(.init(
                playableStart: 0,
                coverageEnd: 8,
                generationID: 1
            )),
            connectionID: connection
        )

        await harness.coordinator.handle(
            connectionID: connection,
            message: .playerTime(.init(
                timePosition: 6,
                eventSequence: 1,
                generationID: 1
            ))
        )
        await harness.sink.waitForState(.protectionPaused, connectionID: connection)
        await harness.coordinator.protectionBudgetElapsed(generationID: 1)
        await harness.sink.waitForState(.originalFallback, connectionID: connection)
        #expect(await harness.recorder.modes == [.chinese, .japanese])

        harness.streams.yield(
            block(generationID: 1, range: 8..<14),
            generationID: 1
        )
        await harness.recorder.waitForPlayedCount(2)
        #expect(await harness.sink.lastState(for: connection) == .originalFallback)

        harness.streams.yield(
            block(generationID: 1, range: 14..<15),
            generationID: 1
        )
        await harness.sink.waitForState(.synchronized, connectionID: connection)
        #expect(await harness.recorder.modes == [.chinese, .japanese, .chinese])
        await harness.coordinator.stop()
    }

    @Test
    func seekRelocatesAndIgnoresOldGenerationCoverage() async throws {
        let harness = CoordinatorHarness(blockedGenerationID: 1)
        let connection = LoopbackConnectionID()
        await harness.coordinator.start()
        await harness.coordinator.handle(
            connectionID: connection,
            message: .sessionOpen(open(generationID: 1, mediaTime: 0))
        )
        await harness.streams.waitUntilOpened(generationID: 1)
        harness.streams.yield(
            block(generationID: 1, range: 0..<8),
            generationID: 1
        )
        await harness.renderer.waitUntilBlockedRenderStarts()

        await harness.coordinator.handle(
            connectionID: connection,
            message: .transportSeek(.init(mediaTime: 300, generationID: 2))
        )
        await harness.streams.waitUntilOpened(generationID: 2)
        harness.streams.yield(
            block(generationID: 2, range: 300..<308),
            generationID: 2
        )
        await harness.sink.waitForMessage(
            .sessionReady(.init(
                playableStart: 300,
                coverageEnd: 308,
                generationID: 2
            )),
            connectionID: connection
        )

        await harness.renderer.releaseBlockedRender()
        await harness.renderer.waitUntilBlockedRenderReturns()
        #expect(await harness.recorder.playedGenerations == [2])
        #expect(await harness.sink.readyGenerations(for: connection) == [2])
        await harness.coordinator.stop()
    }

    @Test
    func prebufferFailureUsesBudgetBeforeOriginalFallback() async throws {
        let harness = CoordinatorHarness()
        let connection = LoopbackConnectionID()
        await harness.coordinator.start()
        await harness.coordinator.handle(
            connectionID: connection,
            message: .sessionOpen(open(generationID: 1, mediaTime: 0))
        )
        await harness.streams.waitUntilOpened(generationID: 1)

        harness.streams.fail(generationID: 1)
        await harness.sink.waitForState(.protectionPaused, connectionID: connection)
        #expect(await harness.sink.lastState(for: connection) == .protectionPaused)

        await harness.coordinator.protectionBudgetElapsed(generationID: 1)
        await harness.sink.waitForState(.originalFallback, connectionID: connection)
        #expect(await harness.recorder.modes == [.chinese, .japanese])
        await harness.coordinator.stop()
    }
}

private final class CoordinatorHarness: @unchecked Sendable {
    let streams = ControlledDecodeStreams()
    let recorder = PipelineRecorder()
    let renderer: ControlledRenderer
    let sink = CoordinatorSink()
    let pipeline: AudioPipeline
    let coordinator: SessionCoordinator

    init(blockedGenerationID: UInt64? = nil) {
        renderer = ControlledRenderer(blockedGenerationID: blockedGenerationID)
        pipeline = AudioPipeline(
            dependencies: AudioPipelineDependencies(
                decode: { [streams] request in
                    streams.stream(generationID: request.generationID)
                },
                readCached: { _, _ in nil },
                render: { [recorder, renderer] decoded, shardIndex in
                    await recorder.recordRender()
                    return try await renderer.render(decoded, shardIndex: shardIndex)
                },
                writeCached: { [recorder] _, block in
                    await recorder.recordCached(block)
                },
                play: { [recorder] block in
                    await recorder.recordPlayed(block)
                },
                cancelGeneration: { [recorder] generationID in
                    await recorder.recordCancelled(generationID)
                },
                setDubbingMode: { [recorder] mode in
                    await recorder.recordMode(mode)
                }
            )
        )
        coordinator = SessionCoordinator(
            pipeline: pipeline,
            send: { [sink] message, connectionID in
                await sink.append(message, for: connectionID)
            }
        )
    }
}

private actor CoordinatorSink {
    private var values: [LoopbackConnectionID: [ServerMessage]] = [:]
    private var waiters: [
        LoopbackConnectionID: [(ServerMessage, CheckedContinuation<Void, Never>)]
    ] = [:]
    private var stateWaiters: [
        LoopbackConnectionID: [(SessionPhase, CheckedContinuation<Void, Never>)]
    ] = [:]

    func append(_ message: ServerMessage, for connectionID: LoopbackConnectionID) {
        values[connectionID, default: []].append(message)
        let ready = waiters[connectionID, default: []].filter { $0.0 == message }
        waiters[connectionID, default: []].removeAll { $0.0 == message }
        ready.forEach { $0.1.resume() }
        if case let .sessionState(update) = message {
            let readyStates = stateWaiters[connectionID, default: []].filter {
                $0.0 == update.state
            }
            stateWaiters[connectionID, default: []].removeAll {
                $0.0 == update.state
            }
            readyStates.forEach { $0.1.resume() }
        }
    }

    func messages(for connectionID: LoopbackConnectionID) -> [ServerMessage] {
        values[connectionID, default: []]
    }

    func waitForMessage(
        _ message: ServerMessage,
        connectionID: LoopbackConnectionID
    ) async {
        guard !values[connectionID, default: []].contains(message) else { return }
        await withCheckedContinuation {
            waiters[connectionID, default: []].append((message, $0))
        }
    }

    func waitForState(
        _ state: SessionPhase,
        connectionID: LoopbackConnectionID
    ) async {
        if lastState(for: connectionID) == state { return }
        await withCheckedContinuation {
            stateWaiters[connectionID, default: []].append((state, $0))
        }
    }

    func lastState(for connectionID: LoopbackConnectionID) -> SessionPhase? {
        let states: [SessionPhase] = values[connectionID, default: []].reversed().compactMap {
            guard case let .sessionState(update) = $0 else { return nil }
            return update.state
        }
        return states.first
    }

    func readyGenerations(for connectionID: LoopbackConnectionID) -> [UInt64] {
        values[connectionID, default: []].compactMap {
            guard case let .sessionReady(ready) = $0 else { return nil }
            return ready.generationID
        }
    }
}
