import Foundation
import STSProtocol
import Testing

@Suite("Protocol fixtures")
struct ProtocolFixtureTests {
    @Test func decodesSessionOpenFixture() throws {
        let message = try decodeFixture("session-open.json", as: ClientMessage.self)

        #expect(message == .sessionOpen(.init(
            filePath: "/tmp/episode.mkv",
            trackID: 2,
            mediaTime: 12.5,
            targetLanguage: .simplifiedChinese,
            generationID: 7
        )))
    }

    @Test func decodesPlayerHeartbeatFixture() throws {
        let message = try decodeFixture("player-heartbeat.json", as: ClientMessage.self)

        #expect(message == .playerHeartbeat(.init(
            paused: false,
            volume: 72,
            muted: false,
            speed: 1,
            lastTimeEventSequence: 41,
            generationID: 7
        )))
    }

    @Test func decodesSessionReadyFixture() throws {
        let message = try decodeFixture("session-ready.json", as: ServerMessage.self)

        #expect(message == .sessionReady(.init(
            playableStart: 12.5,
            coverageEnd: 20.5,
            generationID: 7
        )))
    }

    @Test func decodesSessionStateFixture() throws {
        let message = try decodeFixture("session-state.json", as: ServerMessage.self)

        #expect(message == .sessionState(.init(
            state: .prebuffering,
            bufferSeconds: 6.5,
            degradationReason: nil
        )))
    }

    @Test func sessionStateEncodesAbsentDegradationAsExplicitNull() throws {
        let data = try JSONEncoder.sts.encode(ServerMessage.sessionState(.init(
            state: .prebuffering,
            bufferSeconds: 6.5,
            degradationReason: nil
        )))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object.keys.contains("degradation_reason"))
        #expect(object["degradation_reason"] is NSNull)
    }

    @Test func sessionStateRequiresExplicitDegradationField() {
        let data = Data("""
            {
              "type": "session.state",
              "state": "prebuffering",
              "buffer_seconds": 6.5
            }
            """.utf8)

        #expect(throws: DecodingError.self) {
            try JSONDecoder.sts.decode(ServerMessage.self, from: data)
        }
    }

    @Test func decodesSessionErrorFixture() throws {
        let message = try decodeFixture("session-error.json", as: ServerMessage.self)

        #expect(message == .sessionError(.init(
            code: .sessionInUse,
            retryable: false,
            userMessage: "Another IINA session is active."
        )))
    }

    @Test func rejectsUnsupportedTargetLanguage() {
        let data = Data("""
            {
              "type": "session.open",
              "file_path": "/tmp/episode.mkv",
              "track_id": 2,
              "media_time": 12.5,
              "target_language": "en-US",
              "generation_id": 7
            }
            """.utf8)

        #expect(throws: DecodingError.self) {
            try JSONDecoder.sts.decode(ClientMessage.self, from: data)
        }
    }

    @Test func rejectsIntegersOutsideJavaScriptSafeRange() {
        let data = Data("""
            {
              "type": "session.open",
              "file_path": "/tmp/episode.mkv",
              "track_id": 2,
              "media_time": 12.5,
              "target_language": "zh-Hans",
              "generation_id": 9007199254740992
            }
            """.utf8)

        #expect(throws: DecodingError.self) {
            try JSONDecoder.sts.decode(ClientMessage.self, from: data)
        }
    }

    @Test func refusesToEncodeIntegersTypeScriptCannotRepresent() {
        let unsafeGeneration = ClientMessage.transportSeek(.init(
            mediaTime: 12.5,
            generationID: 9_007_199_254_740_992
        ))
        let negativeTrack = ClientMessage.sessionOpen(.init(
            filePath: "/tmp/episode.mkv",
            trackID: -1,
            mediaTime: 12.5,
            targetLanguage: .simplifiedChinese,
            generationID: 7
        ))

        #expect(throws: EncodingError.self) {
            try JSONEncoder.sts.encode(unsafeGeneration)
        }
        #expect(throws: EncodingError.self) {
            try JSONEncoder.sts.encode(negativeTrack)
        }
    }

    @Test func rendezvousUsesStableSnakeCaseKeys() throws {
        let rendezvous = Rendezvous(port: 51_234, processID: 987, sessionToken: "secret")
        let data = try JSONEncoder.sts.encode(rendezvous)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object["port"] as? Int == 51_234)
        #expect(object["process_id"] as? Int == 987)
        #expect(object["session_token"] as? String == "secret")
    }

    @Test func stableErrorsKeepWireCodes() throws {
        let data = try JSONEncoder.sts.encode(StableError.translationUnavailable)

        #expect(String(decoding: data, as: UTF8.self) == "\"translation_unavailable\"")
        #expect(try JSONDecoder.sts.decode(StableError.self, from: data) == .translationUnavailable)
    }

    private func decodeFixture<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        let data = try Data(contentsOf: fixtureURL(name))
        return try JSONDecoder.sts.decode(type, from: data)
    }

    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Fixtures/protocol/\(name)")
    }
}
