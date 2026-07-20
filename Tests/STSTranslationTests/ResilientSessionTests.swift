import Foundation
import STSCore
import STSSecurity
@testable import STSTranslation
import Testing

@Suite("ResilientSessionTests", .serialized, .timeLimit(.minutes(1)))
struct ResilientSessionTests {
    @Test func backoffUsesExactScheduleAndCapsAtFourSeconds() {
        let backoff = ReconnectBackoff()

        #expect((0..<8).map(backoff.delay) == [
            .milliseconds(250),
            .milliseconds(500),
            .seconds(1),
            .seconds(2),
            .seconds(4),
            .seconds(4),
            .seconds(4),
            .seconds(4),
        ])
    }

    @Test func handoffWatermarkRequiresAnAbsoluteEmittedEventCount() {
        let watermark = TranslationHandoffWatermark(
            responseSequence: 4,
            emittedEventCount: 9
        )
        let emittedEventCount: UInt64 = watermark.emittedEventCount
        #expect(emittedEventCount == 9)
    }

    @Test func finalizedFailedCommandReleasesReplayCapacity() throws {
        var ledger = InputReplayLedger(maximumBytes: 3_200, maximumCommands: 1)
        let failedReservation = ledger.reserve(.audio(.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 15
        )))
        let failed = try #require(failedReservation)

        ledger.finish(failed, succeeded: false)

        #expect(ledger.reserve(.endStream) != nil)
        #expect(ledger.successfulCommands(after: 0).isEmpty)
    }

    @Test func proactiveRotationIsMakeBeforeBreakAndDropsReplayAndOldConnectionEvents() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let setup = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate, setup: setup)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)

        try await session.open(.japaneseToSimplifiedChinese(generationID: 16))
        await old.emit(.session(generationID: 16, .resumableHandle("resume-proactive")))
        try await recorder.waitForEvent(.session(
            generationID: 16,
            .resumableHandle("resume-proactive")
        ))
        for sequence in 1...10 {
            await old.emit(.output(output(sequence: sequence)))
        }
        try await recorder.waitForOutputCount(10)

        await clock.advance(by: .seconds(9 * 60))
        try await factory.waitForRequestCount(2)
        await old.emit(.output(output(sequence: 11)))
        try await recorder.waitForOutputCount(11)
        #expect(await old.closeCount == 0)

        await setup.open()
        try await old.waitForCloseCount(1)
        #expect(await old.closeCount == 1)

        await old.emit(.output(output(sequence: 12)))
        await candidate.emit(.output(output(sequence: 10)))
        await candidate.emit(.output(output(sequence: 11)))
        for sequence in 12...20 {
            await candidate.emit(.output(output(sequence: sequence)))
        }
        try await recorder.waitForOutputCount(20)

        let outputs = await recorder.outputs
        #expect(outputs.map(\.responseSequence) == (1...20).map(UInt64.init))
        #expect(outputs.allSatisfy { $0.generationID == 16 })
        #expect(await factory.requestCount == 2)
        await session.close()
        collector.cancel()
    }

    @Test func failedCandidateLeavesOldConnectionUsableUntilRetrySucceeds() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let replacement = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .failure(.setup),
                .candidate(replacement),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 17))

        await old.emit(.session(generationID: 17, .resumableHandle("resume-retry")))
        try await recorder.waitForEvent(.session(
            generationID: 17,
            .resumableHandle("resume-retry")
        ))
        await old.emit(try goAwayFixture(generationID: 17))
        try await factory.waitForRequestCount(2)
        #expect(await old.closeCount == 0)
        await old.emit(.output(output(sequence: 1, generationID: 17)))
        try await recorder.waitForOutputCount(1)

        try await clock.waitForSleep(until: .milliseconds(250))
        await clock.advance(by: .milliseconds(250))
        try await old.waitForCloseCount(1)
        #expect(await old.closeCount == 1)
        #expect(await factory.requests.map(\.resumeHandle) == [
            nil,
            "resume-retry",
            "resume-retry",
        ])
        await session.close()
        collector.cancel()
    }

    @Test func faultDuringAutomaticInstallWindowRetriesWithoutClearingBudget() async throws {
        let clock = TestSessionClock()
        let closeGate = AsyncGate()
        let old = ScriptedTranslationEngine(closeGate: closeGate)
        let failedCandidate = ScriptedTranslationEngine(
            releaseHeldEventsOnActivitySnapshotRead: true
        )
        let replacement = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(failedCandidate),
                .candidate(replacement),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 49))
        await old.emit(.session(generationID: 49, .resumableHandle("install-window")))
        try await recorder.waitForEvent(.session(
            generationID: 49,
            .resumableHandle("install-window")
        ))

        await old.emit(.fault(generationID: 49, .rateLimited))
        try await factory.waitForRequestCount(2)
        try await clock.waitForSleep(until: .seconds(15))
        try await old.waitForCloseCount(1)

        await failedCandidate.emit(.fault(generationID: 49, .disconnected))
        await closeGate.open()

        let retry = TranslationEvent.session(
            generationID: 49,
            .recovery(.reconnecting(attempt: 2, retryDelay: .milliseconds(250)))
        )
        let outcome = await recorder.waitForEvent {
            $0 == retry || $0 == .session(
                generationID: 49,
                .recovery(.reconnected)
            )
        }
        if outcome != retry {
            await failedCandidate.releaseHeldEvents()
            await session.close()
            collector.cancel()
        }
        try #require(outcome == retry)
        #expect((await clock.registeredDeadlines).contains(.seconds(15)))

        try await clock.waitForSleep(until: .milliseconds(250))
        await clock.advance(by: .milliseconds(250))
        try await factory.waitForRequestCount(3)
        try await failedCandidate.waitForCloseCount(1)
        try await recorder.waitForEvent(.session(
            generationID: 49,
            .recovery(.reconnected)
        ))
        #expect(await factory.requestCount == 3)
        let reconnected = await recorder.events.filter {
            $0 == .session(generationID: 49, .recovery(.reconnected))
        }
        #expect(reconnected.count == 1)
        await session.close()
        collector.cancel()
    }

    @Test func closeDuringOldConnectionCloseRejectsPromotionWithoutLateDrainWaiter() async throws {
        let clock = TestSessionClock()
        let closeGate = AsyncGate()
        let old = ScriptedTranslationEngine(closeGate: closeGate)
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 52))
        await old.emit(.session(generationID: 52, .resumableHandle("close-window")))
        try await recorder.waitForEvent(.session(
            generationID: 52,
            .resumableHandle("close-window")
        ))

        let resuming = Task { try await session.resume(handle: "close-window") }
        try await factory.waitForRequestCount(2)
        try await old.waitForCloseCount(1)
        let closing = Task { await session.close() }
        try await candidate.waitForCloseCount(1)
        await closeGate.open()
        await closing.value

        let resumeError: TranslationEngineError?
        do {
            try await resuming.value
            resumeError = nil
        } catch let error as TranslationEngineError {
            resumeError = error
        } catch {
            resumeError = nil
        }
        #expect(resumeError == .setupRejected)
        collector.cancel()
    }

    @Test func faultDuringExplicitResumeInstallWindowFallsBackToAutomaticRecovery() async throws {
        let clock = TestSessionClock()
        let closeGate = AsyncGate()
        let replacementSetupGate = CancellationGate()
        let old = ScriptedTranslationEngine(closeGate: closeGate)
        let failedCandidate = ScriptedTranslationEngine(
            releaseHeldEventsOnActivitySnapshotRead: true
        )
        let replacement = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(failedCandidate),
                .candidate(replacement, setup: replacementSetupGate),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 50))
        await old.emit(.session(generationID: 50, .resumableHandle("explicit-window")))
        try await recorder.waitForEvent(.session(
            generationID: 50,
            .resumableHandle("explicit-window")
        ))

        let resuming = Task { try await session.resume(handle: "explicit-window") }
        try await factory.waitForRequestCount(2)
        try await old.waitForCloseCount(1)
        await failedCandidate.emit(.fault(generationID: 50, .disconnected))
        await closeGate.open()

        let resumeError: TranslationEngineError?
        do {
            try await resuming.value
            resumeError = nil
        } catch let error as TranslationEngineError {
            resumeError = error
        } catch {
            resumeError = nil
        }
        if resumeError == nil {
            await failedCandidate.releaseHeldEvents()
            await session.close()
            collector.cancel()
        }
        try #require(resumeError == .setupRejected)

        try await factory.waitForRequestCount(3)
        #expect((await clock.registeredDeadlines).contains(.seconds(15)))
        #expect(!(await recorder.events).contains(where: {
            $0 == .session(generationID: 50, .recovery(.reconnected))
        }))
        await replacementSetupGate.open()
        try await failedCandidate.waitForCloseCount(1)
        try await recorder.waitForEvent(.session(
            generationID: 50,
            .recovery(.reconnected)
        ))
        #expect(await factory.requestCount == 3)
        await session.close()
        collector.cancel()
    }

    @Test func goAwayDuringAutomaticInstallWindowRetriesAsAnOutage() async throws {
        let clock = TestSessionClock()
        let closeGate = AsyncGate()
        let old = ScriptedTranslationEngine(closeGate: closeGate)
        let failedCandidate = ScriptedTranslationEngine(
            releaseHeldEventsOnActivitySnapshotRead: true
        )
        let replacement = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(failedCandidate),
                .candidate(replacement),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 51))
        await old.emit(.session(generationID: 51, .resumableHandle("go-away-window")))
        try await recorder.waitForEvent(.session(
            generationID: 51,
            .resumableHandle("go-away-window")
        ))

        await old.emit(.session(generationID: 51, .goAway(timeLeft: .seconds(9))))
        try await factory.waitForRequestCount(2)
        try await old.waitForCloseCount(1)
        await failedCandidate.emit(.session(
            generationID: 51,
            .goAway(timeLeft: .seconds(1))
        ))
        await failedCandidate.emit(.fault(
            generationID: 51,
            .invalidOutputPCM(byteCount: 0)
        ))
        await closeGate.open()

        let retry = TranslationEvent.session(
            generationID: 51,
            .recovery(.reconnecting(attempt: 2, retryDelay: .milliseconds(250)))
        )
        let outcome = await recorder.waitForEvent {
            $0 == retry || $0 == .session(
                generationID: 51,
                .recovery(.reconnected)
            )
        }
        if outcome != retry {
            await failedCandidate.releaseHeldEvents()
            await session.close()
            collector.cancel()
        }
        try #require(outcome == retry)
        #expect((await clock.registeredDeadlines).contains(.seconds(15)))
        try await clock.waitForSleep(until: .seconds(15))

        try await clock.waitForSleep(until: .milliseconds(250))
        await clock.advance(by: .milliseconds(250))
        try await factory.waitForRequestCount(3)
        try await failedCandidate.waitForCloseCount(1)
        try await recorder.waitForEvent(.session(
            generationID: 51,
            .recovery(.reconnected)
        ))
        #expect(await factory.requestCount == 3)
        await session.close()
        collector.cancel()
    }

    @Test(arguments: [ScriptedStreamTermination.finished, .failed])
    fileprivate func streamTerminationDuringAutomaticInstallWindowRetriesAsAnOutage(
        _ termination: ScriptedStreamTermination
    ) async throws {
        let clock = TestSessionClock()
        let closeGate = AsyncGate()
        let old = ScriptedTranslationEngine(closeGate: closeGate)
        let failedCandidate = ScriptedTranslationEngine(
            releaseHeldStreamTerminationOnActivitySnapshotRead: true
        )
        let replacement = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(failedCandidate),
                .candidate(replacement),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 53))
        await old.emit(.session(generationID: 53, .resumableHandle("stream-window")))
        try await recorder.waitForEvent(.session(
            generationID: 53,
            .resumableHandle("stream-window")
        ))

        await old.emit(.session(
            generationID: 53,
            .goAway(timeLeft: .seconds(9))
        ))
        try await factory.waitForRequestCount(2)
        try await old.waitForCloseCount(1)
        #expect(!(await clock.registeredDeadlines).contains(.seconds(15)))

        await failedCandidate.terminateStream(termination)
        await closeGate.open()

        let retry = TranslationEvent.session(
            generationID: 53,
            .recovery(.reconnecting(attempt: 2, retryDelay: .milliseconds(250)))
        )
        let outcome = await recorder.waitForEvent {
            $0 == retry || $0 == .session(
                generationID: 53,
                .recovery(.reconnected)
            )
        }
        if outcome != retry {
            await failedCandidate.releaseHeldStreamTermination()
            await session.close()
            collector.cancel()
        }
        try #require(outcome == retry)
        #expect((await clock.registeredDeadlines).contains(.seconds(15)))

        try await clock.waitForSleep(until: .milliseconds(250))
        await clock.advance(by: .milliseconds(250))
        try await factory.waitForRequestCount(3)
        try await failedCandidate.waitForCloseCount(1)
        try await recorder.waitForEvent(.session(
            generationID: 53,
            .recovery(.reconnected)
        ))
        #expect(await factory.requestCount == 3)
        await session.close()
        collector.cancel()
    }

    @Test func activeConnectionForwardsRepeatedEqualOutputsUntilCompletion() async throws {
        let clock = TestSessionClock()
        let active = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(clock: clock, plans: [.candidate(active)])
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 54))

        let repeated = output(sequence: 1, generationID: 54)
        await active.emit(.output(repeated))
        await active.emit(.output(repeated))
        await active.emit(.responseCompleted(
            generationID: 54,
            responseSequence: 1,
            reason: .normal
        ))
        await active.emit(.output(repeated))
        let barrier = TranslationEvent.session(
            generationID: 54,
            .resumableHandle("repeat-barrier")
        )
        await active.emit(barrier)
        try await recorder.waitForEvent(barrier)

        #expect(await recorder.outputs == [repeated, repeated])
        await session.close()
        collector.cancel()
    }

    @Test func replayFloorConsumesOnlyOneMatchingOccurrence() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 55))

        let repeated = output(sequence: 1, generationID: 55)
        await old.emit(.output(repeated))
        try await recorder.waitForOutputCount(1)
        await old.emit(.session(generationID: 55, .resumableHandle("occurrence-replay")))
        try await recorder.waitForEvent(.session(
            generationID: 55,
            .resumableHandle("occurrence-replay")
        ))
        await old.emit(.fault(generationID: 55, .rateLimited))
        try await old.waitForCloseCount(1)

        await candidate.emit(.output(repeated))
        await candidate.emit(.output(repeated))
        let barrier = TranslationEvent.session(
            generationID: 55,
            .resumableHandle("occurrence-barrier")
        )
        await candidate.emit(barrier)
        try await recorder.waitForEvent(barrier)

        #expect(await recorder.outputs == [repeated, repeated])
        await session.close()
        collector.cancel()
    }

    @Test func replayFloorDropsExactReplayButAllowsDistinctIncrementalCompletion() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 23))

        let partial = incrementalOutput(
            sequence: 1,
            generationID: 23,
            transcription: .partial("ni ")
        )
        let completed = incrementalOutput(
            sequence: 1,
            generationID: 23,
            transcription: .final("ni hao")
        )
        await old.emit(.output(partial))
        try await recorder.waitForOutputCount(1)
        await old.emit(.session(generationID: 23, .resumableHandle("resume-incremental")))
        try await recorder.waitForEvent(.session(
            generationID: 23,
            .resumableHandle("resume-incremental")
        ))
        await old.emit(try goAwayFixture(generationID: 23))
        try await old.waitForCloseCount(1)

        await candidate.emit(.output(partial))
        await candidate.emit(.output(completed))
        try await recorder.waitForOutputCount(2)
        let outputs = await recorder.outputs
        #expect(outputs.map(\.responseSequence) == [1, 1])
        #expect(outputs.map(\.outputTranscription) == [
            .partial("ni "),
            .final("ni hao"),
        ])
        await session.close()
        collector.cancel()
    }

    @Test func responseCompletionIsOrderedAndDeduplicatedAcrossSequences() async throws {
        let clock = TestSessionClock()
        let active = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(clock: clock, plans: [.candidate(active)])
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 48))

        let completion = TranslationEvent.responseCompleted(
            generationID: 48,
            responseSequence: 2,
            reason: .normal
        )
        await active.emit(completion)
        await active.emit(completion)
        let firstOutput = output(sequence: 1, generationID: 48)
        await active.emit(.output(firstOutput))
        try await recorder.waitForEvent(completion)

        let lateOutput = output(sequence: 2, generationID: 48)
        let nextCompletion = TranslationEvent.responseCompleted(
            generationID: 48,
            responseSequence: 3,
            reason: .interrupted
        )
        await active.emit(.output(lateOutput))
        await active.emit(nextCompletion)
        try await recorder.waitForEvent(nextCompletion)

        let responseEvents = await recorder.events.filter {
            switch $0 {
            case .output, .responseCompleted:
                true
            default:
                false
            }
        }
        #expect(responseEvents == [.output(firstOutput), completion, nextCompletion])
        await session.close()
        collector.cancel()
    }

    @Test func usesOnlyLatestNonexpiredCurrentGenerationResumeHandle() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let freshCandidate = ScriptedTranslationEngine()
        let expiredCandidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(freshCandidate),
                .candidate(expiredCandidate),
            ]
        )
        let session = ResilientTranslationSession(
            factory: factory,
            clock: clock,
            rotationInterval: .seconds(3 * 60 * 60)
        )
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 18))

        await old.emit(.session(generationID: 17, .resumableHandle("old-generation")))
        await old.emit(.session(generationID: 18, .resumableHandle("")))
        await old.emit(.session(generationID: 18, .resumableHandle("fresh")))
        try await recorder.waitForEvent(.session(
            generationID: 18,
            .resumableHandle("fresh")
        ))
        await old.emit(try goAwayFixture(generationID: 18))
        try await old.waitForCloseCount(1)
        #expect(await factory.requests[1].resumeHandle == "fresh")

        await freshCandidate.emit(.session(
            generationID: 18,
            .resumableHandle("expires-at-two-hours")
        ))
        try await recorder.waitForEvent(.session(
            generationID: 18,
            .resumableHandle("expires-at-two-hours")
        ))
        await clock.advance(by: .seconds(2 * 60 * 60 + 1))
        await freshCandidate.emit(try goAwayFixture(generationID: 18))
        try await expiredCandidate.waitForCloseCount(1)
        #expect(await factory.requests[2].resumeHandle == nil)
        #expect(await freshCandidate.closeCount == 0)
        await session.close()
        collector.cancel()
    }

    @Test func explicitResumeRejectsHandleOwnedByAnotherResilientSession() async throws {
        let clock = TestSessionClock()
        let aOld = ScriptedTranslationEngine()
        let bOld = ScriptedTranslationEngine()
        let foreignCandidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(aOld),
                .candidate(bOld),
                .candidate(foreignCandidate),
            ]
        )
        let sessionA = ResilientTranslationSession(factory: factory, clock: clock)
        let sessionB = ResilientTranslationSession(factory: factory, clock: clock)
        let recorderA = ResilientEventRecorder()
        let collectorA = record(sessionA.events(), into: recorderA)
        try await sessionA.open(.japaneseToSimplifiedChinese(generationID: 34))
        try await sessionB.open(.japaneseToSimplifiedChinese(generationID: 34))
        await aOld.emit(.session(generationID: 34, .resumableHandle("session-a-only")))
        try await recorderA.waitForEvent(.session(
            generationID: 34,
            .resumableHandle("session-a-only")
        ))

        await #expect(throws: TranslationEngineError.setupRejected) {
            try await sessionB.resume(handle: "session-a-only")
        }
        #expect(await factory.requestCount == 2)
        #expect(await bOld.closeCount == 0)
        #expect(await foreignCandidate.closeCount == 0)
        await sessionA.close()
        await sessionB.close()
        collectorA.cancel()
    }

    @Test func explicitResumeRejectsHandleSupersededDuringClockRead() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let staleCandidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(staleCandidate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 35))
        await old.emit(.session(generationID: 35, .resumableHandle("old-handle")))
        try await recorder.waitForEvent(.session(
            generationID: 35,
            .resumableHandle("old-handle")
        ))

        let nowGate = AsyncGate()
        await clock.gateNextNowRead(with: nowGate)
        let resuming = Task { try await session.resume(handle: "old-handle") }
        try await clock.waitForBlockedNowReadCount(1)
        await old.emit(.session(generationID: 35, .resumableHandle("new-handle")))
        try await recorder.waitForEvent(.session(
            generationID: 35,
            .resumableHandle("new-handle")
        ))
        await nowGate.open()

        await #expect(throws: TranslationEngineError.setupRejected) {
            try await resuming.value
        }
        #expect(await factory.requestCount == 1)
        #expect(await old.closeCount == 0)
        #expect(await staleCandidate.closeCount == 0)
        await session.close()
        collector.cancel()
    }

    @Test func explicitResumeReplaysContinuousAudioAfterSupersededHandle() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let setupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(candidate, setup: setupGate),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 40))
        await old.emit(.session(generationID: 40, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 40,
            .resumableHandle("H1")
        ))
        let before = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 40
        )
        try await session.sendAudio(before)

        let resuming = Task { try await session.resume(handle: "H1") }
        try await factory.waitForRequestCount(2)
        await old.emit(.session(generationID: 40, .resumableHandle("H2")))
        try await recorder.waitForEvent(.session(
            generationID: 40,
            .resumableHandle("H2")
        ))
        let during = TranslationInput.silence(
            mediaRange: 0.1..<0.2,
            segmentID: 2,
            generationID: 40
        )
        try await session.sendAudio(during)
        await setupGate.open()

        try await resuming.value
        #expect(await candidate.sentInputs == [before, during])
        #expect(await candidate.endStreamCount == 0)
        #expect(await old.closeCount == 1)
        #expect(await candidate.closeCount == 0)
        try await recorder.waitForEvent(.session(
            generationID: 40,
            .recovery(.reconnected)
        ))
        await session.close()
        collector.cancel()
    }

    @Test func endStreamReplaysAfterAudioInSubmissionOrder() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let setupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate, setup: setupGate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 41))
        await old.emit(.session(generationID: 41, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 41,
            .resumableHandle("H1")
        ))
        let audio = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 41
        )
        try await session.sendAudio(audio)

        let resuming = Task { try await session.resume(handle: "H1") }
        try await factory.waitForRequestCount(2)
        try await session.endStream()
        await setupGate.open()

        try await resuming.value
        #expect(await candidate.submittedCommands == [.audio(audio), .endStream])
        #expect(await candidate.sentInputs == [audio])
        #expect(await candidate.endStreamCount == 1)
        #expect(await old.closeCount == 1)
        #expect(await candidate.closeCount == 0)
        try await recorder.waitForEvent(.session(
            generationID: 41,
            .recovery(.reconnected)
        ))
        await session.close()
        collector.cancel()
    }

    @Test func sameHandleRetryRetainsReplayCommands() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .failure(.setup), .candidate(candidate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 42))
        await old.emit(.session(generationID: 42, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 42,
            .resumableHandle("H1")
        ))
        let audio = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 42
        )
        try await session.sendAudio(audio)

        await #expect(throws: ScriptedFailure.self) {
            try await session.resume(handle: "H1")
        }
        try await session.resume(handle: "H1")

        #expect(await factory.requests.map(\.resumeHandle) == [nil, "H1", "H1"])
        #expect(await candidate.sentInputs == [audio])
        #expect(await candidate.endStreamCount == 0)
        #expect(await old.closeCount == 1)
        #expect(await candidate.closeCount == 0)
        try await recorder.waitForEvent(.session(
            generationID: 42,
            .recovery(.reconnected)
        ))
        await session.close()
        collector.cancel()
    }

    @Test func newerHandleRetryPrunesCoveredCommands() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let failedSetupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .failure(.setup, setup: failedSetupGate),
                .candidate(candidate),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 43))
        await old.emit(.session(generationID: 43, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 43,
            .resumableHandle("H1")
        ))
        let covered = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 43
        )
        let afterNewHandle = TranslationInput.silence(
            mediaRange: 0.1..<0.2,
            segmentID: 2,
            generationID: 43
        )
        try await session.sendAudio(covered)

        let firstResume = Task { try await session.resume(handle: "H1") }
        try await factory.waitForRequestCount(2)
        await old.emit(.session(generationID: 43, .resumableHandle("H2")))
        try await recorder.waitForEvent(.session(
            generationID: 43,
            .resumableHandle("H2")
        ))
        try await session.sendAudio(afterNewHandle)
        await failedSetupGate.open()
        await #expect(throws: ScriptedFailure.self) {
            try await firstResume.value
        }
        try await session.resume(handle: "H2")

        #expect(await factory.requests.map(\.resumeHandle) == [nil, "H1", "H2"])
        #expect(await candidate.sentInputs == [afterNewHandle])
        #expect(await candidate.endStreamCount == 0)
        #expect(await old.closeCount == 1)
        #expect(await candidate.closeCount == 0)
        try await recorder.waitForEvent(.session(
            generationID: 43,
            .recovery(.reconnected)
        ))
        await session.close()
        collector.cancel()
    }

    @Test func failedOldSendIsNotReplayed() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine(sendErrors: [.send])
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 44))
        await old.emit(.session(generationID: 44, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 44,
            .resumableHandle("H1")
        ))
        let failed = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 44
        )

        await #expect(throws: ScriptedFailure.self) {
            try await session.sendAudio(failed)
        }
        try await recorder.waitForEvent(.session(
            generationID: 44,
            .recovery(.reconnected)
        ))

        #expect(await old.sentInputs.isEmpty)
        #expect(await candidate.sentInputs.isEmpty)
        #expect(await candidate.endStreamCount == 0)
        #expect(await old.closeCount == 1)
        #expect(await candidate.closeCount == 0)
        #expect((await recorder.events).contains(.session(
            generationID: 44,
            .recovery(.reconnecting(attempt: 1, retryDelay: nil))
        )))
        await session.close()
        collector.cancel()
    }

    @Test func replayFailureCancelsCandidateAndKeepsPredecessor() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let failedCandidate = ScriptedTranslationEngine(sendErrors: [.send])
        let replacement = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(failedCandidate),
                .candidate(replacement),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 45))
        await old.emit(.session(generationID: 45, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 45,
            .resumableHandle("H1")
        ))
        let first = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 45
        )
        let second = TranslationInput.silence(
            mediaRange: 0.1..<0.2,
            segmentID: 2,
            generationID: 45
        )
        try await session.sendAudio(first)

        await #expect(throws: ScriptedFailure.self) {
            try await session.resume(handle: "H1")
        }
        #expect(await failedCandidate.sentInputs.isEmpty)
        #expect(await failedCandidate.endStreamCount == 0)
        #expect(await failedCandidate.closeCount == 1)
        #expect(await old.closeCount == 0)
        try await session.sendAudio(second)
        try await session.resume(handle: "H1")

        #expect(await replacement.sentInputs == [first, second])
        #expect(await replacement.endStreamCount == 0)
        #expect(await old.closeCount == 1)
        #expect(await replacement.closeCount == 0)
        try await recorder.waitForEvent(.session(
            generationID: 45,
            .recovery(.reconnected)
        ))
        await session.close()
        collector.cancel()
    }

    @Test func replayCapacityBackpressuresAndCloseReleasesWaiter() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let blockedCandidate = ScriptedTranslationEngine()
        let setupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(blockedCandidate, setup: setupGate)]
        )
        let session = ResilientTranslationSession(
            factory: factory,
            clock: clock,
            rotationInterval: .seconds(60),
            replayLedgerMaximumCommands: 1
        )
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 46))
        await old.emit(.session(generationID: 46, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 46,
            .resumableHandle("H1")
        ))
        let first = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 46
        )
        let second = TranslationInput.silence(
            mediaRange: 0.1..<0.2,
            segmentID: 2,
            generationID: 46
        )
        try await session.sendAudio(first)
        let outcome = SendOutcomeRecorder()
        let waitingSend = Task {
            do {
                try await session.sendAudio(second)
                await outcome.record(.succeeded)
            } catch let error as TranslationEngineError {
                await outcome.record(.engineError(error))
            } catch {
                await outcome.record(.unexpectedError)
            }
        }
        try await factory.waitForRequestCount(2)

        #expect(await outcome.value == nil)
        #expect((await recorder.events).contains(.session(
            generationID: 46,
            .recovery(.reconnecting(attempt: 1, retryDelay: nil))
        )))
        await session.close()
        await waitingSend.value
        try await blockedCandidate.waitForCloseCount(1)

        #expect(await outcome.value == .engineError(.notOpen))
        #expect(await old.sentInputs == [first])
        #expect(await blockedCandidate.sentInputs.isEmpty)
        #expect(await blockedCandidate.endStreamCount == 0)
        #expect(await old.closeCount == 1)
        #expect(await blockedCandidate.closeCount == 1)
        collector.cancel()
    }

    @Test func replayCapacityContinuesOnPromotedConnectionAfterNewHandle() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate)]
        )
        let session = ResilientTranslationSession(
            factory: factory,
            clock: clock,
            rotationInterval: .seconds(60),
            replayLedgerMaximumCommands: 1
        )
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 50))
        await old.emit(.session(generationID: 50, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 50,
            .resumableHandle("H1")
        ))
        let first = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 50
        )
        let second = TranslationInput.silence(
            mediaRange: 0.1..<0.2,
            segmentID: 2,
            generationID: 50
        )
        try await session.sendAudio(first)
        let outcome = SendOutcomeRecorder()
        let waitingSend = Task {
            do {
                try await session.sendAudio(second)
                await outcome.record(.succeeded)
            } catch let error as TranslationEngineError {
                await outcome.record(.engineError(error))
            } catch {
                await outcome.record(.unexpectedError)
            }
        }
        try await recorder.waitForEvent(.session(
            generationID: 50,
            .recovery(.reconnected)
        ))
        #expect(await outcome.value == nil)
        #expect(await candidate.sentInputs == [first])

        await candidate.emit(.session(generationID: 50, .resumableHandle("H2")))
        try await recorder.waitForEvent(.session(
            generationID: 50,
            .resumableHandle("H2")
        ))
        await waitingSend.value

        #expect(await outcome.value == .succeeded)
        #expect(await candidate.sentInputs == [first, second])
        #expect(await candidate.endStreamCount == 0)
        #expect(await old.closeCount == 1)
        #expect(await candidate.closeCount == 0)
        await session.close()
        collector.cancel()
    }

    @Test func capacityWaiterDoesNotCrossPromotionBarrierOnPredecessor() async throws {
        let clock = TestSessionClock()
        let promotionGate = AsyncGate()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(candidate, promotion: promotionGate),
            ]
        )
        let session = ResilientTranslationSession(
            factory: factory,
            clock: clock,
            rotationInterval: .seconds(60),
            replayLedgerMaximumCommands: 1
        )
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 51))
        await old.emit(.session(generationID: 51, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 51,
            .resumableHandle("H1")
        ))
        let first = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 51
        )
        let queued = TranslationInput.silence(
            mediaRange: 0.1..<0.2,
            segmentID: 2,
            generationID: 51
        )
        try await session.sendAudio(first)
        let outcome = SendOutcomeRecorder()
        let waitingSend = Task {
            do {
                try await session.sendAudio(queued)
                await outcome.record(.succeeded)
            } catch let error as TranslationEngineError {
                await outcome.record(.engineError(error))
            } catch is CancellationError {
                await outcome.record(.cancelled)
            } catch {
                await outcome.record(.unexpectedError)
            }
        }
        try await factory.waitForRequestCount(2)
        try await promotionGate.waitForWaiterCount(1)
        await old.emit(.session(generationID: 51, .resumableHandle("H2")))
        try await recorder.waitForEvent(.session(
            generationID: 51,
            .resumableHandle("H2")
        ))

        #expect(await outcome.value == nil)
        #expect(await old.sentInputs == [first])
        await promotionGate.open()
        await waitingSend.value

        #expect(await outcome.value == .succeeded)
        #expect(await old.sentInputs == [first])
        #expect(await old.endStreamCount == 0)
        #expect(await candidate.submittedCommands == [.audio(first), .audio(queued)])
        #expect(await old.closeCount == 1)
        #expect(await candidate.closeCount == 0)
        try await recorder.waitForEvent(.session(
            generationID: 51,
            .recovery(.reconnected)
        ))
        await session.close()
        collector.cancel()
    }

    @Test func replayCapacityWaitersPreserveFIFOOrder() async throws {
        let clock = TestSessionClock()
        let setupGate = CancellationGate()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate, setup: setupGate)]
        )
        let session = ResilientTranslationSession(
            factory: factory,
            clock: clock,
            rotationInterval: .seconds(60),
            replayLedgerMaximumBytes: 6_400,
            replayLedgerMaximumCommands: 3
        )
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 52))
        await old.emit(.session(generationID: 52, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 52,
            .resumableHandle("H1")
        ))
        let first = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 52
        )
        let waiterOne = TranslationInput.silence(
            milliseconds: 200,
            mediaRange: 0.1..<0.3,
            segmentID: 2,
            generationID: 52
        )
        try await session.sendAudio(first)

        let firstOutcome = SendOutcomeRecorder()
        let firstWaiter = Task {
            do {
                try await session.sendAudio(waiterOne)
                await firstOutcome.record(.succeeded)
            } catch let error as TranslationEngineError {
                await firstOutcome.record(.engineError(error))
            } catch is CancellationError {
                await firstOutcome.record(.cancelled)
            } catch {
                await firstOutcome.record(.unexpectedError)
            }
        }
        try await factory.waitForRequestCount(2)
        let secondOutcome = SendOutcomeRecorder()
        let secondWaiter = Task {
            do {
                try await session.endStream()
                await secondOutcome.record(.succeeded)
            } catch let error as TranslationEngineError {
                await secondOutcome.record(.engineError(error))
            } catch is CancellationError {
                await secondOutcome.record(.cancelled)
            } catch {
                await secondOutcome.record(.unexpectedError)
            }
        }
        await setupGate.open()
        try await recorder.waitForEvent(.session(
            generationID: 52,
            .recovery(.reconnected)
        ))
        await candidate.emit(.session(generationID: 52, .resumableHandle("H2")))
        try await recorder.waitForEvent(.session(
            generationID: 52,
            .resumableHandle("H2")
        ))
        await firstWaiter.value
        await secondWaiter.value

        #expect(await firstOutcome.value == .succeeded)
        #expect(await secondOutcome.value == .succeeded)
        #expect(await old.submittedCommands == [.audio(first)])
        #expect(await candidate.submittedCommands == [
            .audio(first),
            .audio(waiterOne),
            .endStream,
        ])
        #expect(await old.closeCount == 1)
        #expect(await candidate.closeCount == 0)
        await session.close()
        collector.cancel()
    }

    @Test func cancelledReplayCapacityWaiterNeverSends() async throws {
        let clock = TestSessionClock()
        let setupGate = CancellationGate()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate, setup: setupGate)]
        )
        let session = ResilientTranslationSession(
            factory: factory,
            clock: clock,
            rotationInterval: .seconds(60),
            replayLedgerMaximumCommands: 1
        )
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 53))
        await old.emit(.session(generationID: 53, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 53,
            .resumableHandle("H1")
        ))
        let first = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 53
        )
        let cancelled = TranslationInput.silence(
            mediaRange: 0.1..<0.2,
            segmentID: 2,
            generationID: 53
        )
        try await session.sendAudio(first)
        let waitingSend = Task { () -> SendOutcome in
            do {
                try await session.sendAudio(cancelled)
                return .succeeded
            } catch let error as TranslationEngineError {
                return .engineError(error)
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .unexpectedError
            }
        }
        try await factory.waitForRequestCount(2)
        waitingSend.cancel()
        await setupGate.open()
        try await recorder.waitForEvent(.session(
            generationID: 53,
            .recovery(.reconnected)
        ))
        await candidate.emit(.session(generationID: 53, .resumableHandle("H2")))
        try await recorder.waitForEvent(.session(
            generationID: 53,
            .resumableHandle("H2")
        ))

        #expect(await waitingSend.value == .cancelled)
        #expect(await old.submittedCommands == [.audio(first)])
        #expect(await candidate.submittedCommands == [.audio(first)])
        #expect(await old.closeCount == 1)
        #expect(await candidate.closeCount == 0)
        await session.close()
        collector.cancel()
    }

    @Test func staleCapacityRecoveryTriggerDoesNotStartSecondRecovery() async throws {
        let clock = TestSessionClock()
        let candidateSetupGate = CancellationGate()
        let candidatePromotionGate = AsyncGate()
        let unwantedSetupGate = CancellationGate()
        let triggerExecutor = ControlledCapacityRecoveryTriggerExecutor()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let unwantedCandidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(
                    candidate,
                    setup: candidateSetupGate,
                    promotion: candidatePromotionGate
                ),
                .candidate(unwantedCandidate, setup: unwantedSetupGate),
            ]
        )
        let session = ResilientTranslationSession(
            factory: factory,
            clock: clock,
            rotationInterval: .seconds(60),
            replayLedgerMaximumCommands: 1,
            capacityRecoveryTriggerExecutor: { operation in
                await triggerExecutor.execute(operation)
            }
        )
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 54))
        await old.emit(.session(generationID: 54, .resumableHandle("H1")))
        try await recorder.waitForEvent(.session(
            generationID: 54,
            .resumableHandle("H1")
        ))
        let first = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 54
        )
        let queued = TranslationInput.silence(
            mediaRange: 0.1..<0.2,
            segmentID: 2,
            generationID: 54
        )
        try await session.sendAudio(first)

        await old.emit(.fault(generationID: 54, .disconnected))
        try await factory.waitForRequestCount(2)
        let reconnecting = TranslationEvent.session(
            generationID: 54,
            .recovery(.reconnecting(attempt: 1, retryDelay: nil))
        )
        try await recorder.waitForEvent(reconnecting)

        let waitingSend = Task { try await session.sendAudio(queued) }
        try await triggerExecutor.waitForScheduledCount(1)
        await candidateSetupGate.open()
        try await candidatePromotionGate.waitForWaiterCount(1)
        await old.emit(.session(generationID: 54, .resumableHandle("H2")))
        try await recorder.waitForEvent(.session(
            generationID: 54,
            .resumableHandle("H2")
        ))
        await candidatePromotionGate.open()
        try await recorder.waitForEvent(.session(
            generationID: 54,
            .recovery(.reconnected)
        ))
        try await waitingSend.value
        #expect(await candidate.submittedCommands == [.audio(first), .audio(queued)])

        await triggerExecutor.runAllAndOpen()
        await candidate.emit(.session(generationID: 54, .resumableHandle("H3")))
        try await recorder.waitForEvent(.session(
            generationID: 54,
            .resumableHandle("H3")
        ))

        #expect(await factory.requestCount == 2)
        #expect((await recorder.events).filter { $0 == reconnecting }.count == 1)
        await session.close()
        collector.cancel()
    }

    @Test func closeClearsReplayStateAcrossGeneration() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let staleCandidate = ScriptedTranslationEngine()
        let nextGeneration = ScriptedTranslationEngine()
        let setupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(staleCandidate, setup: setupGate),
                .candidate(nextGeneration),
            ]
        )
        let firstSession = ResilientTranslationSession(factory: factory, clock: clock)
        let firstRecorder = ResilientEventRecorder()
        let firstCollector = record(firstSession.events(), into: firstRecorder)
        try await firstSession.open(.japaneseToSimplifiedChinese(generationID: 47))
        await old.emit(.session(generationID: 47, .resumableHandle("H1")))
        try await firstRecorder.waitForEvent(.session(
            generationID: 47,
            .resumableHandle("H1")
        ))
        let oldInput = TranslationInput.silence(
            mediaRange: 0.0..<0.1,
            segmentID: 1,
            generationID: 47
        )
        try await firstSession.sendAudio(oldInput)
        let staleResume = Task { try await firstSession.resume(handle: "H1") }
        try await factory.waitForRequestCount(2)

        await firstSession.close()
        try await firstRecorder.waitForEvent(.session(generationID: 47, .closed))
        await setupGate.open()
        await #expect(throws: TranslationEngineError.setupRejected) {
            try await staleResume.value
        }
        let secondSession = ResilientTranslationSession(factory: factory, clock: clock)
        try await secondSession.open(.japaneseToSimplifiedChinese(generationID: 48))

        #expect(await staleCandidate.sentInputs.isEmpty)
        #expect(await staleCandidate.endStreamCount == 0)
        #expect(await staleCandidate.closeCount == 1)
        #expect(await old.closeCount == 1)
        #expect(await nextGeneration.sentInputs.isEmpty)
        #expect(await nextGeneration.endStreamCount == 0)
        #expect(await nextGeneration.closeCount == 0)
        #expect(await factory.requests.map(\.configuration.generationID) == [47, 47, 48])
        #expect(await factory.requests.map(\.resumeHandle) == [nil, "H1", nil])
        await secondSession.close()
        firstCollector.cancel()
    }

    @Test func promotionWaitsForWatermarkEndingHandleBeforeFinalValidation() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let staleCandidate = ScriptedTranslationEngine()
        let handleClockGate = AsyncGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(
                    staleCandidate,
                    promotionAction: {
                        await clock.gateNextNowRead(with: handleClockGate)
                        await old.emit(.session(
                            generationID: 46,
                            .resumableHandle("new-watermark-handle")
                        ))
                        try? await clock.waitForBlockedNowReadCount(1)
                    }
                ),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 46))
        await old.emit(.session(generationID: 46, .resumableHandle("old-watermark-handle")))
        try await recorder.waitForEvent(.session(
            generationID: 46,
            .resumableHandle("old-watermark-handle")
        ))

        let resuming = Task { try await session.resume(handle: "old-watermark-handle") }
        try await factory.waitForPreparedCount(2)
        await handleClockGate.open()
        try await recorder.waitForEvent(.session(
            generationID: 46,
            .resumableHandle("new-watermark-handle")
        ))
        try await resuming.value
        #expect(await factory.promotedCount == 2)
        #expect(await old.closeCount == 1)
        #expect(await staleCandidate.closeCount == 0)
        await session.close()
        collector.cancel()
    }

    @Test func promotionHasNoSecondPostDrainClockWindowForHandleExpiryOrSupersession() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let promotionGate = AsyncGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(candidate, promotion: promotionGate),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 42))
        await old.emit(.session(generationID: 42, .resumableHandle("deadline-window")))
        try await recorder.waitForEvent(.session(
            generationID: 42,
            .resumableHandle("deadline-window")
        ))

        let resuming = Task { try await session.resume(handle: "deadline-window") }
        try await promotionGate.waitForWaiterCount(1)
        let readsBeforePostDrain = await clock.nowReadCount
        await promotionGate.open()
        try await old.waitForCloseCount(1)

        #expect(await clock.nowReadCount == readsBeforePostDrain + 1)
        try await resuming.value
        await session.close()
        collector.cancel()
    }

    @Test func failedExplicitResumeContinuesConcurrentFaultRecovery() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let replacement = ScriptedTranslationEngine()
        let manualSetupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .failure(.setup, setup: manualSetupGate),
                .candidate(replacement),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 43))
        await old.emit(.session(generationID: 43, .resumableHandle("manual-outage")))
        try await recorder.waitForEvent(.session(
            generationID: 43,
            .resumableHandle("manual-outage")
        ))

        let manualResume = Task { try await session.resume(handle: "manual-outage") }
        try await factory.waitForRequestCount(2)
        await old.emit(.fault(generationID: 43, .disconnected))
        try await recorder.waitForEvent(.fault(generationID: 43, .disconnected))
        try await clock.waitForSleep(until: .seconds(15))
        await manualSetupGate.open()
        await #expect(throws: ScriptedFailure.setup) {
            try await manualResume.value
        }

        try await factory.waitForRequestCount(3)
        try await old.waitForCloseCount(1)
        try await recorder.waitForEvent(.session(
            generationID: 43,
            .recovery(.reconnected)
        ))
        #expect(!(await clock.registeredDeadlines).contains(.seconds(15)))
        await session.close()
        collector.cancel()
    }

    @Test func failedExplicitResumeContinuesConcurrentGoAwayRecovery() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let replacement = ScriptedTranslationEngine()
        let manualSetupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .failure(.setup, setup: manualSetupGate),
                .candidate(replacement),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 47))
        await old.emit(.session(generationID: 47, .resumableHandle("manual-go-away")))
        try await recorder.waitForEvent(.session(
            generationID: 47,
            .resumableHandle("manual-go-away")
        ))

        let manualResume = Task { try await session.resume(handle: "manual-go-away") }
        try await factory.waitForRequestCount(2)
        await old.emit(try goAwayFixture(generationID: 47))
        try await recorder.waitForEvent(try goAwayFixture(generationID: 47))
        await manualSetupGate.open()
        await #expect(throws: ScriptedFailure.setup) {
            try await manualResume.value
        }

        try await factory.waitForRequestCount(3)
        try await old.waitForCloseCount(1)
        try await recorder.waitForEvent(.session(
            generationID: 47,
            .recovery(.reconnected)
        ))
        await session.close()
        collector.cancel()
    }

    @Test func failedExplicitResumePreservesConcurrentFaultBudgetUntilDegradation() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let manualSetupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .failure(.setup, setup: manualSetupGate),
            ] + Array(repeating: .failure(.setup), count: 8)
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 44))
        await old.emit(.session(generationID: 44, .resumableHandle("manual-degrade")))
        try await recorder.waitForEvent(.session(
            generationID: 44,
            .resumableHandle("manual-degrade")
        ))

        let manualResume = Task { try await session.resume(handle: "manual-degrade") }
        try await factory.waitForRequestCount(2)
        await old.emit(.fault(generationID: 44, .rateLimited))
        try await recorder.waitForEvent(.fault(generationID: 44, .rateLimited))
        try await clock.waitForSleep(until: .seconds(15))
        await manualSetupGate.open()
        await #expect(throws: ScriptedFailure.setup) {
            try await manualResume.value
        }
        try await factory.waitForRequestCount(3)
        await clock.advance(to: .seconds(15))

        try await recorder.waitForEvent(originalDegradationEvent(generationID: 44))
        #expect(await factory.requestCount >= 3)
        await session.close()
        collector.cancel()
    }

    @Test func automaticRecoverySelectsNewHandlePublishedDuringClockRead() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let staleCandidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(staleCandidate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 39))
        await old.emit(.session(generationID: 39, .resumableHandle("older-handle")))
        try await recorder.waitForEvent(.session(
            generationID: 39,
            .resumableHandle("older-handle")
        ))

        let nowGate = AsyncGate()
        await clock.gateNextNowRead(with: nowGate)
        await clock.advance(by: .seconds(9 * 60))
        try await clock.waitForBlockedNowReadCount(1)
        await old.emit(.session(generationID: 39, .resumableHandle("newer-handle")))
        try await recorder.waitForEvent(.session(
            generationID: 39,
            .resumableHandle("newer-handle")
        ))
        await nowGate.open()
        try await factory.waitForRequestCount(2)

        #expect(await factory.requests[1].resumeHandle == "newer-handle")
        await session.close()
        collector.cancel()
    }

    @Test func failureBudgetUsesCoverageThenRequestsPauseAndDegradesAtFifteenSeconds() async throws {
        let clock = TestSessionClock()
        let active = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(active)] + Array(repeating: .failure(.setup), count: 12)
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 19))
        await session.updateBufferCoverage(BufferCoverage(chinese: 6, bed: 5))

        await active.emit(try rateLimitFixture(generationID: 19))
        try await factory.waitForRequestCount(2)
        try await clock.waitForSleep(until: .milliseconds(250))
        try await clock.waitForSleep(until: .seconds(15))
        #expect(!(await recorder.events).contains(protectivePauseEvent(generationID: 19)))

        await session.updateBufferCoverage(BufferCoverage(chinese: 2.9, bed: 4))
        try await recorder.waitForEvent(protectivePauseEvent(generationID: 19))

        await clock.advance(to: .seconds(15))
        try await recorder.waitForEvent(originalDegradationEvent(generationID: 19))
        let events = await recorder.events
        #expect(events.filter { $0 == protectivePauseEvent(generationID: 19) }.count == 1)
        #expect(events.filter { $0 == originalDegradationEvent(generationID: 19) }.count == 1)
        await session.close()
        collector.cancel()
    }

    @Test func simultaneousTimerGoAwayAndFaultStartOnlyOneCandidateLoop() async throws {
        let clock = TestSessionClock()
        let active = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let setup = AsyncGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(active), .candidate(candidate, promotion: setup)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 20))
        await session.updateBufferCoverage(BufferCoverage(chinese: 2.5, bed: 5))
        await active.emit(.session(generationID: 20, .resumableHandle("resume-race")))
        try await recorder.waitForEvent(.session(
            generationID: 20,
            .resumableHandle("resume-race")
        ))

        await clock.advance(by: .seconds(9 * 60))
        await active.emit(try goAwayFixture(generationID: 20))
        await active.emit(try rateLimitFixture(generationID: 20))
        try await factory.waitForRequestCount(2)
        #expect(await factory.requestCount == 2)
        let firstAttempt = TranslationEvent.session(
            generationID: 20,
            .recovery(.reconnecting(attempt: 1, retryDelay: nil))
        )
        try await recorder.waitForEvent(firstAttempt)
        #expect((await recorder.events).filter { $0 == firstAttempt }.count == 1)
        try await recorder.waitForEvent(protectivePauseEvent(generationID: 20))
        try await clock.waitForSleep(until: .seconds(9 * 60 + 15))
        await clock.advance(by: .seconds(15))
        try await recorder.waitForEvent(originalDegradationEvent(generationID: 20))
        #expect(await factory.requestCount == 2)

        await setup.open()
        try await active.waitForCloseCount(1)
        #expect(await factory.requestCount == 2)
        await session.close()
        collector.cancel()
    }

    @Test func closeDuringInitialCandidateSetupRejectsAndClosesCandidate() async throws {
        let clock = TestSessionClock()
        let candidate = ScriptedTranslationEngine()
        let setup = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(candidate, setup: setup)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let opening = Task {
            try await session.open(.japaneseToSimplifiedChinese(generationID: 24))
        }
        try await factory.waitForRequestCount(1)

        await session.close()
        await setup.open()
        await #expect(throws: TranslationEngineError.setupRejected) {
            try await opening.value
        }
        #expect(await candidate.closeCount == 1)
    }

    @Test func closeDuringCandidatePreparationClosesOldAndCandidate() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let preparation = AsyncGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(candidate, promotion: preparation),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 25))
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        await old.emit(.session(generationID: 25, .resumableHandle("resume-close")))
        try await recorder.waitForEvent(.session(
            generationID: 25,
            .resumableHandle("resume-close")
        ))

        await clock.advance(by: .seconds(9 * 60))
        try await factory.waitForRequestCount(2)
        await session.close()
        await preparation.open()

        try await old.waitForCloseCount(1)
        try await candidate.waitForCloseCount(1)
        #expect(await old.closeCount == 1)
        #expect(await candidate.closeCount == 1)
        collector.cancel()
    }

    @Test func rotationWithoutResumeHandleRejectsCandidateAndKeepsPendingAudioOnOldConnection() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let rejected = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(rejected)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 26))

        let pending = TranslationInput.silence(
            mediaRange: 26.0..<26.5,
            segmentID: 26_001,
            generationID: 26
        )
        try await session.sendAudio(pending)
        await clock.advance(by: .seconds(9 * 60))
        try await rejected.waitForCloseCount(1)
        try await recorder.waitForEvent(.session(
            generationID: 26,
            .recovery(.reconnecting(attempt: 2, retryDelay: .milliseconds(250)))
        ))

        #expect(await old.sentInputs == [pending])
        #expect(await rejected.sentInputs.isEmpty)
        #expect(await old.closeCount == 0)
        await old.emit(.output(output(sequence: 1, generationID: 26)))
        try await recorder.waitForOutputCount(1)
        await session.close()
        collector.cancel()
    }

    @Test func endStreamDrainsBeforePromotionClosesOldConnection() async throws {
        let clock = TestSessionClock()
        let endGate = AsyncGate()
        let old = ScriptedTranslationEngine(endStreamGate: endGate)
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 27))
        await old.emit(.session(generationID: 27, .resumableHandle("resume-eos")))
        try await recorder.waitForEvent(.session(
            generationID: 27,
            .resumableHandle("resume-eos")
        ))

        let ending = Task { try await session.endStream() }
        try await old.waitForEndStreamCount(1)
        await clock.advance(by: .seconds(9 * 60))
        try await factory.waitForRequestCount(2)
        #expect(await old.closeCount == 0)

        await endGate.open()
        try await ending.value
        try await old.waitForCloseCount(1)
        #expect(await old.endStreamCount == 1)
        await session.close()
        collector.cancel()
    }

    @Test func bufferedFutureSequenceSurvivesPromotion() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 28))
        await old.emit(.session(generationID: 28, .resumableHandle("resume-buffer")))
        try await recorder.waitForEvent(.session(
            generationID: 28,
            .resumableHandle("resume-buffer")
        ))
        await old.emit(.output(output(sequence: 2, generationID: 28)))
        #expect(await recorder.outputs.isEmpty)

        await clock.advance(by: .seconds(9 * 60))
        try await old.waitForCloseCount(1)
        await candidate.emit(.output(output(sequence: 1, generationID: 28)))
        try await recorder.waitForOutputCount(2)
        #expect(await recorder.outputs.map(\.responseSequence) == [1, 2])
        await session.close()
        collector.cancel()
    }

    @Test func promotionDrainsBlockedPredecessorEventsThroughFrozenWatermark() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(
                    candidate,
                    handoffWatermark: 2,
                    promotionAction: {
                    await old.emit(.output(output(sequence: 2, generationID: 33)))
                    await old.emit(.output(output(sequence: 1, generationID: 33)))
                    }
                ),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 33))
        await old.emit(.session(generationID: 33, .resumableHandle("resume-watermark")))
        try await recorder.waitForEvent(.session(
            generationID: 33,
            .resumableHandle("resume-watermark")
        ))
        await old.holdEvents()

        await clock.advance(by: .seconds(9 * 60))
        try await factory.waitForPreparedCount(2)
        #expect(await old.closeCount == 0)
        #expect(await recorder.outputs.isEmpty)

        await old.releaseHeldEvents()
        try await recorder.waitForOutputCount(2)
        try await old.waitForCloseCount(1)
        #expect(await recorder.outputs.map(\.responseSequence) == [1, 2])
        await session.close()
        collector.cancel()
    }

    @Test func promotionDrainsEveryBufferedOutputAtTheFrozenSequence() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let first = incrementalOutput(
            sequence: 1,
            generationID: 41,
            transcription: .partial("first")
        )
        let second = incrementalOutput(
            sequence: 1,
            generationID: 41,
            transcription: .final("first second")
        )
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(
                    candidate,
                    handoffWatermark: 1,
                    promotionAction: {
                        await old.emit(.output(first))
                        await old.emit(.output(second))
                    }
                ),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 41))
        await old.emit(.session(generationID: 41, .resumableHandle("resume-same-sequence")))
        try await recorder.waitForEvent(.session(
            generationID: 41,
            .resumableHandle("resume-same-sequence")
        ))
        await old.holdEvents()

        await clock.advance(by: .seconds(9 * 60))
        try await factory.waitForPreparedCount(2)
        await old.releaseNextHeldEvent()
        try await recorder.waitForOutputCount(1)
        try #require(await old.closeCount == 0)

        await old.releaseNextHeldEvent()
        try await recorder.waitForOutputCount(2)
        try await old.waitForCloseCount(1)

        #expect(await recorder.outputs == [first, second])
        await session.close()
        collector.cancel()
    }

    @Test func goAwayCandidateSetupTimeoutRetriesAndUsesOutageBudget() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let lateCandidate = ScriptedTranslationEngine()
        let replacement = ScriptedTranslationEngine()
        let setupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .candidate(lateCandidate, setup: setupGate),
                .candidate(replacement),
            ]
        )
        let session = ResilientTranslationSession(
            factory: factory,
            clock: clock,
            rotationInterval: ResilientTranslationSession.proactiveRotationInterval,
            candidateSetupTimeout: .seconds(4)
        )
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 29))
        await session.updateBufferCoverage(BufferCoverage(chinese: 2.5, bed: 5))
        await old.emit(.session(generationID: 29, .resumableHandle("resume-timeout")))
        try await recorder.waitForEvent(.session(
            generationID: 29,
            .resumableHandle("resume-timeout")
        ))

        await old.emit(try goAwayFixture(generationID: 29))
        try await factory.waitForRequestCount(2)
        try await recorder.waitForEvent(.session(
            generationID: 29,
            .recovery(.reconnecting(attempt: 1, retryDelay: nil))
        ))
        try await clock.waitForSleep(until: .seconds(4))
        #expect(!(await recorder.events).contains(protectivePauseEvent(generationID: 29)))
        #expect(!(await clock.registeredDeadlines).contains(.seconds(15)))
        await clock.advance(to: .seconds(4))
        try await recorder.waitForEvent(protectivePauseEvent(generationID: 29))
        try await clock.waitForSleep(until: .seconds(19))
        try await clock.waitForSleep(until: .milliseconds(4_250))
        await clock.advance(by: .milliseconds(250))
        try await factory.waitForRequestCount(3)
        try await old.waitForCloseCount(1)

        await setupGate.open()
        try await lateCandidate.waitForCloseCount(1)
        #expect(!(await recorder.events).contains(originalDegradationEvent(generationID: 29)))
        await session.close()
        collector.cancel()
    }

    @Test func initialCandidateAllowsSlowTokenAndWebSocketSetupLatency() async throws {
        let clock = TestSessionClock()
        let candidate = ScriptedTranslationEngine()
        let setupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(candidate, setup: setupGate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let opening = Task {
            try await session.open(.japaneseToSimplifiedChinese(generationID: 42))
        }

        try await factory.waitForRequestCount(1)
        try await clock.waitForSleep(
            until: ResilientTranslationSession.candidateSetupTimeout
        )
        await clock.advance(to: .seconds(20))
        await setupGate.open()

        try await opening.value
        #expect(await candidate.closeCount == 0)
        await session.close()
    }

    @Test func goAwayHealthySetupOverlapDoesNotStartOutageBudgetOrProtectivePause() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let setupGate = CancellationGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate, setup: setupGate)]
        )
        let session = ResilientTranslationSession(
            factory: factory,
            clock: clock,
            rotationInterval: ResilientTranslationSession.proactiveRotationInterval,
            candidateSetupTimeout: .seconds(4)
        )
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 37))
        await session.updateBufferCoverage(BufferCoverage(chinese: 2.5, bed: 5))
        await old.emit(.session(generationID: 37, .resumableHandle("resume-overlap")))
        try await recorder.waitForEvent(.session(
            generationID: 37,
            .resumableHandle("resume-overlap")
        ))

        await old.emit(try goAwayFixture(generationID: 37))
        try await factory.waitForRequestCount(2)
        try await clock.waitForSleep(until: .seconds(4))
        #expect(!(await recorder.events).contains(protectivePauseEvent(generationID: 37)))
        #expect(!(await clock.registeredDeadlines).contains(.seconds(15)))

        await setupGate.open()
        try await old.waitForCloseCount(1)
        await session.close()
        collector.cancel()
    }

    @Test func promotionDuringFailureBudgetClockReadCannotReinstateStaleOutage() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let candidate = ScriptedTranslationEngine()
        let promotionGate = AsyncGate()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [.candidate(old), .candidate(candidate, promotion: promotionGate)]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 38))
        await old.emit(.session(generationID: 38, .resumableHandle("resume-budget-race")))
        try await recorder.waitForEvent(.session(
            generationID: 38,
            .resumableHandle("resume-budget-race")
        ))
        await clock.advance(by: .seconds(9 * 60))
        try await factory.waitForRequestCount(2)
        try await promotionGate.waitForWaiterCount(1)

        let firstNowGate = AsyncGate()
        await clock.gateNextNowRead(with: firstNowGate)
        await old.emit(try rateLimitFixture(generationID: 38))
        try await clock.waitForBlockedNowReadCount(1)
        await promotionGate.open()
        try await old.waitForCloseCount(1)
        #expect(!(await recorder.events).contains(where: {
            $0 == .session(generationID: 38, .recovery(.reconnected))
        }))
        await firstNowGate.open()
        try await recorder.waitForEvent(.session(
            generationID: 38,
            .recovery(.reconnected)
        ))

        await session.updateBufferCoverage(BufferCoverage(chinese: 2.5, bed: 5))
        let secondNowGate = AsyncGate()
        await clock.gateNextNowRead(with: secondNowGate)
        await candidate.emit(.fault(generationID: 38, .disconnected))
        try await recorder.waitForEvent(.fault(generationID: 38, .disconnected))

        #expect(await clock.blockedNowReadCount == 2)
        await secondNowGate.open()
        await session.close()
        collector.cancel()
    }

    @Test func repeatedSetupTimeoutsCancelEveryGeminiCandidateSocket() async throws {
        let clock = TestSessionClock()
        let initial = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let hungConnections = (0..<3).map { _ in
            CandidateGeminiConnection(initialMessages: [])
        }
        let replacement = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let transport = CandidateGeminiTransport(
            connections: [initial] + hungConnections + [replacement]
        )
        let factory = GeminiLiveEngineFactory(
            endpoint: URL(string: "wss://fixture.invalid/live")!,
            tokens: EphemeralTokenBroker(
                keychain: KeychainStore(backend: CandidateKeychainBackend()),
                http: CandidateTokenHTTPClient()
            ),
            transport: transport
        )
        let session = ResilientTranslationSession(
            factory: factory,
            clock: clock,
            rotationInterval: ResilientTranslationSession.proactiveRotationInterval,
            candidateSetupTimeout: .seconds(4)
        )
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 36))
        initial.deliver(candidateHandleMessage("resume-cancel"))
        try await recorder.waitForEvent(.session(
            generationID: 36,
            .resumableHandle("resume-cancel")
        ))
        initial.deliver(candidateGoAwayMessage())

        let timeoutDeadlines: [Duration] = [.seconds(4), .milliseconds(8_250), .milliseconds(12_750)]
        let retryDeadlines: [Duration] = [.milliseconds(4_250), .milliseconds(8_750), .milliseconds(13_750)]
        for index in hungConnections.indices {
            try await transport.waitForConnectionCount(index + 2)
            try await hungConnections[index].waitForSentCount(1)
            try await clock.waitForSleep(until: timeoutDeadlines[index])
            await clock.advance(to: timeoutDeadlines[index])
            try await clock.waitForSleep(until: retryDeadlines[index])

            #expect(hungConnections[index].closeCount == 1)
            #expect(hungConnections[index].pendingReceiveCount == 0)
            hungConnections[index].deliver(candidateSetupCompleteMessage())
            await clock.advance(to: retryDeadlines[index])
        }

        try await transport.waitForConnectionCount(5)
        try await initial.waitForCloseCount(1)
        #expect(hungConnections.allSatisfy { $0.closeCount == 1 })
        #expect(hungConnections.allSatisfy { $0.pendingReceiveCount == 0 })
        await session.close()
        collector.cancel()
    }

    @Test func proactiveCandidateFailureDoesNotConsumeOutageBudgetWhileOldIsHealthy() async throws {
        let clock = TestSessionClock()
        let old = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: [
                .candidate(old),
                .failure(.setup),
            ]
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 30))
        await session.updateBufferCoverage(BufferCoverage(chinese: 2.5, bed: 5))
        await old.emit(.session(generationID: 30, .resumableHandle("resume-proactive")))
        try await recorder.waitForEvent(.session(
            generationID: 30,
            .resumableHandle("resume-proactive")
        ))

        await clock.advance(by: .seconds(9 * 60))
        try await factory.waitForRequestCount(2)
        try await recorder.waitForEvent(.session(
            generationID: 30,
            .recovery(.reconnecting(attempt: 1, retryDelay: nil))
        ))
        try await clock.waitForSleep(until: .seconds(9 * 60) + .milliseconds(250))
        #expect(!(await clock.registeredDeadlines).contains(.seconds(9 * 60 + 15)))
        #expect(!(await recorder.events).contains(protectivePauseEvent(generationID: 30)))
        #expect(!(await recorder.events).contains(originalDegradationEvent(generationID: 30)))
        #expect(await old.closeCount == 0)

        await session.close()
        collector.cancel()
    }

    @Test func virtualNinetyMinuteRunRotatesAtLeastNineTimesWithoutSequenceDamage() async throws {
        let clock = TestSessionClock()
        let engines = (0..<12).map { _ in ScriptedTranslationEngine() }
        let factory = ScriptedEngineFactory(
            clock: clock,
            plans: engines.map { .candidate($0) }
        )
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let recorder = ResilientEventRecorder()
        let collector = record(session.events(), into: recorder)
        try await session.open(.japaneseToSimplifiedChinese(generationID: 21))

        var connectionIndex = 0
        var sequence: UInt64 = 1
        await engines[connectionIndex].emit(.session(
            generationID: 21,
            .resumableHandle("resume-0")
        ))
        try await recorder.waitForEvent(.session(
            generationID: 21,
            .resumableHandle("resume-0")
        ))
        await engines[connectionIndex].emit(.output(output(
            sequence: Int(sequence),
            generationID: 21
        )))
        for minuteBlock in 1...10 {
            await clock.advance(by: .seconds(9 * 60))
            try await engines[connectionIndex].waitForCloseCount(1)
            connectionIndex += 1
            await engines[connectionIndex].emit(.session(
                generationID: 21,
                .resumableHandle("resume-\(connectionIndex)")
            ))
            try await recorder.waitForEvent(.session(
                generationID: 21,
                .resumableHandle("resume-\(connectionIndex)")
            ))
            await engines[connectionIndex - 1].emit(.output(output(
                sequence: Int(sequence + 1),
                generationID: 20
            )))
            await engines[connectionIndex].emit(.output(output(
                sequence: Int(sequence),
                generationID: 21
            )))
            sequence += 1
            await engines[connectionIndex].emit(.output(output(
                sequence: Int(sequence),
                generationID: 21
            )))
            try await recorder.waitForOutputCount(Int(sequence))

            if minuteBlock == 5 {
                await engines[connectionIndex].emit(try goAwayFixture(generationID: 21))
                try await engines[connectionIndex].waitForCloseCount(1)
                connectionIndex += 1
                await engines[connectionIndex].emit(.session(
                    generationID: 21,
                    .resumableHandle("resume-\(connectionIndex)")
                ))
                try await recorder.waitForEvent(.session(
                    generationID: 21,
                    .resumableHandle("resume-\(connectionIndex)")
                ))
            }
        }
        try await recorder.waitForOutputCount(Int(sequence))

        let outputs = await recorder.outputs
        #expect(outputs.map(\.responseSequence) == (1...sequence).map { $0 })
        #expect(outputs.allSatisfy { $0.generationID == 21 })
        #expect(await factory.promotedCount >= 10)
        #expect(await factory.requests.dropFirst().allSatisfy { $0.resumeHandle != nil })
        await session.close()
        collector.cancel()
    }

    @Test func geminiFactoryUsesOneSetupAndTransfersPendingFIFOAtPromotion() async throws {
        let firstConnection = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let secondConnection = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let transport = CandidateGeminiTransport(
            connections: [firstConnection, secondConnection]
        )
        let tokenHTTP = CandidateTokenHTTPClient()
        let broker = EphemeralTokenBroker(
            keychain: KeychainStore(backend: CandidateKeychainBackend()),
            http: tokenHTTP
        )
        let factory = GeminiLiveEngineFactory(
            endpoint: URL(string: "wss://fixture.invalid/live")!,
            tokens: broker,
            transport: transport
        )
        let configuration = TranslationConfiguration.japaneseToSimplifiedChinese(
            generationID: 22
        )
        let sessionID = UUID()

        let first = try await factory.makeCandidate(TranslationEngineCandidateRequest(
            sessionID: sessionID,
            configuration: configuration,
            resumeHandle: nil
        ))
        _ = await first.prepareForPromotion(afterResponseSequence: 0)
        await first.commitPromotion()
        try await first.engine.sendAudio(TranslationInput.silence(
            mediaRange: 22.0..<22.5,
            segmentID: 22_001,
            generationID: 22
        ))
        try await first.engine.sendAudio(TranslationInput.silence(
            mediaRange: 22.5..<23.0,
            segmentID: 22_002,
            generationID: 22
        ))
        try await firstConnection.waitForSentCount(3)

        let second = try await factory.makeCandidate(TranslationEngineCandidateRequest(
            sessionID: sessionID,
            configuration: configuration,
            resumeHandle: "resume-on-first-setup"
        ))
        try await secondConnection.waitForSentCount(1)
        #expect(await tokenHTTP.requestCount == 2)
        #expect(transport.connectionCount == 2)
        #expect(try setupHandle(in: secondConnection.sentMessages[0]) == "resume-on-first-setup")
        #expect(firstConnection.closeCount == 0)

        var iterator = second.engine.events().makeAsyncIterator()
        _ = await second.prepareForPromotion(afterResponseSequence: 0)
        try await second.engine.sendAudio(.silence(
            mediaRange: 23.0..<23.1,
            segmentID: 22_003,
            generationID: 22
        ))
        await second.commitPromotion()
        secondConnection.deliver(candidateOutputMessage())
        secondConnection.deliver(candidateOutputMessage())
        secondConnection.deliver(candidateOutputMessage())
        let firstOutput = try await nextResilientOutput(from: &iterator)
        let secondOutput = try await nextResilientOutput(from: &iterator)
        let thirdOutput = try #require(
            await nextResilientOutputBeforeFault(from: &iterator)
        )
        #expect([
            firstOutput.sourceSegmentID,
            secondOutput.sourceSegmentID,
            thirdOutput.sourceSegmentID,
        ] == [
            22_001,
            22_002,
            22_003,
        ])
        #expect([
            firstOutput.sourceMediaRange,
            secondOutput.sourceMediaRange,
            thirdOutput.sourceMediaRange,
        ] == [
            22.0..<22.5,
            22.5..<23.0,
            23.0..<23.1,
        ])
        #expect([
            firstOutput.responseSequence,
            secondOutput.responseSequence,
            thirdOutput.responseSequence,
        ] == [1, 2, 3])
        #expect(firstConnection.closeCount == 0)

        await first.engine.close()
        await second.engine.close()
    }

    @Test func geminiFactoryCancellationRestoresPredecessorWithoutRegisteringCandidate() async throws {
        let firstConnection = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let secondConnection = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let thirdConnection = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let transport = CandidateGeminiTransport(
            connections: [firstConnection, secondConnection, thirdConnection]
        )
        let broker = EphemeralTokenBroker(
            keychain: KeychainStore(backend: CandidateKeychainBackend()),
            http: CandidateTokenHTTPClient()
        )
        let factory = GeminiLiveEngineFactory(
            endpoint: URL(string: "wss://fixture.invalid/live")!,
            tokens: broker,
            transport: transport
        )
        let configuration = TranslationConfiguration.japaneseToSimplifiedChinese(
            generationID: 23
        )
        let sessionID = UUID()

        let first = try await factory.makeCandidate(.init(
            sessionID: sessionID,
            configuration: configuration,
            resumeHandle: nil
        ))
        var firstIterator = first.engine.events().makeAsyncIterator()
        _ = await first.prepareForPromotion(afterResponseSequence: 0)
        await first.commitPromotion()
        try await first.engine.sendAudio(.silence(
            mediaRange: 22.8..<22.9,
            segmentID: 23_000,
            generationID: 23
        ))
        try await first.engine.sendAudio(.silence(
            mediaRange: 22.9..<23.0,
            segmentID: 23_001,
            generationID: 23
        ))

        let second = try await factory.makeCandidate(.init(
            sessionID: sessionID,
            configuration: configuration,
            resumeHandle: "cancelled-resume"
        ))
        _ = await second.prepareForPromotion(afterResponseSequence: 0)
        await second.cancelPromotion()
        try await first.engine.sendAudio(.silence(
            mediaRange: 23.0..<23.1,
            segmentID: 23_002,
            generationID: 23
        ))
        firstConnection.deliver(candidateOutputMessage())
        #expect(try await nextResilientOutput(from: &firstIterator).sourceSegmentID == 23_000)

        let third = try await factory.makeCandidate(.init(
            sessionID: sessionID,
            configuration: configuration,
            resumeHandle: "resume-after-cancel"
        ))
        var thirdIterator = third.engine.events().makeAsyncIterator()
        _ = await third.prepareForPromotion(afterResponseSequence: 0)
        await third.commitPromotion()
        thirdConnection.deliver(candidateOutputMessage())
        thirdConnection.deliver(candidateOutputMessage())
        let firstRestoredOutput = try await nextResilientOutput(from: &thirdIterator)
        let secondRestoredOutput = try await nextResilientOutput(from: &thirdIterator)
        #expect([
            firstRestoredOutput.sourceSegmentID,
            secondRestoredOutput.sourceSegmentID,
        ] == [23_001, 23_002])
        #expect([
            firstRestoredOutput.sourceMediaRange,
            secondRestoredOutput.sourceMediaRange,
        ] == [22.9..<23.0, 23.0..<23.1])

        await first.engine.close()
        await second.engine.close()
        await third.engine.close()
    }

    @Test func geminiFactoryTransfersQuietDrainWithoutPredecessorCompletion() async throws {
        let firstConnection = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let secondConnection = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let transport = CandidateGeminiTransport(
            connections: [firstConnection, secondConnection]
        )
        let broker = EphemeralTokenBroker(
            keychain: KeychainStore(backend: CandidateKeychainBackend()),
            http: CandidateTokenHTTPClient()
        )
        let factory = GeminiLiveEngineFactory(
            endpoint: URL(string: "wss://fixture.invalid/live")!,
            tokens: broker,
            transport: transport,
            endStreamQuietPeriod: .milliseconds(200)
        )
        let configuration = TranslationConfiguration.japaneseToSimplifiedChinese(
            generationID: 23
        )
        let sessionID = UUID()

        let first = try await factory.makeCandidate(TranslationEngineCandidateRequest(
            sessionID: sessionID,
            configuration: configuration,
            resumeHandle: nil
        ))
        let firstRecorder = ResilientEventRecorder()
        let firstCollector = record(first.engine.events(), into: firstRecorder)
        _ = await first.prepareForPromotion(afterResponseSequence: 0)
        await first.commitPromotion()
        try await first.engine.sendAudio(.silence(
            mediaRange: 23.0..<23.5,
            segmentID: 23_001,
            generationID: 23
        ))
        firstConnection.deliver(candidatePartialOutputMessage())
        try await firstRecorder.waitForOutputCount(1)
        try await first.engine.endStream()

        let second = try await factory.makeCandidate(TranslationEngineCandidateRequest(
            sessionID: sessionID,
            configuration: configuration,
            resumeHandle: "resume-after-partial-output"
        ))
        let secondRecorder = ResilientEventRecorder()
        let secondCollector = record(second.engine.events(), into: secondRecorder)
        _ = await second.prepareForPromotion(afterResponseSequence: 0)

        try await Task.sleep(for: .milliseconds(300))
        #expect(!(await firstRecorder.events).contains(where: {
            if case .responseCompleted = $0 { true } else { false }
        }))

        await second.commitPromotion()
        _ = await secondRecorder.waitForEvent {
            $0 == .responseCompleted(
                generationID: 23,
                responseSequence: 1,
                reason: .normal
            )
        }
        try await Task.sleep(for: .milliseconds(250))
        let firstCompletions = await firstRecorder.events.filter {
            if case .responseCompleted = $0 { true } else { false }
        }
        let secondCompletions = await secondRecorder.events.filter {
            if case .responseCompleted = $0 { true } else { false }
        }
        #expect(firstCompletions.isEmpty)
        #expect(secondCompletions.count == 1)

        await first.engine.close()
        await second.engine.close()
        firstCollector.cancel()
        secondCollector.cancel()
    }

    @Test func geminiFactoryScopesHandoffCheckpointByResilientSession() async throws {
        let aFirstConnection = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let bFirstConnection = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let aSecondConnection = CandidateGeminiConnection(
            initialMessages: [candidateSetupCompleteMessage()]
        )
        let transport = CandidateGeminiTransport(
            connections: [aFirstConnection, bFirstConnection, aSecondConnection]
        )
        let broker = EphemeralTokenBroker(
            keychain: KeychainStore(backend: CandidateKeychainBackend()),
            http: CandidateTokenHTTPClient()
        )
        let factory = GeminiLiveEngineFactory(
            endpoint: URL(string: "wss://fixture.invalid/live")!,
            tokens: broker,
            transport: transport
        )
        let configuration = TranslationConfiguration.japaneseToSimplifiedChinese(
            generationID: 31
        )
        let sessionA = UUID()
        let sessionB = UUID()

        let aFirst = try await factory.makeCandidate(TranslationEngineCandidateRequest(
            sessionID: sessionA,
            configuration: configuration,
            resumeHandle: nil
        ))
        _ = await aFirst.prepareForPromotion(afterResponseSequence: 0)
        await aFirst.commitPromotion()
        try await aFirst.engine.sendAudio(.silence(
            mediaRange: 31.0..<31.5,
            segmentID: 31_001,
            generationID: 31
        ))
        try await aFirstConnection.waitForSentCount(2)

        let bFirst = try await factory.makeCandidate(TranslationEngineCandidateRequest(
            sessionID: sessionB,
            configuration: configuration,
            resumeHandle: nil
        ))
        _ = await bFirst.prepareForPromotion(afterResponseSequence: 0)
        await bFirst.commitPromotion()
        try await bFirst.engine.sendAudio(.silence(
            mediaRange: 32.0..<32.5,
            segmentID: 32_001,
            generationID: 31
        ))
        try await bFirstConnection.waitForSentCount(2)

        let aSecond = try await factory.makeCandidate(TranslationEngineCandidateRequest(
            sessionID: sessionA,
            configuration: configuration,
            resumeHandle: "resume-session-a"
        ))
        var iterator = aSecond.engine.events().makeAsyncIterator()
        _ = await aSecond.prepareForPromotion(afterResponseSequence: 0)
        await aSecond.commitPromotion()
        aSecondConnection.deliver(candidateOutputMessage())
        let output = try await nextResilientOutput(from: &iterator)
        #expect(output.sourceSegmentID == 31_001)
        #expect(output.sourceMediaRange == 31.0..<31.5)

        await aFirst.engine.close()
        await bFirst.engine.close()
        await aSecond.engine.close()
    }

    @Test func closeWhileRotationDeadlineIsReadCannotInstallCandidateOrReportOpen() async throws {
        let clock = GatedNowClock(gatedAccess: 3)
        let candidate = ScriptedTranslationEngine()
        let factory = ScriptedEngineFactory(clock: clock, plans: [.candidate(candidate)])
        let session = ResilientTranslationSession(factory: factory, clock: clock)
        let opening = Task {
            try await session.open(.japaneseToSimplifiedChinese(generationID: 32))
        }
        try await clock.waitForAccessCount(3)

        await session.close()
        await clock.release()
        await #expect(throws: TranslationEngineError.setupRejected) {
            try await opening.value
        }
        #expect(await candidate.closeCount == 1)
        #expect((await clock.registeredDeadlines).isEmpty)
    }
}

private func output(
    sequence: Int,
    generationID: UInt64 = 16
) -> TranslationOutput {
    TranslationOutput(
        generationID: generationID,
        sourceSegmentID: UInt64(sequence),
        sourceMediaRange: Double(sequence)..<Double(sequence + 1),
        responseSequence: UInt64(sequence),
        pcm: Data([UInt8(sequence % 255), 0]),
        inputTranscription: .final("source-\(sequence)"),
        outputTranscription: .final("target-\(sequence)")
    )
}

private func incrementalOutput(
    sequence: UInt64,
    generationID: UInt64,
    transcription: TranscriptionState
) -> TranslationOutput {
    TranslationOutput(
        generationID: generationID,
        sourceSegmentID: sequence,
        sourceMediaRange: Double(sequence)..<Double(sequence + 1),
        responseSequence: sequence,
        pcm: Data(),
        inputTranscription: .unavailable,
        outputTranscription: transcription
    )
}

private func protectivePauseEvent(generationID: UInt64) -> TranslationEvent {
    .session(generationID: generationID, .recovery(.protectivePauseRequested))
}

private func originalDegradationEvent(generationID: UInt64) -> TranslationEvent {
    .session(generationID: generationID, .recovery(.originalAudioDegradation))
}

private func goAwayFixture(generationID: UInt64) throws -> TranslationEvent {
    let fixture = try GeminiMessageCodec.decodeServer(loadFixtureData("go-away"))
    let timeLeft = try #require(fixture.goAway?.timeLeft)
    let seconds = try #require(Double(timeLeft.dropLast()))
    return .session(generationID: generationID, .goAway(timeLeft: .seconds(seconds)))
}

private func rateLimitFixture(generationID: UInt64) throws -> TranslationEvent {
    let data = try loadFixtureData("rate-limit")
    let wireMessage = try GeminiMessageCodec.decodeServer(data)
    #expect(wireMessage.error?.message == "Resource exhausted")
    return .fault(
        generationID: generationID,
        wireMessage.error?.code == 429 ? .rateLimited : .protocolViolation
    )
}

private func loadFixtureData(_ name: String) throws -> Data {
    let source = URL(fileURLWithPath: #filePath)
    let fixture = source
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/gemini/\(name).json")
    return try Data(contentsOf: fixture)
}

private actor TestSessionClock: ResilientSessionClock {
    private var instant: Duration = .zero
    private var waiters: [ClockWaiter] = []
    private var registrationWaiters: [ClockRegistrationWaiter] = []
    private var nextNowGate: AsyncGate?
    private var nowReads = 0
    private var blockedNowReads = 0
    private var blockedNowReadWaiters: [CountWaiter] = []

    var now: Duration {
        get async {
            nowReads += 1
            if let gate = nextNowGate {
                nextNowGate = nil
                blockedNowReads += 1
                let ready = blockedNowReadWaiters.filter { $0.count <= blockedNowReads }
                blockedNowReadWaiters.removeAll { $0.count <= blockedNowReads }
                ready.forEach { $0.continuation.resume() }
                await gate.wait()
            }
            return instant
        }
    }
    var registeredDeadlines: [Duration] { waiters.map(\.deadline) }
    var nowReadCount: Int { nowReads }
    var blockedNowReadCount: Int { blockedNowReads }

    func sleep(until deadline: Duration) async throws {
        guard deadline > instant else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append(ClockWaiter(
                    id: id,
                    deadline: deadline,
                    continuation: continuation
                ))
                resumeRegistrationWaiters(for: deadline)
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    func advance(by duration: Duration) {
        advance(to: instant + duration)
    }

    func advance(to newInstant: Duration) {
        precondition(newInstant >= instant)
        instant = newInstant
        let ready = waiters.filter { $0.deadline <= instant }
        waiters.removeAll { $0.deadline <= instant }
        for waiter in ready {
            waiter.continuation.resume()
        }
    }

    func waitForSleep(until deadline: Duration) async throws {
        guard !waiters.contains(where: { $0.deadline == deadline }) else { return }
        await withCheckedContinuation {
            registrationWaiters.append(ClockRegistrationWaiter(
                deadline: deadline,
                continuation: $0
            ))
        }
    }

    func gateNextNowRead(with gate: AsyncGate) {
        nextNowGate = gate
    }

    func waitForBlockedNowReadCount(_ count: Int) async throws {
        guard blockedNowReads < count else { return }
        await withCheckedContinuation {
            blockedNowReadWaiters.append(CountWaiter(count, $0))
        }
    }

    private func cancel(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func resumeRegistrationWaiters(for deadline: Duration) {
        let ready = registrationWaiters.filter { $0.deadline == deadline }
        registrationWaiters.removeAll { $0.deadline == deadline }
        ready.forEach { $0.continuation.resume() }
    }
}

private actor GatedNowClock: ResilientSessionClock {
    private let gatedAccess: Int
    private let gate = AsyncGate()
    private var accesses = 0
    private var accessWaiters: [CountWaiter] = []
    private var sleepWaiters: [ClockWaiter] = []

    init(gatedAccess: Int) {
        self.gatedAccess = gatedAccess
    }

    var now: Duration {
        get async {
            accesses += 1
            let ready = accessWaiters.filter { $0.count <= accesses }
            accessWaiters.removeAll { $0.count <= accesses }
            ready.forEach { $0.continuation.resume() }
            if accesses == gatedAccess { await gate.wait() }
            return .zero
        }
    }

    func sleep(until deadline: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepWaiters.append(ClockWaiter(
                    id: id,
                    deadline: deadline,
                    continuation: continuation
                ))
            }
        } onCancel: {
            Task { await self.cancelSleep(id: id) }
        }
    }

    var registeredDeadlines: [Duration] { sleepWaiters.map(\.deadline) }

    func waitForAccessCount(_ count: Int) async throws {
        guard accesses < count else { return }
        await withCheckedContinuation { accessWaiters.append(CountWaiter(count, $0)) }
    }

    func release() async { await gate.open() }

    private func cancelSleep(id: UUID) {
        guard let index = sleepWaiters.firstIndex(where: { $0.id == id }) else { return }
        sleepWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

private struct ClockWaiter: Sendable {
    let id: UUID
    let deadline: Duration
    let continuation: CheckedContinuation<Void, Error>
}

private struct ClockRegistrationWaiter: Sendable {
    let deadline: Duration
    let continuation: CheckedContinuation<Void, Never>
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var totalWaiters = 0
    private var waiterCountWaiters: [CountWaiter] = []

    func wait() async {
        guard !isOpen else { return }
        totalWaiters += 1
        let ready = waiterCountWaiters.filter { $0.count <= totalWaiters }
        waiterCountWaiters.removeAll { $0.count <= totalWaiters }
        ready.forEach { $0.continuation.resume() }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    func waitForWaiterCount(_ count: Int) async throws {
        guard totalWaiters < count else { return }
        await withCheckedContinuation {
            waiterCountWaiters.append(CountWaiter(count, $0))
        }
    }
}

private actor CancellationGate {
    private var isOpen = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func wait() async throws {
        guard !isOpen else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters[id] = $0 }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    func open() {
        isOpen = true
        let pending = waiters.values
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    private func cancel(id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}

private actor ScriptedEngineFactory: TranslationEngineFactory {
    private let clock: any ResilientSessionClock
    private var plans: [CandidatePlan]
    private var recordedRequests: [TranslationEngineCandidateRequest] = []
    private var times: [Duration] = []
    private var preparations = 0
    private var promotions = 0
    private var promotedEngines: [UUID: ScriptedTranslationEngine] = [:]
    private var requestWaiters: [CountWaiter] = []
    private var preparationWaiters: [CountWaiter] = []
    private var promotionWaiters: [CountWaiter] = []

    init(clock: any ResilientSessionClock, plans: [CandidatePlan]) {
        self.clock = clock
        self.plans = plans
    }

    var requests: [TranslationEngineCandidateRequest] { recordedRequests }
    var requestTimes: [Duration] { times }
    var requestCount: Int { recordedRequests.count }
    var preparedCount: Int { preparations }
    var promotedCount: Int { promotions }

    func makeCandidate(
        _ request: TranslationEngineCandidateRequest
    ) async throws -> TranslationEngineCandidate {
        recordedRequests.append(request)
        times.append(await clock.now)
        resumeReadyWaiters(&requestWaiters, count: recordedRequests.count)
        guard !plans.isEmpty else { throw ScriptedFailure.setup }
        let plan = plans.removeFirst()
        if let setup = plan.setup {
            do {
                try await setup.wait()
            } catch {
                if case let .success(engine) = plan.result {
                    await engine.close()
                }
                throw error
            }
        }
        switch plan.result {
        case let .success(engine):
            await engine.configureGeneration(request.configuration.generationID)
            let predecessor = promotedEngines[request.sessionID]
            return TranslationEngineCandidate(
                engine: engine,
                currentActivitySnapshot: {
                    await engine.currentActivitySnapshot()
                },
                prepareForPromotion: { [weak self] sequence in
                    await plan.promotionAction?()
                    await plan.promotion?.wait()
                    let predecessorEventCount = await predecessor?.emittedEventCount ?? 0
                    await engine.restoreEmittedEventCount(predecessorEventCount)
                    await self?.didPrepare()
                    return TranslationHandoffWatermark(
                        responseSequence: plan.handoffWatermark ?? sequence,
                        emittedEventCount: predecessorEventCount
                    )
                },
                commitPromotion: { [weak self] in
                    await self?.didPromote(engine, sessionID: request.sessionID)
                }
            )
        case let .failure(error):
            throw error
        }
    }

    func waitForRequestCount(_ count: Int) async throws {
        guard recordedRequests.count < count else { return }
        await withCheckedContinuation { requestWaiters.append(CountWaiter(count, $0)) }
    }

    func waitForPromotedCount(_ count: Int) async throws {
        guard promotions < count else { return }
        await withCheckedContinuation { promotionWaiters.append(CountWaiter(count, $0)) }
    }

    func waitForPreparedCount(_ count: Int) async throws {
        guard preparations < count else { return }
        await withCheckedContinuation { preparationWaiters.append(CountWaiter(count, $0)) }
    }

    private func didPrepare() {
        preparations += 1
        resumeReadyWaiters(&preparationWaiters, count: preparations)
    }

    private func didPromote(_ engine: ScriptedTranslationEngine, sessionID: UUID) {
        promotedEngines[sessionID] = engine
        promotions += 1
        resumeReadyWaiters(&promotionWaiters, count: promotions)
    }

    private func resumeReadyWaiters(_ waiters: inout [CountWaiter], count: Int) {
        let ready = waiters.filter { $0.count <= count }
        waiters.removeAll { $0.count <= count }
        ready.forEach { $0.continuation.resume() }
    }
}

private struct CandidatePlan: @unchecked Sendable {
    let result: Result<ScriptedTranslationEngine, ScriptedFailure>
    let setup: CancellationGate?
    let promotion: AsyncGate?
    let handoffWatermark: UInt64?
    let promotionAction: (@Sendable () async -> Void)?

    static func candidate(
        _ engine: ScriptedTranslationEngine,
        setup: CancellationGate? = nil,
        promotion: AsyncGate? = nil,
        handoffWatermark: UInt64? = nil,
        promotionAction: (@Sendable () async -> Void)? = nil
    ) -> CandidatePlan {
        CandidatePlan(
            result: .success(engine),
            setup: setup,
            promotion: promotion,
            handoffWatermark: handoffWatermark,
            promotionAction: promotionAction
        )
    }

    static func failure(
        _ error: ScriptedFailure,
        setup: CancellationGate? = nil
    ) -> CandidatePlan {
        CandidatePlan(
            result: .failure(error),
            setup: setup,
            promotion: nil,
            handoffWatermark: nil,
            promotionAction: nil
        )
    }
}

private enum ScriptedFailure: Error, Sendable {
    case setup
    case send
    case stream
}

private enum ScriptedStreamTermination: Sendable {
    case finished
    case failed
}

private struct CountWaiter: Sendable {
    let count: Int
    let continuation: CheckedContinuation<Void, Never>

    init(_ count: Int, _ continuation: CheckedContinuation<Void, Never>) {
        self.count = count
        self.continuation = continuation
    }
}

private enum SendOutcome: Equatable, Sendable {
    case succeeded
    case cancelled
    case engineError(TranslationEngineError)
    case unexpectedError
}

private actor SendOutcomeRecorder {
    private(set) var value: SendOutcome?

    func record(_ value: SendOutcome) {
        self.value = value
    }
}

private actor ControlledCapacityRecoveryTriggerExecutor {
    private struct PendingOperation: Sendable {
        let operation: @Sendable () async -> Void
        let continuation: CheckedContinuation<Void, Never>
    }

    private var pending: [PendingOperation] = []
    private var scheduledCount = 0
    private var countWaiters: [CountWaiter] = []
    private var isOpen = false

    func execute(_ operation: @escaping @Sendable () async -> Void) async {
        scheduledCount += 1
        let ready = countWaiters.filter { $0.count <= scheduledCount }
        countWaiters.removeAll { $0.count <= scheduledCount }
        ready.forEach { $0.continuation.resume() }
        if isOpen {
            await operation()
            return
        }
        await withCheckedContinuation {
            pending.append(PendingOperation(operation: operation, continuation: $0))
        }
    }

    func waitForScheduledCount(_ count: Int) async throws {
        guard scheduledCount < count else { return }
        await withCheckedContinuation { countWaiters.append(CountWaiter(count, $0)) }
    }

    func runAllAndOpen() async {
        isOpen = true
        while !pending.isEmpty {
            let next = pending.removeFirst()
            await next.operation()
            next.continuation.resume()
        }
    }
}

private enum ScriptedInputCommand: Equatable, Sendable {
    case audio(TranslationInput)
    case endStream
}

private actor ScriptedTranslationEngine: TranslationEngine {
    private nonisolated let stream: AsyncThrowingStream<TranslationEvent, Error>
    private let continuation: AsyncThrowingStream<TranslationEvent, Error>.Continuation
    private var closes = 0
    private var inputs: [TranslationInput] = []
    private var inputCommands: [ScriptedInputCommand] = []
    private var endStreams = 0
    private var sendErrors: [ScriptedFailure]
    private var emittedEvents: UInt64 = 0
    private var streamTerminated = false
    private var configuredGenerationID: UInt64?
    private var holdsEvents = false
    private var heldEvents: [TranslationEvent] = []
    private let endStreamGate: AsyncGate?
    private let closeGate: AsyncGate?
    private let releaseHeldEventsOnActivitySnapshotRead: Bool
    private let releaseHeldStreamTerminationOnActivitySnapshotRead: Bool
    private var pendingStreamTermination: ScriptedStreamTermination?
    private var closeWaiters: [CountWaiter] = []
    private var endStreamWaiters: [CountWaiter] = []

    init(
        sendErrors: [ScriptedFailure] = [],
        endStreamGate: AsyncGate? = nil,
        closeGate: AsyncGate? = nil,
        releaseHeldEventsOnActivitySnapshotRead: Bool = false,
        releaseHeldStreamTerminationOnActivitySnapshotRead: Bool = false
    ) {
        self.sendErrors = sendErrors
        self.endStreamGate = endStreamGate
        self.closeGate = closeGate
        self.releaseHeldEventsOnActivitySnapshotRead =
            releaseHeldEventsOnActivitySnapshotRead
        self.releaseHeldStreamTerminationOnActivitySnapshotRead =
            releaseHeldStreamTerminationOnActivitySnapshotRead
        holdsEvents = releaseHeldEventsOnActivitySnapshotRead
        let pair = AsyncThrowingStream.makeStream(of: TranslationEvent.self)
        stream = pair.stream
        continuation = pair.continuation
    }

    nonisolated func events() -> AsyncThrowingStream<TranslationEvent, Error> { stream }
    func open(_ configuration: TranslationConfiguration) async throws {}
    func sendAudio(_ chunk: TranslationInput) async throws {
        if !sendErrors.isEmpty { throw sendErrors.removeFirst() }
        inputs.append(chunk)
        inputCommands.append(.audio(chunk))
    }
    func endStream() async throws {
        endStreams += 1
        inputCommands.append(.endStream)
        let ready = endStreamWaiters.filter { $0.count <= endStreams }
        endStreamWaiters.removeAll { $0.count <= endStreams }
        ready.forEach { $0.continuation.resume() }
        await endStreamGate?.wait()
    }
    func resume(handle: String) async throws {}
    func close() async {
        closes += 1
        let ready = closeWaiters.filter { $0.count <= closes }
        closeWaiters.removeAll { $0.count <= closes }
        ready.forEach { $0.continuation.resume() }
        await closeGate?.wait()
    }

    var closeCount: Int { closes }
    var sentInputs: [TranslationInput] { inputs }
    var submittedCommands: [ScriptedInputCommand] { inputCommands }
    var endStreamCount: Int { endStreams }
    var emittedEventCount: UInt64 { emittedEvents }

    func currentActivitySnapshot() -> TranslationEngineCandidateActivitySnapshot {
        let snapshot = TranslationEngineCandidateActivitySnapshot(
            emittedEventCount: emittedEvents,
            streamTerminated: streamTerminated
        )
        if releaseHeldEventsOnActivitySnapshotRead {
            releaseHeldEvents()
        }
        if releaseHeldStreamTerminationOnActivitySnapshotRead {
            releaseHeldStreamTermination()
        }
        return snapshot
    }

    func configureGeneration(_ generationID: UInt64) {
        configuredGenerationID = generationID
    }

    func restoreEmittedEventCount(_ predecessorEventCount: UInt64) {
        emittedEvents &+= predecessorEventCount
    }

    func waitForCloseCount(_ count: Int) async throws {
        guard closes < count else { return }
        await withCheckedContinuation { closeWaiters.append(CountWaiter(count, $0)) }
    }

    func waitForEndStreamCount(_ count: Int) async throws {
        guard endStreams < count else { return }
        await withCheckedContinuation { endStreamWaiters.append(CountWaiter(count, $0)) }
    }

    func emit(_ event: TranslationEvent) {
        if event.generationID == configuredGenerationID {
            emittedEvents &+= 1
        }
        if holdsEvents {
            heldEvents.append(event)
        } else {
            continuation.yield(event)
        }
    }

    func holdEvents() {
        holdsEvents = true
    }

    func releaseHeldEvents() {
        holdsEvents = false
        let events = heldEvents
        heldEvents.removeAll()
        events.forEach { continuation.yield($0) }
    }

    func releaseNextHeldEvent() {
        guard !heldEvents.isEmpty else { return }
        continuation.yield(heldEvents.removeFirst())
    }

    func terminateStream(_ termination: ScriptedStreamTermination) {
        streamTerminated = true
        if releaseHeldStreamTerminationOnActivitySnapshotRead {
            pendingStreamTermination = termination
        } else {
            finishStream(termination)
        }
    }

    func releaseHeldStreamTermination() {
        guard let termination = pendingStreamTermination else { return }
        pendingStreamTermination = nil
        finishStream(termination)
    }

    private func finishStream(_ termination: ScriptedStreamTermination) {
        switch termination {
        case .finished:
            continuation.finish()
        case .failed:
            continuation.finish(throwing: ScriptedFailure.stream)
        }
    }
}

private actor ResilientEventRecorder {
    private struct PredicateEventWaiter {
        let predicate: @Sendable (TranslationEvent) -> Bool
        let continuation: CheckedContinuation<TranslationEvent, Never>
    }

    private var recorded: [TranslationEvent] = []
    private var outputWaiters: [CountWaiter] = []
    private var eventWaiters: [EventWaiter] = []
    private var predicateEventWaiters: [PredicateEventWaiter] = []

    var events: [TranslationEvent] { recorded }
    var outputs: [TranslationOutput] {
        recorded.compactMap {
            guard case let .output(output) = $0 else { return nil }
            return output
        }
    }

    func append(_ event: TranslationEvent) {
        recorded.append(event)
        let outputCount = outputs.count
        let readyOutputs = outputWaiters.filter { $0.count <= outputCount }
        outputWaiters.removeAll { $0.count <= outputCount }
        readyOutputs.forEach { $0.continuation.resume() }

        let readyEvents = eventWaiters.filter { $0.event == event }
        eventWaiters.removeAll { $0.event == event }
        readyEvents.forEach { $0.continuation.resume() }

        let readyPredicateEvents = predicateEventWaiters.filter { $0.predicate(event) }
        predicateEventWaiters.removeAll { $0.predicate(event) }
        readyPredicateEvents.forEach { $0.continuation.resume(returning: event) }
    }

    func waitForOutputCount(_ count: Int) async throws {
        guard outputs.count < count else { return }
        await withCheckedContinuation { outputWaiters.append(CountWaiter(count, $0)) }
    }

    func waitForEvent(_ event: TranslationEvent) async throws {
        guard !recorded.contains(event) else { return }
        await withCheckedContinuation { eventWaiters.append(EventWaiter(event, $0)) }
    }

    func waitForEvent(
        where predicate: @escaping @Sendable (TranslationEvent) -> Bool
    ) async -> TranslationEvent {
        if let event = recorded.first(where: predicate) { return event }
        return await withCheckedContinuation {
            predicateEventWaiters.append(PredicateEventWaiter(
                predicate: predicate,
                continuation: $0
            ))
        }
    }
}

private struct EventWaiter: Sendable {
    let event: TranslationEvent
    let continuation: CheckedContinuation<Void, Never>

    init(_ event: TranslationEvent, _ continuation: CheckedContinuation<Void, Never>) {
        self.event = event
        self.continuation = continuation
    }
}

private func record(
    _ stream: AsyncThrowingStream<TranslationEvent, Error>,
    into recorder: ResilientEventRecorder
) -> Task<Void, Never> {
    Task {
        do {
            for try await event in stream {
                await recorder.append(event)
            }
        } catch {}
    }
}

private struct CandidateKeychainBackend: KeychainBackend {
    func read(service: String, account: String) throws -> Data? {
        Data("fixture-api-key".utf8)
    }

    func write(_ data: Data, service: String, account: String) throws {}
    func delete(service: String, account: String) throws {}
}

private actor CandidateTokenHTTPClient: EphemeralTokenHTTPClient {
    private var requests = 0

    var requestCount: Int { requests }

    func send(_ request: TokenHTTPRequest) async throws -> TokenHTTPResponse {
        requests += 1
        let body = try JSONSerialization.data(withJSONObject: [
            "name": "fixture-token-\(requests)",
            "expireTime": "2099-01-01T00:00:00Z",
            "newSessionExpireTime": "2099-01-01T00:00:00Z",
        ])
        return TokenHTTPResponse(statusCode: 200, body: body)
    }
}

private final class CandidateGeminiTransport: GeminiLiveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [CandidateGeminiConnection]
    private var connects = 0
    private var connectionWaiters: [CountWaiter] = []

    init(connections: [CandidateGeminiConnection]) {
        self.connections = connections
    }

    var connectionCount: Int {
        lock.withLock { connects }
    }

    func connect(request: URLRequest) async throws -> any GeminiLiveConnection {
        let result = lock.withLock {
            connects += 1
            let ready = connectionWaiters.filter { $0.count <= connects }
            connectionWaiters.removeAll { $0.count <= connects }
            return (connections.removeFirst(), ready)
        }
        result.1.forEach { $0.continuation.resume() }
        return result.0
    }

    func waitForConnectionCount(_ count: Int) async throws {
        if lock.withLock({ connects >= count }) { return }
        await withCheckedContinuation { continuation in
            lock.lock()
            if connects >= count {
                lock.unlock()
                continuation.resume()
            } else {
                connectionWaiters.append(CountWaiter(count, continuation))
                lock.unlock()
            }
        }
    }
}

private final class CandidateGeminiConnection: GeminiLiveConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var receivedMessages: [Data]
    private var receiveWaiters: [CheckedContinuation<Data, Error>] = []
    private var sends: [Data] = []
    private var sendWaiters: [CountWaiter] = []
    private var closes = 0
    private var closeWaiters: [CountWaiter] = []

    init(initialMessages: [Data]) {
        receivedMessages = initialMessages
    }

    var sentMessages: [Data] { lock.withLock { sends } }
    var closeCount: Int { lock.withLock { closes } }
    var pendingReceiveCount: Int { lock.withLock { receiveWaiters.count } }

    func send(_ data: Data) async throws {
        let ready = lock.withLock {
            sends.append(data)
            let ready = sendWaiters.filter { $0.count <= sends.count }
            sendWaiters.removeAll { $0.count <= sends.count }
            return ready
        }
        ready.forEach { $0.continuation.resume() }
    }

    func receive() async throws -> Data {
        if let message = lock.withLock({
            receivedMessages.isEmpty ? nil : receivedMessages.removeFirst()
        }) {
            return message
        }
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if receivedMessages.isEmpty {
                receiveWaiters.append(continuation)
                lock.unlock()
            } else {
                let message = receivedMessages.removeFirst()
                lock.unlock()
                continuation.resume(returning: message)
            }
        }
    }

    func close() {
        let result = lock.withLock {
            closes += 1
            let receive = receiveWaiters
            receiveWaiters.removeAll()
            let close = closeWaiters.filter { $0.count <= closes }
            closeWaiters.removeAll { $0.count <= closes }
            return (receive, close)
        }
        result.0.forEach { $0.resume(throwing: CancellationError()) }
        result.1.forEach { $0.continuation.resume() }
    }

    func deliver(_ data: Data) {
        lock.lock()
        if receiveWaiters.isEmpty {
            receivedMessages.append(data)
            lock.unlock()
        } else {
            let waiter = receiveWaiters.removeFirst()
            lock.unlock()
            waiter.resume(returning: data)
        }
    }

    func waitForSentCount(_ count: Int) async throws {
        if lock.withLock({ sends.count >= count }) { return }
        await withCheckedContinuation { continuation in
            lock.lock()
            if sends.count >= count {
                lock.unlock()
                continuation.resume()
            } else {
                sendWaiters.append(CountWaiter(count, continuation))
                lock.unlock()
            }
        }
    }

    func waitForCloseCount(_ count: Int) async throws {
        if lock.withLock({ closes >= count }) { return }
        await withCheckedContinuation { continuation in
            lock.lock()
            if closes >= count {
                lock.unlock()
                continuation.resume()
            } else {
                closeWaiters.append(CountWaiter(count, continuation))
                lock.unlock()
            }
        }
    }
}

private func setupHandle(in data: Data) throws -> String? {
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let setup = try #require(object["setup"] as? [String: Any])
    let resumption = try #require(setup["sessionResumption"] as? [String: Any])
    return resumption["handle"] as? String
}

private func candidateSetupCompleteMessage() -> Data {
    Data(#"{"setupComplete":{}}"#.utf8)
}

private func candidateHandleMessage(_ handle: String) -> Data {
    Data(
        #"{"sessionResumptionUpdate":{"newHandle":"\#(handle)","resumable":true}}"#.utf8
    )
}

private func candidateGoAwayMessage() -> Data {
    Data(#"{"goAway":{"timeLeft":"1s"}}"#.utf8)
}

private func candidateOutputMessage() -> Data {
    Data(
        #"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAABAA=="}}]},"turnComplete":true}}"#.utf8
    )
}

private func candidatePartialOutputMessage() -> Data {
    Data(
        #"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAABAA=="}}]}}}"#.utf8
    )
}

private func nextResilientOutput(
    from iterator: inout AsyncThrowingStream<TranslationEvent, Error>.Iterator
) async throws -> TranslationOutput {
    while let event = try await iterator.next() {
        if case let .output(output) = event { return output }
    }
    throw ScriptedFailure.setup
}

private func nextResilientOutputBeforeFault(
    from iterator: inout AsyncThrowingStream<TranslationEvent, Error>.Iterator
) async throws -> TranslationOutput? {
    while let event = try await iterator.next() {
        switch event {
        case let .output(output):
            return output
        case .fault:
            return nil
        default:
            continue
        }
    }
    return nil
}
