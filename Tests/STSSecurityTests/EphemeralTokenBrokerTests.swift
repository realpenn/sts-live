import Foundation
@testable import STSSecurity
import Testing

@Suite("EphemeralTokenBrokerTests")
struct EphemeralTokenBrokerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func tokenRequestLocksTranslationConfiguration() async throws {
        let credentials = InMemoryCredentialStore(apiKey: "unit-test-api-key")
        let http = RecordingTokenHTTPClient(
            expectedAPIKey: "unit-test-api-key",
            response: .init(
                statusCode: 200,
                body: Data(
                    #"{"expireTime":"2027-01-15T09:30:00Z","metadata":{"active":true,"items":[null,false,1.5e2]},"name":"ephemeral-session-\u0074oken","uses":1}"#.utf8
                )
            )
        )
        let broker = EphemeralTokenBroker(
            credentials: credentials,
            http: http,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let token = try await broker.issue()
        let request = try #require(await http.lastRequest())
        let json = try #require(
            JSONSerialization.jsonObject(with: request.body) as? [String: Any]
        )
        let setup = try #require(json["bidiGenerateContentSetup"] as? [String: Any])
        let generation = try #require(setup["generationConfig"] as? [String: Any])
        let translation = try #require(generation["translationConfig"] as? [String: Any])

        #expect(request.method == "POST")
        #expect(request.url.absoluteString == "https://generativelanguage.googleapis.com/v1alpha/auth_tokens")
        #expect(await http.receivedExpectedAPIKey())
        #expect(json["uses"] as? Int == 1)
        #expect(setup["model"] as? String == "models/gemini-3.5-live-translate-preview")
        #expect(generation["responseModalities"] as? [String] == ["AUDIO"])
        #expect(translation["targetLanguageCode"] as? String == "zh-Hans")
        #expect(translation["echoTargetLanguage"] as? Bool == false)
        #expect((setup["inputAudioTranscription"] as? [String: Any])?.isEmpty == true)
        #expect((setup["outputAudioTranscription"] as? [String: Any])?.isEmpty == true)
        #expect(token.uses == 1)
        #expect(token.expiresAt == now.addingTimeInterval(30 * 60))
        #expect(token.newSessionsExpireAt == now.addingTimeInterval(60))
        #expect(readTestSecret(token.value) == "ephemeral-session-token")
        #expect(!String(describing: token).contains("ephemeral-session-token"))
        #expect(!String(describing: request).contains("unit-test-api-key"))
        let fieldMask = try #require(json["fieldMask"] as? String)
        #expect(fieldMask == [
            "model",
            "generationConfig.responseModalities",
            "generationConfig.translationConfig",
            "inputAudioTranscription",
            "outputAudioTranscription",
        ].joined(separator: ","))
        #expect(!fieldMask.contains("sessionResumption"))
        #expect(!fieldMask.contains("contextWindowCompression"))
        #expect(setup["sessionResumption"] == nil)
        #expect(setup["contextWindowCompression"] == nil)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let encodedExpiry = try #require(json["expireTime"] as? String)
        let encodedNewSessionExpiry = try #require(json["newSessionExpireTime"] as? String)
        #expect(formatter.date(from: encodedExpiry) == now.addingTimeInterval(30 * 60))
        #expect(formatter.date(from: encodedNewSessionExpiry) == now.addingTimeInterval(60))
    }

    @Test func expiryNeverExceedsThirtyMinutes() async throws {
        let broker = EphemeralTokenBroker(
            credentials: InMemoryCredentialStore(apiKey: "key"),
            http: RecordingTokenHTTPClient(
                response: .init(statusCode: 200, body: Data(#"{"name":"token"}"#.utf8))
            ),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let token = try await broker.issue()

        #expect(token.expiresAt.timeIntervalSince(now) <= 30 * 60)
        #expect(token.newSessionsExpireAt <= token.expiresAt)
    }

    @Test func sequentialIssuesReloadAPIKeyAndUseFreshRequestCopies() async throws {
        let credentials = CountingCredentialStore(apiKey: "cached-api-key")
        let http = FreshTokenHTTPClient()
        let broker = EphemeralTokenBroker(
            credentials: credentials,
            http: http,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        _ = try await broker.issue()
        _ = try await broker.issue()

        #expect(credentials.loadCount == 2)
        #expect(await http.receivedAPIKeys() == ["cached-api-key", "cached-api-key"])
        #expect(await http.receivedDistinctRequestSecrets())
        #expect(await http.allRequestSecretsAreErased())
    }

    @Test func concurrentIssuesAcrossBrokerCopiesLoadFreshAPIKeys() async throws {
        let credentials = CountingCredentialStore(apiKey: "shared-api-key")
        let http = FreshTokenHTTPClient()
        let broker = EphemeralTokenBroker(
            credentials: credentials,
            http: http,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        let brokerCopy = broker

        async let first = broker.issue()
        async let second = brokerCopy.issue()
        _ = try await (first, second)

        #expect(credentials.loadCount == 2)
        #expect(await http.receivedAPIKeys().count == 2)
    }

    @Test func missingAPIKeyIsReportedAcrossBrokerCopies() async {
        let credentials = CountingCredentialStore()
        let broker = EphemeralTokenBroker(
            credentials: credentials,
            http: FreshTokenHTTPClient(),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        let brokerCopy = broker

        await #expect(throws: EphemeralTokenBrokerError.missingAPIKey) {
            try await broker.issue()
        }
        await #expect(throws: EphemeralTokenBrokerError.missingAPIKey) {
            try await brokerCopy.issue()
        }

        #expect(credentials.loadCount == 2)
    }

    @Test func credentialLoadFailureIsReportedAcrossBrokerCopies() async {
        let credentials = ThrowingCountingCredentialStore()
        let broker = EphemeralTokenBroker(
            credentials: credentials,
            http: FreshTokenHTTPClient(),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        let brokerCopy = broker

        await #expect(throws: TestCredentialLoadError.failed) {
            try await broker.issue()
        }
        await #expect(throws: TestCredentialLoadError.failed) {
            try await brokerCopy.issue()
        }

        #expect(credentials.loadCount == 2)
    }

    @Test func missingKeyAndServerFailuresHaveSanitizedDescriptions() async throws {
        let missingKeyBroker = EphemeralTokenBroker(
            credentials: InMemoryCredentialStore(),
            http: RecordingTokenHTTPClient(response: .init(statusCode: 200, body: Data())),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        await #expect(throws: EphemeralTokenBrokerError.missingAPIKey) {
            try await missingKeyBroker.issue()
        }
        #expect(
            EphemeralTokenBrokerError.missingAPIKey.description
                == "No Gemini API key is configured in the dotenv credential file"
        )

        let apiKey = "must-not-leak-api-key"
        let returnedToken = "must-not-leak-token"
        let failingHTTP = RecordingTokenHTTPClient(
            response: .init(
                statusCode: 401,
                body: Data(#"{"error":"must-not-leak-api-key must-not-leak-token"}"#.utf8)
            )
        )
        let failingBroker = EphemeralTokenBroker(
            credentials: InMemoryCredentialStore(apiKey: apiKey),
            http: failingHTTP,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        do {
            _ = try await failingBroker.issue()
            Issue.record("Expected the broker to reject an HTTP 401 response")
        } catch {
            let description = String(describing: error)
            #expect(!description.contains(apiKey))
            #expect(!description.contains(returnedToken))
            #expect(description.contains("401"))
        }

        let request = try #require(await failingHTTP.lastRequest())
        #expect(!String(describing: request).contains(apiKey))
        #expect(String(describing: request).contains("[REDACTED]"))
    }

    @Test func productionTransportDisablesPersistenceAndBuildsPrivateRequest() throws {
        let configuration = URLSessionEphemeralTokenHTTPClient.makeEphemeralConfiguration()
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)

        let client = URLSessionEphemeralTokenHTTPClient(
            session: URLSession(configuration: configuration)
        )
        let request = TokenHTTPRequest(
            method: "POST",
            url: EphemeralTokenBroker.endpoint,
            apiKey: Secret("transport-test-api-key"),
            body: Data("{}".utf8)
        )

        let urlRequest = client.makeURLRequest(request)

        #expect(urlRequest.value(forHTTPHeaderField: "x-goog-api-key") == "transport-test-api-key")
        #expect(urlRequest.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(urlRequest.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(urlRequest.httpShouldHandleCookies == false)
    }

    @Test func transportMalformedAndEmptyTokenFailuresStaySanitized() async throws {
        let key = "transport-secret-api-key"
        let transportBroker = EphemeralTokenBroker(
            credentials: InMemoryCredentialStore(apiKey: key),
            http: ThrowingTokenHTTPClient(),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        await #expect(throws: EphemeralTokenBrokerError.transportFailure) {
            try await transportBroker.issue()
        }

        let invalidUTF8Token = Data([
            0x7B, 0x22, 0x6E, 0x61, 0x6D, 0x65, 0x22, 0x3A, 0x22,
            0xFF,
            0x22, 0x7D,
        ])
        for body in [
            Data("not-json-with-\(key)".utf8),
            Data(#"{"name":""}"#.utf8),
            invalidUTF8Token,
        ] {
            let broker = EphemeralTokenBroker(
                credentials: InMemoryCredentialStore(apiKey: key),
                http: RecordingTokenHTTPClient(
                    expectedAPIKey: key,
                    response: .init(statusCode: 200, body: body)
                ),
                now: { Date(timeIntervalSince1970: 1_800_000_000) }
            )
            do {
                _ = try await broker.issue()
                Issue.record("Expected invalid token response to fail")
            } catch {
                #expect(error as? EphemeralTokenBrokerError == .invalidResponse)
                #expect(!String(describing: error).contains(key))
            }
        }
    }
}

private actor RecordingTokenHTTPClient: EphemeralTokenHTTPClient {
    private let expectedAPIKey: String?
    private let response: TokenHTTPResponse
    private var recordedRequest: TokenHTTPRequest?
    private var matchedExpectedAPIKey = false

    init(expectedAPIKey: String? = nil, response: TokenHTTPResponse) {
        self.expectedAPIKey = expectedAPIKey
        self.response = response
    }

    func send(_ request: TokenHTTPRequest) async throws -> TokenHTTPResponse {
        recordedRequest = request
        request.apiKey.withUTF8String { matchedExpectedAPIKey = $0 == expectedAPIKey }
        return response
    }

    func lastRequest() -> TokenHTTPRequest? {
        recordedRequest
    }

    func receivedExpectedAPIKey() -> Bool {
        matchedExpectedAPIKey
    }
}

private actor FreshTokenHTTPClient: EphemeralTokenHTTPClient {
    private var apiKeys: [String] = []
    private var requestSecrets: [Secret] = []

    func send(_ request: TokenHTTPRequest) async throws -> TokenHTTPResponse {
        request.apiKey.withUTF8String { apiKeys.append($0) }
        requestSecrets.append(request.apiKey)
        return TokenHTTPResponse(statusCode: 200, body: Data(#"{"name":"token"}"#.utf8))
    }

    func receivedAPIKeys() -> [String] {
        apiKeys
    }

    func receivedDistinctRequestSecrets() -> Bool {
        Set(requestSecrets.map(ObjectIdentifier.init)).count == requestSecrets.count
    }

    func allRequestSecretsAreErased() -> Bool {
        requestSecrets.allSatisfy(\.isEmpty)
    }
}

private struct ThrowingTokenHTTPClient: EphemeralTokenHTTPClient {
    func send(_: TokenHTTPRequest) async throws -> TokenHTTPResponse {
        throw TestTransportError()
    }
}

private struct TestTransportError: Error, CustomStringConvertible {
    var description: String { "transport failure containing transport-secret-api-key" }
}

private final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    init(apiKey: String? = nil) {
        value = apiKey
    }

    func load() throws -> Secret? {
        lock.lock()
        defer { lock.unlock() }
        return value.map(Secret.init)
    }

    func save(_ secret: Secret) throws {
        lock.lock()
        defer { lock.unlock() }
        secret.withUTF8String { value = $0 }
    }

    func delete() throws {
        lock.lock()
        defer { lock.unlock() }
        value = nil
    }
}

private final class CountingCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    private var loads = 0

    init(apiKey: String? = nil) {
        value = apiKey
    }

    var loadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return loads
    }

    func load() throws -> Secret? {
        lock.lock()
        defer { lock.unlock() }
        loads += 1
        return value.map(Secret.init)
    }

    func save(_ secret: Secret) throws {
        lock.lock()
        defer { lock.unlock() }
        secret.withUTF8String { value = $0 }
    }

    func delete() throws {
        lock.lock()
        defer { lock.unlock() }
        value = nil
    }
}

private enum TestCredentialLoadError: Error, Equatable {
    case failed
}

private final class ThrowingCountingCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var loads = 0

    var loadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return loads
    }

    func load() throws -> Secret? {
        lock.lock()
        defer { lock.unlock() }
        loads += 1
        throw TestCredentialLoadError.failed
    }

    func save(_: Secret) throws {}

    func delete() throws {}
}

private func readTestSecret(_ secret: Secret) -> String {
    var result = ""
    secret.withUTF8String { result = $0 }
    return result
}
