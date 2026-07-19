import Foundation
import STSFakeGemini
import STSTranslation
import Testing

@Suite("GeminiLiveEngineTests", .serialized, .timeLimit(.minutes(1)))
struct GeminiLiveEngineTests {
    @Test func sendsLockedSetupBeforeExactRealtimeAudio() async throws {
        try await withServer(.normal) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 8))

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
            #expect(first.sourceSegmentID == 3_401)
            #expect(first.sourceMediaRange == 4.0..<5.0)
            #expect(first.responseSequence == 1)
            #expect(first.pcm.isEmpty)
            #expect(first.outputTranscription == .partial("wire-translation"))
            #expect(second.sourceSegmentID == 3_401)
            #expect(second.responseSequence == 1)
            #expect(second.pcm.count == 4)
            #expect(second.outputTranscription == .partial("wire-translation"))
            #expect(third.sourceSegmentID == 3_401)
            #expect(third.responseSequence == 1)
            #expect(third.inputTranscription == .final("wire-source"))
            #expect(third.outputTranscription == .final("wire-translation"))
            await engine.close()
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
            try await Task.sleep(for: .milliseconds(250))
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
            try await Task.sleep(for: .milliseconds(10))
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 201))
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

    @Test func surfacesDelayDisconnectRateLimitAndGoAwayEvents() async throws {
        try await assertScenario(.delay, expects: { event in
            if case .output = event { true } else { false }
        })
        try await assertScenario(.disconnect, expects: { event in
            event == .fault(.disconnected)
        })
        try await assertScenario(.rateLimit, expects: { event in
            event == .fault(.rateLimited)
        })
        try await assertScenario(.goAway, expects: { event in
            event == .session(.goAway(timeLeft: .seconds(1)))
        })
    }

    @Test func validatesOutputPCMAndSupportsTranscriptionOnlyAndSilentTurns() async throws {
        try await assertScenario(.invalidPCM, expects: { event in
            event == .fault(.invalidOutputPCM(byteCount: 3))
        })
        try await assertScenario(.transcriptionOnly, expects: { event in
            guard case let .output(output) = event else { return false }
            return output.pcm.isEmpty
                && output.inputTranscription == .final("input-only")
                && output.outputTranscription == .final("translated-only")
        })
        try await assertScenario(.silentOutput, expects: { event in
            guard case let .output(output) = event else { return false }
            return output.pcm.isEmpty
                && output.inputTranscription == .unavailable
                && output.outputTranscription == .unavailable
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
                if case .session(.resumableHandle) = $0 { return true }
                if case .session(.goAway) = $0 { return true }
                return false
            }
            #expect(event == .session(.goAway(timeLeft: .seconds(1))))
            await engine.close()
        }
    }

    @Test func reportsResumableHandlesAndSendsResumeAndEndStreamMessages() async throws {
        try await withServer(.normal) { fake in
            let engine = GeminiLiveEngine(endpoint: fake.endpoint, tokens: fake.tokenBroker())
            var iterator = engine.events().makeAsyncIterator()
            try await engine.open(.japaneseToSimplifiedChinese(generationID: 89))
            let handleEvent = try await nextEvent(from: &iterator) {
                if case .session(.resumableHandle) = $0 { true } else { false }
            }
            #expect(handleEvent == .session(.resumableHandle("resume-handle")))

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
}

private actor TranslationEventRecorder {
    private var events: [TranslationEvent] = []

    var outputs: [TranslationOutput] {
        events.compactMap {
            guard case let .output(output) = $0 else { return nil }
            return output
        }
    }

    func append(_ event: TranslationEvent) {
        events.append(event)
    }
}
