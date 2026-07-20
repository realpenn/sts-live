import Foundation
import STSFakeGemini
@testable import STSTranslation
import Testing

@Suite("GeminiLiveEngineTests", .serialized, .timeLimit(.minutes(1)))
struct GeminiLiveEngineTests {
    @Test func protobufJSONOmittedDefaultsDecodeAsEmptyValues() throws {
        let message = try GeminiMessageCodec.decodeServer(Data(
            #"{"serverContent":{"modelTurn":{},"inputTranscription":{},"outputTranscription":{}},"sessionResumptionUpdate":{},"error":{}}"#.utf8
        ))

        #expect(message.serverContent?.modelTurn?.parts.isEmpty == true)
        #expect(message.serverContent?.inputTranscription?.text == "")
        #expect(message.serverContent?.outputTranscription?.text == "")
        #expect(message.sessionResumptionUpdate?.newHandle == "")
        #expect(message.sessionResumptionUpdate?.resumable == false)
        #expect(message.error?.code == 0)
        #expect(message.error?.message == nil)
    }

    @Test func activitySnapshotLinearizesEventsAndStreamClosure() async throws {
        try await withServer(.normal) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 146))

            #expect(await engine.currentActivitySnapshot() ==
                TranslationEngineCandidateActivitySnapshot(
                    emittedEventCount: 1,
                    streamTerminated: false
                ))
            await engine.close()
            #expect(await engine.currentActivitySnapshot() ==
                TranslationEngineCandidateActivitySnapshot(
                    emittedEventCount: 2,
                    streamTerminated: true
                ))
        }
    }

    @Test func sendsLockedSetupBeforeExactRealtimeAudio() async throws {
        try await withServer(.normal) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            var iterator = engine.events().makeAsyncIterator()
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 8))
            let setupEvent = try await nextEvent(from: &iterator) {
                if case .session(_, .setupComplete) = $0 { true } else { false }
            }
            #expect(setupEvent.generationID == 8)

            let setup = try #require(await fake.setupObservation())
            #expect(setup.requestPath == GeminiLiveEngine.productionEndpoint.path)
            #expect(setup.authorizedWithTokenScheme)
            #expect(setup.wasFirstClientMessage)
            #expect(setup.model == "models/gemini-3.5-live-translate-preview")
            #expect(setup.responseModalities == ["AUDIO"])
            #expect(setup.targetLanguageCode == "zh-Hans")
            #expect(!setup.echoTargetLanguage)
            #expect(setup.inputAudioTranscription)
            #expect(setup.outputAudioTranscription)
            #expect(setup.sessionResumption)
            #expect(setup.contextWindowCompression)

            try await engine.sendAudio(.silence(
                milliseconds: 100,
                sampleRate: 16_000,
                mediaRange: 12.0..<12.1,
                segmentID: 801,
                generationID: 8
            ))
            let chunk = try await fake.waitForChunk(count: 1)
            #expect(chunk.byteCount == 3_200)
            #expect(chunk.mimeType == "audio/pcm;rate=16000")
            #expect(!chunk.arrivedBeforeSetupComplete)
            await engine.close()
            let closeEvent = try await nextEvent(from: &iterator) {
                if case .session(_, .closed) = $0 { true } else { false }
            }
            #expect(closeEvent.generationID == 8)
        }
    }

    @Test func rejectsInvalidInputPCMBeforeItReachesTheNetwork() async throws {
        try await withServer(.normal) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 3))

            await #expect(throws: TranslationEngineError.invalidInputPCM) {
                try await engine.sendAudio(TranslationInput(
                    pcm: Data(repeating: 0, count: 3_198),
                    sampleRate: 16_000,
                    channelCount: 1,
                    bitsPerSample: 16,
                    mediaRange: 0.0..<0.1,
                    segmentID: 301,
                    generationID: 3
                ))
            }
            #expect(await fake.receivedChunkCount == 0)
            await engine.close()
        }
    }

    @Test func bindsNormalOutputsToInputFIFOAndAssignsLocalSequences() async throws {
        try await withServer(.normal) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            var iterator = engine.events().makeAsyncIterator()
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 21))
            try await engine.sendAudio(.silence(
                mediaRange: 1.0..<1.4,
                segmentID: 2_101,
                generationID: 21
            ))
            try await engine.sendAudio(.silence(
                mediaRange: 2.0..<2.6,
                segmentID: 2_102,
                generationID: 21
            ))

            let first = try await nextOutput(from: &iterator)
            let second = try await nextOutput(from: &iterator)
            #expect(first.generationID == 21)
            #expect(first.sourceSegmentID == 2_101)
            #expect(first.sourceMediaRange == 1.0..<1.4)
            #expect(first.responseSequence == 1)
            #expect(first.sampleRate == 24_000)
            #expect(first.channelCount == 1)
            #expect(first.bitsPerSample == 16)
            #expect(first.pcm.count == 4)
            #expect(first.pcm.count.isMultiple(of: 2))
            #expect(first.inputTranscription == .final("konnichiwa"))
            #expect(first.outputTranscription == .final("ni hao"))
            #expect(second.sourceSegmentID == 2_102)
            #expect(second.sourceMediaRange == 2.0..<2.6)
            #expect(second.responseSequence == 2)
            await engine.close()
        }
    }

    @Test func outOfOrderWireDeliveryStillUsesArrivalFIFOAndLocalSequences() async throws {
        try await withServer(.outOfOrder) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            var iterator = engine.events().makeAsyncIterator()
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 34))
            try await engine.sendAudio(.silence(
                mediaRange: 4.0..<5.0,
                segmentID: 3_401,
                generationID: 34
            ))
            try await engine.sendAudio(.silence(
                mediaRange: 4.0..<5.0,
                segmentID: 3_401,
                generationID: 34
            ))

            let first = try await nextOutput(from: &iterator)
            let second = try await nextOutput(from: &iterator)
            let third = try await nextOutput(from: &iterator)
            let fourth = try await nextOutput(from: &iterator)
            #expect(first.sourceSegmentID == 3_401)
            #expect(first.sourceMediaRange == 4.0..<5.0)
            #expect(first.responseSequence == 1)
            #expect(first.pcm.isEmpty)
            #expect(first.outputTranscription == .partial("ni "))
            #expect(second.sourceSegmentID == 3_401)
            #expect(second.responseSequence == 1)
            #expect(second.pcm.count == 4)
            #expect(second.outputTranscription == .partial("ni hao"))
            #expect(third.sourceSegmentID == 3_401)
            #expect(third.responseSequence == 1)
            #expect(third.inputTranscription == .partial("kon"))
            #expect(third.outputTranscription == .partial("ni hao"))
            #expect(fourth.sourceSegmentID == 3_401)
            #expect(fourth.responseSequence == 1)
            #expect(fourth.inputTranscription == .final("konnichiwa"))
            #expect(fourth.outputTranscription == .final("ni hao"))
            await engine.close()
        }
    }

    @Test func generationCompleteWaitsForLateResponseDataBeforeNormalCompletion() async throws {
        try await withServer(.normal) { fake in
            let connection = ScriptedGeminiConnection(initialMessages: [setupCompleteMessage()])
            let engine = GeminiLiveEngine(
                endpoint: fake.endpoint,
                tokens: fake.tokenBroker(),
                transport: ScriptedGeminiTransport(connections: [connection])
            )
            let recorder = TranslationEventRecorder()
            let collector = record(engine.events(), into: recorder)
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 36))
            try await connection.waitForReceiveCount(2)
            try await engine.sendAudio(.silence(
                mediaRange: 6.0..<6.4,
                segmentID: 3_601,
                generationID: 36
            ))

            connection.deliver(generationCompleteMessage())
            try await connection.waitForReceiveCount(3)
            #expect(!(await recorder.allEvents).contains(where: {
                if case .responseCompleted = $0 { true } else { false }
            }))

            connection.deliver(lateResponseDataMessage())
            try await connection.waitForReceiveCount(4)
            connection.deliver(turnCompleteMessage())
            let completion = await recorder.waitForEvent {
                $0 == .responseCompleted(
                    generationID: 36,
                    responseSequence: 1,
                    reason: .normal
                )
            }

            #expect(completion == .responseCompleted(
                generationID: 36,
                responseSequence: 1,
                reason: .normal
            ))
            let responseEvents = await recorder.allEvents.filter {
                switch $0 {
                case let .output(output):
                    output.responseSequence == 1
                case let .responseCompleted(_, sequence, _):
                    sequence == 1
                default:
                    false
                }
            }
            #expect(responseEvents.last == completion)
            let outputs = await recorder.outputs.filter { $0.responseSequence == 1 }
            #expect(outputs.contains {
                $0.pcm.count == 4 && $0.outputTranscription == .partial("ni hao")
            })
            #expect(outputs.last?.outputTranscription == .final("ni hao"))
            await engine.close()
            collector.cancel()
        }
    }

    @Test func endStreamQuietDrainCompletesContinuousResponseAndAdvancesBinding() async throws {
        try await withServer(.normal) { fake in
            let connection = ScriptedGeminiConnection(initialMessages: [setupCompleteMessage()])
            let engine = GeminiLiveEngine(
                endpoint: fake.endpoint,
                tokens: fake.tokenBroker(),
                transport: ScriptedGeminiTransport(connections: [connection]),
                endStreamQuietPeriod: .milliseconds(10)
            )
            let recorder = TranslationEventRecorder()
            let collector = record(engine.events(), into: recorder)
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 37))
            try await connection.waitForReceiveCount(2)
            try await engine.sendAudio(.silence(
                mediaRange: 7.0..<7.4,
                segmentID: 3_701,
                generationID: 37
            ))
            try await engine.sendAudio(.silence(
                mediaRange: 7.4..<7.8,
                segmentID: 3_702,
                generationID: 37
            ))

            connection.deliver(lateResponseDataMessage())
            await recorder.waitForOutputCount(1)
            try await engine.endStream()

            _ = try #require(await eventuallyEvent(in: recorder) {
                $0 == .responseCompleted(
                    generationID: 37,
                    responseSequence: 1,
                    reason: .normal
                )
            })
            connection.deliver(lateResponseDataMessage())
            await recorder.waitForOutputCount(3)
            try await engine.endStream()
            _ = try #require(await eventuallyEvent(in: recorder) {
                $0 == .responseCompleted(
                    generationID: 37,
                    responseSequence: 2,
                    reason: .normal
                )
            })
            let outputs = await recorder.outputs
            #expect(outputs.last?.sourceSegmentID == 3_702)
            #expect(outputs.last?.responseSequence == 2)
            await engine.close()
            collector.cancel()
        }
    }

    @Test func endStreamQuietDrainCompletesQueuedBindingWithoutServerOutput() async throws {
        try await withServer(.normal) { fake in
            let connection = ScriptedGeminiConnection(initialMessages: [setupCompleteMessage()])
            let engine = GeminiLiveEngine(
                endpoint: fake.endpoint,
                tokens: fake.tokenBroker(),
                transport: ScriptedGeminiTransport(connections: [connection]),
                endStreamQuietPeriod: .milliseconds(10)
            )
            let recorder = TranslationEventRecorder()
            let collector = record(engine.events(), into: recorder)
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 38))
            try await connection.waitForReceiveCount(2)
            try await engine.sendAudio(.silence(
                mediaRange: 8.0..<8.4,
                segmentID: 3_801,
                generationID: 38
            ))

            try await engine.endStream()

            _ = try #require(await eventuallyEvent(in: recorder) {
                $0 == .responseCompleted(
                    generationID: 38,
                    responseSequence: 1,
                    reason: .normal
                )
            })
            #expect(await recorder.outputs.isEmpty)

            try await engine.sendAudio(.silence(
                mediaRange: 8.4..<8.8,
                segmentID: 3_802,
                generationID: 38
            ))
            connection.deliver(normalOutputMessage())
            await recorder.waitForOutputCount(1)
            let output = try #require(await recorder.outputs.last)
            #expect(output.sourceSegmentID == 3_802)
            #expect(output.responseSequence == 2)
            await engine.close()
            collector.cancel()
        }
    }

    @Test func completionDuringSuspendedEndStreamDoesNotArmNextBinding() async throws {
        try await withServer(.normal) { fake in
            let sendGate = SuspendedSendGate()
            let connection = ScriptedGeminiConnection(
                initialMessages: [setupCompleteMessage()],
                suspendedSendNumber: 3,
                sendGate: sendGate
            )
            let engine = GeminiLiveEngine(
                endpoint: fake.endpoint,
                tokens: fake.tokenBroker(),
                transport: ScriptedGeminiTransport(connections: [connection]),
                endStreamQuietPeriod: .milliseconds(20)
            )
            let recorder = TranslationEventRecorder()
            let collector = record(engine.events(), into: recorder)
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 39))
            try await connection.waitForReceiveCount(2)
            try await engine.sendAudio(.silence(
                mediaRange: 9.0..<9.4,
                segmentID: 3_901,
                generationID: 39
            ))
            connection.deliver(lateResponseDataMessage())
            await recorder.waitForOutputCount(1)

            let ending = Task { try await engine.endStream() }
            await sendGate.waitUntilEntered()
            connection.deliver(turnCompleteMessage())
            _ = try #require(await eventuallyEvent(in: recorder) {
                $0 == .responseCompleted(
                    generationID: 39,
                    responseSequence: 1,
                    reason: .normal
                )
            })
            await sendGate.open()
            try await ending.value

            try await engine.sendAudio(.silence(
                mediaRange: 9.4..<9.8,
                segmentID: 3_902,
                generationID: 39
            ))
            connection.deliver(lateResponseDataMessage())
            await recorder.waitForOutputCount(3)
            try await Task.sleep(for: .milliseconds(40))
            let completionsBeforeBoundary = await recorder.allEvents.filter {
                if case .responseCompleted = $0 { true } else { false }
            }
            #expect(completionsBeforeBoundary.count == 1)

            connection.deliver(turnCompleteMessage())
            _ = try #require(await eventuallyEvent(in: recorder) {
                $0 == .responseCompleted(
                    generationID: 39,
                    responseSequence: 2,
                    reason: .normal
                )
            })
            await engine.close()
            collector.cancel()
        }
    }

    @Test func emptyTurnStillCompletesItsFIFOResponse() async throws {
        try await withServer(.normal) { fake in
            let connection = ScriptedGeminiConnection(initialMessages: [setupCompleteMessage()])
            let engine = GeminiLiveEngine(
                endpoint: fake.endpoint,
                tokens: fake.tokenBroker(),
                transport: ScriptedGeminiTransport(connections: [connection])
            )
            let recorder = TranslationEventRecorder()
            let collector = record(engine.events(), into: recorder)
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 37))
            try await connection.waitForReceiveCount(2)
            try await engine.sendAudio(.silence(
                mediaRange: 7.0..<7.4,
                segmentID: 3_701,
                generationID: 37
            ))

            connection.deliver(turnCompleteMessage())
            _ = await recorder.waitForEvent {
                $0 == .responseCompleted(
                    generationID: 37,
                    responseSequence: 1,
                    reason: .normal
                )
            }

            let completions = await recorder.allEvents.filter {
                if case .responseCompleted = $0 { true } else { false }
            }
            #expect(completions == [
                .responseCompleted(
                    generationID: 37,
                    responseSequence: 1,
                    reason: .normal
                ),
            ])
            #expect((await recorder.outputs).filter {
                $0.responseSequence == 1
            }.isEmpty)
            await engine.close()
            collector.cancel()
        }
    }

    @Test func interruptionFinalizesOutputBeforeInterruptedCompletion() async throws {
        try await withServer(.normal) { fake in
            let connection = ScriptedGeminiConnection(initialMessages: [setupCompleteMessage()])
            let engine = GeminiLiveEngine(
                endpoint: fake.endpoint,
                tokens: fake.tokenBroker(),
                transport: ScriptedGeminiTransport(connections: [connection])
            )
            let recorder = TranslationEventRecorder()
            let collector = record(engine.events(), into: recorder)
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 38))
            try await connection.waitForReceiveCount(2)
            try await engine.sendAudio(.silence(
                mediaRange: 8.0..<8.4,
                segmentID: 3_801,
                generationID: 38
            ))

            connection.deliver(interruptedResponseMessage())
            let completion = await recorder.waitForEvent {
                $0 == .responseCompleted(
                    generationID: 38,
                    responseSequence: 1,
                    reason: .interrupted
                )
            }

            let responseEvents = await recorder.allEvents.filter {
                switch $0 {
                case let .output(output):
                    output.responseSequence == 1
                case let .responseCompleted(_, sequence, _):
                    sequence == 1
                default:
                    false
                }
            }
            #expect(responseEvents.last == completion)
            #expect((await recorder.outputs.last)?.outputTranscription == .final("stopped"))
            await engine.close()
            collector.cancel()
        }
    }

    @Test func malformedModelTurnCannotConsumeTheNextFIFOBinding() async throws {
        try await withServer(.normal) { fake in
            let connection = ScriptedGeminiConnection(initialMessages: [setupCompleteMessage()])
            let engine = GeminiLiveEngine(
                endpoint: fake.endpoint,
                tokens: fake.tokenBroker(),
                transport: ScriptedGeminiTransport(connections: [connection])
            )
            let recorder = TranslationEventRecorder()
            let collector = record(engine.events(), into: recorder)
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 35))
            try await connection.waitForReceiveCount(2)
            try await engine.sendAudio(.silence(
                mediaRange: 5.0..<5.4,
                segmentID: 3_501,
                generationID: 35
            ))
            try await engine.sendAudio(.silence(
                mediaRange: 6.0..<6.4,
                segmentID: 3_502,
                generationID: 35
            ))

            connection.deliver(corruptNonfinalOutputMessage())
            connection.deliver(normalOutputMessage())
            connection.deliver(normalOutputMessage())
            _ = await recorder.waitForEvent {
                $0 == .fault(generationID: 35, .protocolViolation)
            }
            await recorder.waitForOutputCount(2)

            let events = await recorder.allEvents
            #expect(events.contains {
                $0 == .fault(generationID: 35, .protocolViolation)
            })
            let outputs = await recorder.outputs
            #expect(outputs.map(\.sourceSegmentID) == [3_501, 3_502])
            #expect(outputs.map(\.responseSequence) == [1, 2])
            await engine.close()
            collector.cancel()
        }
    }

    @Test func reconnectDiscardsLateOutputFromTheOldConnectionEpoch() async throws {
        try await withServer(.lateResponse) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            let recorder = TranslationEventRecorder()
            let collector = Task {
                do {
                    for try await event in engine.events() {
                        await recorder.append(event)
                    }
                } catch {}
            }
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 55))
            try await engine.sendAudio(.silence(
                mediaRange: 5.0..<5.4,
                segmentID: 5_501,
                generationID: 55
            ))

            try await engine.open(.japaneseToSimplifiedChinese(generationID: 56))
            try await engine.sendAudio(.silence(
                mediaRange: 6.0..<6.5,
                segmentID: 5_601,
                generationID: 56
            ))
            try await fake.waitForLateResponse()
            await recorder.waitForOutputCount(1)
            #expect(await fake.sentLateResponse)
            let outputs = await recorder.outputs
            #expect(outputs.map(\.generationID) == [56])
            #expect(outputs.first?.sourceSegmentID == 5_601)
            #expect(outputs.first?.sourceMediaRange == 6.0..<6.5)
            await engine.close()
            collector.cancel()
        }
    }

    @Test func overlappingOpenCannotInstallAStaleConnectionAfterTokenIssuance() async throws {
        try await withServer(.overlappingOpen) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            let staleOpen = Task {
                try await engine.open(.japaneseToSimplifiedChinese(generationID: 200))
            }
            defer { fake.releaseFirstTokenIssue() }
            try await fake.waitForFirstTokenIssue()
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 201))
            fake.releaseFirstTokenIssue()
            await #expect(throws: TranslationEngineError.setupRejected) {
                try await staleOpen.value
            }

            var iterator = engine.events().makeAsyncIterator()
            try await engine.sendAudio(.silence(
                mediaRange: 20.0..<20.5,
                segmentID: 20_101,
                generationID: 201
            ))
            let output = try await nextOutput(from: &iterator)
            #expect(output.generationID == 201)
            #expect(output.sourceSegmentID == 20_101)
            await engine.close()
        }
    }

    @Test func staleSetupReceiveCannotPublishHandleOrCompleteOldGeneration() async throws {
        try await withServer(.normal) { fake in
            let old = ScriptedGeminiConnection()
            let current = ScriptedGeminiConnection(initialMessages: [setupCompleteMessage()])
            let transport = ScriptedGeminiTransport(connections: [old, current])
            let engine = GeminiLiveEngine(
                endpoint: fake.endpoint,
                tokens: fake.tokenBroker(),
                transport: transport
            )
            let recorder = TranslationEventRecorder()
            let collector = record(engine.events(), into: recorder)

            let staleOpen = Task {
                try await engine.open(.japaneseToSimplifiedChinese(generationID: 301))
            }
            try await old.waitForReceiveCount(1)
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 302))
            old.deliver(staleSetupMessage(handle: "obsolete-handle"))
            await #expect(throws: TranslationEngineError.setupRejected) {
                try await staleOpen.value
            }
            _ = await recorder.waitForEvent {
                $0 == .session(generationID: 302, .setupComplete)
            }

            let events = await recorder.allEvents
            #expect(!events.contains { $0.generationID == 301 })
            #expect(events.contains {
                $0 == .session(generationID: 302, .setupComplete)
            })
            await engine.close()
            collector.cancel()
        }
    }

    @Test func injectedOldEpochReceiveIsDiscardedAfterGenerationChanges() async throws {
        try await withServer(.normal) { fake in
            let old = ScriptedGeminiConnection(initialMessages: [setupCompleteMessage()])
            let current = ScriptedGeminiConnection(initialMessages: [setupCompleteMessage()])
            let transport = ScriptedGeminiTransport(connections: [old, current])
            let engine = GeminiLiveEngine(
                endpoint: fake.endpoint,
                tokens: fake.tokenBroker(),
                transport: transport
            )
            let recorder = TranslationEventRecorder()
            let collector = record(engine.events(), into: recorder)

            try await engine.open(.japaneseToSimplifiedChinese(generationID: 401))
            try await old.waitForReceiveCount(2)
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 402))
            try await current.waitForReceiveCount(2)
            try await engine.sendAudio(.silence(
                mediaRange: 40.0..<40.5,
                segmentID: 40_201,
                generationID: 402
            ))

            old.deliver(goAwayMessage())
            current.deliver(rateLimitMessage())
            current.deliver(normalOutputMessage())
            _ = await recorder.waitForEvent {
                $0 == .fault(generationID: 402, .rateLimited)
            }
            _ = await recorder.waitForEvent {
                guard case let .output(output) = $0 else { return false }
                return output.generationID == 402 && output.sourceSegmentID == 40_201
            }

            let events = await recorder.allEvents
            #expect(events.filter { $0.generationID == 401 } == [
                .session(generationID: 401, .setupComplete),
            ])
            #expect(events.contains {
                $0 == .fault(generationID: 402, .rateLimited)
            })
            #expect(events.contains {
                guard case let .output(output) = $0 else { return false }
                return output.generationID == 402 && output.sourceSegmentID == 40_201
            })
            await engine.close()
            collector.cancel()
        }
    }

    @Test func surfacesDelayDisconnectRateLimitAndGoAwayEvents() async throws {
        try await assertScenario(.delay, expects: { event in
            if case .output = event { true } else { false }
        })
        try await assertScenario(.disconnect, expects: { event in
            event == .fault(generationID: 144, .disconnected)
        })
        try await assertScenario(.rateLimit, expects: { event in
            event == .fault(generationID: 144, .rateLimited)
        })
        try await assertScenario(.goAway, expects: { event in
            event == .session(
                generationID: 144,
                .goAway(timeLeft: .seconds(1))
            )
        })
    }

    @Test func validatesOutputPCMAndSupportsTranscriptionOnlyAndSilentTurns() async throws {
        try await assertScenario(.invalidPCM, expects: { event in
            event == .fault(generationID: 144, .invalidOutputPCM(byteCount: 3))
        })
        try await assertScenario(.transcriptionOnly, expects: { event in
            guard case let .output(output) = event else { return false }
            return output.pcm.isEmpty
                && output.inputTranscription == .final("input-only")
                && output.outputTranscription == .final("translated-only")
        })
        try await assertScenario(.silentOutput, expects: { event in
            event == .responseCompleted(
                generationID: 144,
                responseSequence: 1,
                reason: .normal
            )
        })
    }

    @Test func ignoresHandlesWhileTheServerReportsSessionIsNotResumable() async throws {
        try await withServer(.goAway) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            var iterator = engine.events().makeAsyncIterator()
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 145))
            try await engine.sendAudio(.silence(
                mediaRange: 10.0..<10.4,
                segmentID: 14_501,
                generationID: 145
            ))
            let event = try await nextEvent(from: &iterator) {
                if case .session(_, .resumableHandle) = $0 { return true }
                if case .session(_, .goAway) = $0 { return true }
                return false
            }
            #expect(event == .session(
                generationID: 145,
                .goAway(timeLeft: .seconds(1))
            ))
            await engine.close()
        }
    }

    @Test func reportsResumableHandlesAndSendsResumeAndEndStreamMessages() async throws {
        try await withServer(.normal) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            var iterator = engine.events().makeAsyncIterator()
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 89))
            let handleEvent = try await nextEvent(from: &iterator) {
                if case .session(_, .resumableHandle) = $0 { true } else { false }
            }
            #expect(handleEvent == .session(
                generationID: 89,
                .resumableHandle("resume-handle")
            ))

            try await engine.sendAudio(.silence(
                mediaRange: 8.0..<8.4,
                segmentID: 8_901,
                generationID: 89
            ))
            #expect(try await nextOutput(from: &iterator).responseSequence == 1)
            try await engine.resume(handle: "resume-handle")
            let resumedSetup = try await fake.waitForSetup(count: 2)
            #expect(resumedSetup.resumptionHandle == "resume-handle")
            try await engine.sendAudio(.silence(
                mediaRange: 8.4..<8.8,
                segmentID: 8_902,
                generationID: 89
            ))
            #expect(try await nextOutput(from: &iterator).responseSequence == 2)
            try await engine.endStream()
            #expect(try await fake.waitForEndStream())
            await engine.close()
        }
    }
}

private func assertScenario(
    _ scenario: FakeGeminiScenario,
    expects predicate: @escaping @Sendable (TranslationEvent) -> Bool
) async throws {
    try await withServer(scenario) { fake in
        let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
        var iterator = engine.events().makeAsyncIterator()
        try await engine.open(.japaneseToSimplifiedChinese(generationID: 144))
        try await engine.sendAudio(.silence(
            mediaRange: 0.0..<0.5,
            segmentID: 14_401,
            generationID: 144
        ))
        _ = try await nextEvent(from: &iterator, matching: predicate)
        await engine.close()
    }
}

private func nextOutput(
    from iterator: inout AsyncThrowingStream<TranslationEvent, Error>.Iterator
) async throws -> TranslationOutput {
    let event = try await nextEvent(from: &iterator) {
        if case .output = $0 { true } else { false }
    }
    guard case let .output(output) = event else {
        throw TestError.unexpectedEvent
    }
    return output
}

private func nextEvent(
    from iterator: inout AsyncThrowingStream<TranslationEvent, Error>.Iterator,
    matching predicate: @escaping @Sendable (TranslationEvent) -> Bool
) async throws -> TranslationEvent {
    while let event = try await iterator.next() {
        if predicate(event) { return event }
    }
    throw TestError.streamEnded
}

private func withServer<Result>(
    _ scenario: FakeGeminiScenario,
    operation: (FakeGeminiServer) async throws -> Result
) async throws -> Result {
    let fake = try await FakeGeminiServer.start(scenario)
    do {
        let result = try await operation(fake)
        try await fake.stop()
        return result
    } catch {
        try? await fake.stop()
        throw error
    }
}

private enum TestError: Error {
    case streamEnded
    case unexpectedEvent
    case timeout
}

private actor TranslationEventRecorder {
    private struct EventWaiter {
        let predicate: @Sendable (TranslationEvent) -> Bool
        let continuation: CheckedContinuation<TranslationEvent, Never>
    }

    private struct OutputCountWaiter {
        let count: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private var events: [TranslationEvent] = []
    private var eventWaiters: [EventWaiter] = []
    private var outputCountWaiters: [OutputCountWaiter] = []

    var outputs: [TranslationOutput] {
        events.compactMap {
            guard case let .output(output) = $0 else { return nil }
            return output
        }
    }

    var allEvents: [TranslationEvent] { events }

    func append(_ event: TranslationEvent) {
        events.append(event)

        var remainingEventWaiters: [EventWaiter] = []
        for waiter in eventWaiters {
            if waiter.predicate(event) {
                waiter.continuation.resume(returning: event)
            } else {
                remainingEventWaiters.append(waiter)
            }
        }
        eventWaiters = remainingEventWaiters

        let outputCount = outputs.count
        var remainingOutputWaiters: [OutputCountWaiter] = []
        for waiter in outputCountWaiters {
            if outputCount >= waiter.count {
                waiter.continuation.resume()
            } else {
                remainingOutputWaiters.append(waiter)
            }
        }
        outputCountWaiters = remainingOutputWaiters
    }

    func waitForEvent(
        where predicate: @escaping @Sendable (TranslationEvent) -> Bool
    ) async -> TranslationEvent {
        if let event = events.first(where: predicate) { return event }
        return await withCheckedContinuation { continuation in
            eventWaiters.append(EventWaiter(
                predicate: predicate,
                continuation: continuation
            ))
        }
    }

    func waitForOutputCount(_ count: Int) async {
        if outputs.count >= count { return }
        await withCheckedContinuation { continuation in
            outputCountWaiters.append(OutputCountWaiter(
                count: count,
                continuation: continuation
            ))
        }
    }
}

private func record(
    _ stream: AsyncThrowingStream<TranslationEvent, Error>,
    into recorder: TranslationEventRecorder
) -> Task<Void, Never> {
    Task {
        do {
            for try await event in stream {
                await recorder.append(event)
            }
        } catch {}
    }
}

private func eventuallyEvent(
    in recorder: TranslationEventRecorder,
    where predicate: @escaping @Sendable (TranslationEvent) -> Bool
) async -> TranslationEvent? {
    for _ in 0..<1_000 {
        if let event = await recorder.allEvents.first(where: predicate) {
            return event
        }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return nil
}

private final class ScriptedGeminiTransport: GeminiLiveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [ScriptedGeminiConnection]

    init(connections: [ScriptedGeminiConnection]) {
        self.connections = connections
    }

    func connect(request: URLRequest) async throws -> any GeminiLiveConnection {
        nextConnection()
    }

    private func nextConnection() -> ScriptedGeminiConnection {
        lock.lock()
        defer { lock.unlock() }
        return connections.removeFirst()
    }
}

private final class ScriptedGeminiConnection: GeminiLiveConnection, @unchecked Sendable {
    private struct ReceiveCountWaiter {
        let count: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var messages: [Data]
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var receiveCount = 0
    private var receiveCountWaiters: [UUID: ReceiveCountWaiter] = [:]
    private var sendCount = 0
    private let suspendedSendNumber: Int?
    private let sendGate: SuspendedSendGate?

    init(
        initialMessages: [Data] = [],
        suspendedSendNumber: Int? = nil,
        sendGate: SuspendedSendGate? = nil
    ) {
        messages = initialMessages
        self.suspendedSendNumber = suspendedSendNumber
        self.sendGate = sendGate
    }

    func send(_ data: Data) async throws {
        let shouldSuspend = lock.withLock {
            sendCount += 1
            return sendCount == suspendedSendNumber
        }
        if shouldSuspend, let sendGate {
            await sendGate.wait()
        }
    }

    func receive() async throws -> Data {
        if let message = beginReceive() {
            return message
        }
        return try await withCheckedThrowingContinuation(register)
    }

    private func beginReceive() -> Data? {
        lock.lock()
        receiveCount += 1
        let ready = receiveCountWaiters.filter { $0.value.count <= receiveCount }
        for id in ready.keys {
            receiveCountWaiters.removeValue(forKey: id)
        }
        let message = messages.isEmpty ? nil : messages.removeFirst()
        lock.unlock()
        ready.values.forEach { $0.continuation.resume() }
        return message
    }

    private func register(_ continuation: CheckedContinuation<Data, Error>) {
        lock.lock()
        if !messages.isEmpty {
            let message = messages.removeFirst()
            lock.unlock()
            continuation.resume(returning: message)
        } else {
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func close() {}

    func deliver(_ data: Data) {
        lock.lock()
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            lock.unlock()
            waiter.resume(returning: data)
        } else {
            messages.append(data)
            lock.unlock()
        }
    }

    func waitForReceiveCount(_ count: Int) async throws {
        let id = UUID()
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if receiveCount >= count {
                lock.unlock()
                continuation.resume()
                return
            }
            receiveCountWaiters[id] = ReceiveCountWaiter(
                count: count,
                continuation: continuation
            )
            lock.unlock()

            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.timeoutReceiveCountWaiter(id)
            }
        }
    }

    private func timeoutReceiveCountWaiter(_ id: UUID) {
        lock.lock()
        let waiter = receiveCountWaiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.continuation.resume(throwing: TestError.timeout)
    }
}

private actor SuspendedSendGate {
    private var isOpen = false
    private var entered = false
    private var openWaiters: [CheckedContinuation<Void, Never>] = []
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !isOpen else { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func open() {
        isOpen = true
        let waiters = openWaiters
        openWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private func setupCompleteMessage() -> Data {
    Data(#"{"setupComplete":{}}"#.utf8)
}

private func staleSetupMessage(handle: String) -> Data {
    Data(
        #"{"setupComplete":{},"sessionResumptionUpdate":{"newHandle":"\#(handle)","resumable":true}}"#.utf8
    )
}

private func goAwayMessage() -> Data {
    Data(#"{"goAway":{"timeLeft":"1s"}}"#.utf8)
}

private func rateLimitMessage() -> Data {
    Data(#"{"error":{"code":429}}"#.utf8)
}

private func normalOutputMessage() -> Data {
    Data(
        #"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAABAA=="}}]},"turnComplete":true}}"#.utf8
    )
}

private func generationCompleteMessage() -> Data {
    Data(
        #"{"serverContent":{"outputTranscription":{"text":"ni "},"generationComplete":true}}"#.utf8
    )
}

private func lateResponseDataMessage() -> Data {
    Data(
        #"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AAABAA=="}}]},"outputTranscription":{"text":"ni hao"}}}"#.utf8
    )
}

private func turnCompleteMessage() -> Data {
    Data(#"{"serverContent":{"turnComplete":true}}"#.utf8)
}

private func interruptedResponseMessage() -> Data {
    Data(
        #"{"serverContent":{"outputTranscription":{"text":"stopped"},"interrupted":true}}"#.utf8
    )
}

private func corruptNonfinalOutputMessage() -> Data {
    Data(
        #"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/wav","data":"AAABAA=="}}]},"turnComplete":false}}"#.utf8
    )
}
