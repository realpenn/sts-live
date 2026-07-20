import Darwin
import Foundation

public struct TokenHTTPRequest: Sendable, CustomStringConvertible {
    public let method: String
    public let url: URL
    public let apiKey: Secret
    public let body: Data

    public var description: String {
        "TokenHTTPRequest(method: \(method), url: \(url.absoluteString), "
            + "x-goog-api-key: [REDACTED], bodyBytes: \(body.count))"
    }
}

public struct TokenHTTPResponse: Sendable, CustomStringConvertible {
    public let statusCode: Int
    public let body: Secret

    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = Secret(copying: body)
    }

    init(statusCode: Int, body: Secret) {
        self.statusCode = statusCode
        self.body = body
    }

    public var description: String {
        "TokenHTTPResponse(statusCode: \(statusCode), body: [REDACTED])"
    }
}

public protocol EphemeralTokenHTTPClient: Sendable {
    func send(_ request: TokenHTTPRequest) async throws -> TokenHTTPResponse
}

public struct URLSessionEphemeralTokenHTTPClient: EphemeralTokenHTTPClient {
    private let session: URLSession

    public init() {
        session = URLSession(configuration: Self.makeEphemeralConfiguration())
    }

    public init(session: URLSession) {
        self.session = session
    }

    static func makeEphemeralConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    func makeURLRequest(_ request: TokenHTTPRequest) -> URLRequest {
        var urlRequest = URLRequest(
            url: request.url,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.httpShouldHandleCookies = false
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.apiKey.withUTF8String {
            urlRequest.setValue($0, forHTTPHeaderField: "x-goog-api-key")
        }
        return urlRequest
    }

    public func send(_ request: TokenHTTPRequest) async throws -> TokenHTTPResponse {
        var (body, response) = try await session.data(for: makeURLRequest(request))
        defer { body.resetBytes(in: 0..<body.count) }
        guard let response = response as? HTTPURLResponse else {
            throw EphemeralTokenBrokerError.invalidResponse
        }
        return TokenHTTPResponse(
            statusCode: response.statusCode,
            body: Secret(copying: body)
        )
    }
}

public final class EphemeralToken: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: Secret
    public let expiresAt: Date
    public let newSessionsExpireAt: Date
    public let uses: Int

    init(value: Secret, expiresAt: Date, newSessionsExpireAt: Date, uses: Int) {
        self.value = value
        self.expiresAt = expiresAt
        self.newSessionsExpireAt = newSessionsExpireAt
        self.uses = uses
    }

    public var description: String {
        "EphemeralToken(value: [REDACTED], uses: \(uses), expiresAt: \(expiresAt))"
    }

    public var debugDescription: String { description }
}

public enum EphemeralTokenBrokerError: Error, Equatable, CustomStringConvertible, Sendable {
    case missingAPIKey
    case invalidResponse
    case httpStatus(Int)
    case transportFailure

    public var description: String {
        switch self {
        case .missingAPIKey:
            "No Gemini API key is stored in Keychain"
        case .invalidResponse:
            "Gemini token service returned an invalid response"
        case let .httpStatus(status):
            "Gemini token service returned HTTP \(status)"
        case .transportFailure:
            "Gemini token service request failed"
        }
    }
}

public struct EphemeralTokenBroker: Sendable {
    public static let endpoint = URL(
        string: "https://generativelanguage.googleapis.com/v1alpha/auth_tokens"
    )!
    public static let model = "models/gemini-3.5-live-translate-preview"

    private let apiKeyState: CachedAPIKeyState
    private let http: any EphemeralTokenHTTPClient
    private let now: @Sendable () -> Date

    public init(
        keychain: KeychainStore = KeychainStore(),
        http: any EphemeralTokenHTTPClient = URLSessionEphemeralTokenHTTPClient(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        apiKeyState = CachedAPIKeyState(keychain: keychain)
        self.http = http
        self.now = now
    }

    public func issue() async throws -> EphemeralToken {
        guard let apiKey = try await apiKeyState.requestCopy() else {
            throw EphemeralTokenBrokerError.missingAPIKey
        }
        defer { apiKey.erase() }

        let issuedAt = now()
        let expiresAt = issuedAt.addingTimeInterval(30 * 60)
        let newSessionsExpireAt = issuedAt.addingTimeInterval(60)
        let body = try makeRequestBody(
            expiresAt: expiresAt,
            newSessionsExpireAt: newSessionsExpireAt
        )
        let request = TokenHTTPRequest(
            method: "POST",
            url: Self.endpoint,
            apiKey: apiKey,
            body: body
        )

        let response: TokenHTTPResponse
        do {
            response = try await http.send(request)
        } catch let error as EphemeralTokenBrokerError {
            throw error
        } catch {
            throw EphemeralTokenBrokerError.transportFailure
        }

        defer { response.body.erase() }
        guard (200..<300).contains(response.statusCode) else {
            throw EphemeralTokenBrokerError.httpStatus(response.statusCode)
        }

        let value = response.body.withUnsafeBytes { TokenResponseParser.parse($0) }
        guard let value, !value.isEmpty else {
            throw EphemeralTokenBrokerError.invalidResponse
        }

        return EphemeralToken(
            value: value,
            expiresAt: expiresAt,
            newSessionsExpireAt: newSessionsExpireAt,
            uses: 1
        )
    }

    private func makeRequestBody(expiresAt: Date, newSessionsExpireAt: Date) throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let request = CreateTokenRequest(
            uses: 1,
            expireTime: formatter.string(from: expiresAt),
            newSessionExpireTime: formatter.string(from: newSessionsExpireAt),
            fieldMask: [
                "model",
                "generationConfig.responseModalities",
                "generationConfig.translationConfig",
                "inputAudioTranscription",
                "outputAudioTranscription",
            ].joined(separator: ","),
            bidiGenerateContentSetup: .init(
                model: Self.model,
                generationConfig: .init(
                    responseModalities: ["AUDIO"],
                    translationConfig: .init(
                        targetLanguageCode: "zh-Hans",
                        echoTargetLanguage: false
                    )
                ),
                inputAudioTranscription: .init(),
                outputAudioTranscription: .init()
            )
        )
        return try JSONEncoder().encode(request)
    }
}

private actor CachedAPIKeyState {
    private enum State {
        case unloaded
        case missing
        case loaded(Secret)
        case failed(any Error)
    }

    private let keychain: KeychainStore
    private var state = State.unloaded

    init(keychain: KeychainStore) {
        self.keychain = keychain
    }

    func requestCopy() throws -> Secret? {
        switch state {
        case .unloaded:
            let loaded: Secret?
            do {
                loaded = try keychain.load()
            } catch {
                state = .failed(error)
                throw error
            }
            guard let loaded else {
                state = .missing
                return nil
            }
            guard !loaded.isEmpty else {
                loaded.erase()
                state = .missing
                return nil
            }
            state = .loaded(loaded)
            return loaded.copy()
        case .missing:
            return nil
        case let .loaded(cached):
            return cached.copy()
        case let .failed(error):
            throw error
        }
    }
}

private struct CreateTokenRequest: Encodable {
    let uses: Int
    let expireTime: String
    let newSessionExpireTime: String
    let fieldMask: String
    let bidiGenerateContentSetup: BidiGenerateContentSetup
}

private struct BidiGenerateContentSetup: Encodable {
    let model: String
    let generationConfig: GenerationConfig
    let inputAudioTranscription: EmptyConfiguration
    let outputAudioTranscription: EmptyConfiguration
}

private struct GenerationConfig: Encodable {
    let responseModalities: [String]
    let translationConfig: TranslationConfig
}

private struct TranslationConfig: Encodable {
    let targetLanguageCode: String
    let echoTargetLanguage: Bool
}

private struct EmptyConfiguration: Encodable {}

private struct TokenResponseParser {
    private let bytes: UnsafeRawBufferPointer
    private var index = 0

    private init(bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
    }

    static func parse(_ bytes: UnsafeRawBufferPointer) -> Secret? {
        var parser = Self(bytes: bytes)
        return parser.parseObject()
    }

    private mutating func parseObject() -> Secret? {
        skipWhitespace()
        guard consume(ascii: "{") else { return nil }
        skipWhitespace()

        var tokenBytes = ContiguousArray<UInt8>()
        var foundToken = false
        defer { Self.erase(&tokenBytes) }

        if consume(ascii: "}") {
            skipWhitespace()
            return nil
        }

        while true {
            guard var key = parseString() else { return nil }
            defer { Self.erase(&key) }
            skipWhitespace()
            guard consume(ascii: ":") else { return nil }
            skipWhitespace()

            if key.elementsEqual("name".utf8) {
                guard !foundToken, let parsedToken = parseString() else { return nil }
                tokenBytes = parsedToken
                foundToken = true
            } else {
                guard skipValue(depth: 0) else { return nil }
            }

            skipWhitespace()
            if consume(ascii: "}") {
                skipWhitespace()
                guard index == bytes.count, foundToken, !tokenBytes.isEmpty else { return nil }
                return Secret(copying: tokenBytes)
            }
            guard consume(ascii: ",") else { return nil }
            skipWhitespace()
        }
    }

    private mutating func parseString() -> ContiguousArray<UInt8>? {
        guard consume(ascii: "\"") else { return nil }
        var output = ContiguousArray<UInt8>()
        var succeeded = false
        defer {
            if !succeeded {
                Self.erase(&output)
            }
        }

        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case Character("\"").asciiValue!:
                succeeded = true
                return output
            case Character("\\").asciiValue!:
                guard index < bytes.count else { return nil }
                let escape = bytes[index]
                index += 1
                switch escape {
                case Character("\"").asciiValue!, Character("\\").asciiValue!, Character("/").asciiValue!:
                    output.append(escape)
                case Character("b").asciiValue!:
                    output.append(0x08)
                case Character("f").asciiValue!:
                    output.append(0x0C)
                case Character("n").asciiValue!:
                    output.append(0x0A)
                case Character("r").asciiValue!:
                    output.append(0x0D)
                case Character("t").asciiValue!:
                    output.append(0x09)
                case Character("u").asciiValue!:
                    guard appendUnicodeEscape(to: &output) else { return nil }
                default:
                    return nil
                }
            case 0..<0x20:
                return nil
            default:
                if byte < 0x80 {
                    output.append(byte)
                } else if !appendRawUTF8Sequence(starting: byte, to: &output) {
                    return nil
                }
            }
        }
        return nil
    }

    private mutating func appendRawUTF8Sequence(
        starting leadingByte: UInt8,
        to output: inout ContiguousArray<UInt8>
    ) -> Bool {
        let continuationCount: Int
        let secondByteRange: ClosedRange<UInt8>
        switch leadingByte {
        case 0xC2...0xDF:
            continuationCount = 1
            secondByteRange = 0x80...0xBF
        case 0xE0:
            continuationCount = 2
            secondByteRange = 0xA0...0xBF
        case 0xE1...0xEC, 0xEE...0xEF:
            continuationCount = 2
            secondByteRange = 0x80...0xBF
        case 0xED:
            continuationCount = 2
            secondByteRange = 0x80...0x9F
        case 0xF0:
            continuationCount = 3
            secondByteRange = 0x90...0xBF
        case 0xF1...0xF3:
            continuationCount = 3
            secondByteRange = 0x80...0xBF
        case 0xF4:
            continuationCount = 3
            secondByteRange = 0x80...0x8F
        default:
            return false
        }

        guard index + continuationCount <= bytes.count,
              secondByteRange.contains(bytes[index])
        else { return false }
        for offset in 1..<continuationCount where !(0x80...0xBF).contains(bytes[index + offset]) {
            return false
        }

        output.append(leadingByte)
        for offset in 0..<continuationCount {
            output.append(bytes[index + offset])
        }
        index += continuationCount
        return true
    }

    private mutating func appendUnicodeEscape(to output: inout ContiguousArray<UInt8>) -> Bool {
        guard let first = parseHexQuad() else { return false }
        let scalar: UInt32
        if (0xD800...0xDBFF).contains(first) {
            guard consume(ascii: "\\"), consume(ascii: "u"),
                  let second = parseHexQuad(), (0xDC00...0xDFFF).contains(second)
            else { return false }
            scalar = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
        } else {
            guard !(0xDC00...0xDFFF).contains(first) else { return false }
            scalar = first
        }
        appendUTF8(scalar, to: &output)
        return true
    }

    private mutating func parseHexQuad() -> UInt32? {
        guard index + 4 <= bytes.count else { return nil }
        var result: UInt32 = 0
        for _ in 0..<4 {
            let byte = bytes[index]
            index += 1
            let digit: UInt32
            switch byte {
            case 48...57: digit = UInt32(byte - 48)
            case 65...70: digit = UInt32(byte - 65 + 10)
            case 97...102: digit = UInt32(byte - 97 + 10)
            default: return nil
            }
            result = (result << 4) | digit
        }
        return result
    }

    private func appendUTF8(_ scalar: UInt32, to output: inout ContiguousArray<UInt8>) {
        switch scalar {
        case ...0x7F:
            output.append(UInt8(scalar))
        case ...0x7FF:
            output.append(UInt8(0xC0 | (scalar >> 6)))
            output.append(UInt8(0x80 | (scalar & 0x3F)))
        case ...0xFFFF:
            output.append(UInt8(0xE0 | (scalar >> 12)))
            output.append(UInt8(0x80 | ((scalar >> 6) & 0x3F)))
            output.append(UInt8(0x80 | (scalar & 0x3F)))
        default:
            output.append(UInt8(0xF0 | (scalar >> 18)))
            output.append(UInt8(0x80 | ((scalar >> 12) & 0x3F)))
            output.append(UInt8(0x80 | ((scalar >> 6) & 0x3F)))
            output.append(UInt8(0x80 | (scalar & 0x3F)))
        }
    }

    private mutating func skipValue(depth: Int) -> Bool {
        guard depth < 64, index < bytes.count else { return false }
        switch bytes[index] {
        case Character("\"").asciiValue!:
            guard var value = parseString() else { return false }
            Self.erase(&value)
            return true
        case Character("{").asciiValue!:
            return skipObject(depth: depth + 1)
        case Character("[").asciiValue!:
            return skipArray(depth: depth + 1)
        case Character("t").asciiValue!:
            return consume(literal: "true")
        case Character("f").asciiValue!:
            return consume(literal: "false")
        case Character("n").asciiValue!:
            return consume(literal: "null")
        default:
            return skipNumber()
        }
    }

    private mutating func skipObject(depth: Int) -> Bool {
        guard consume(ascii: "{") else { return false }
        skipWhitespace()
        if consume(ascii: "}") { return true }
        while true {
            guard var key = parseString() else { return false }
            Self.erase(&key)
            skipWhitespace()
            guard consume(ascii: ":") else { return false }
            skipWhitespace()
            guard skipValue(depth: depth) else { return false }
            skipWhitespace()
            if consume(ascii: "}") { return true }
            guard consume(ascii: ",") else { return false }
            skipWhitespace()
        }
    }

    private mutating func skipArray(depth: Int) -> Bool {
        guard consume(ascii: "[") else { return false }
        skipWhitespace()
        if consume(ascii: "]") { return true }
        while true {
            guard skipValue(depth: depth) else { return false }
            skipWhitespace()
            if consume(ascii: "]") { return true }
            guard consume(ascii: ",") else { return false }
            skipWhitespace()
        }
    }

    private mutating func skipNumber() -> Bool {
        let start = index
        _ = consume(ascii: "-")
        if consume(ascii: "0") {
            if index < bytes.count, (48...57).contains(bytes[index]) { return false }
        } else {
            guard consumeDigit(in: 49...57) else { return false }
            while consumeDigit(in: 48...57) {}
        }
        if consume(ascii: ".") {
            guard consumeDigit(in: 48...57) else { return false }
            while consumeDigit(in: 48...57) {}
        }
        if consume(ascii: "e") || consume(ascii: "E") {
            _ = consume(ascii: "+") || consume(ascii: "-")
            guard consumeDigit(in: 48...57) else { return false }
            while consumeDigit(in: 48...57) {}
        }
        return index > start
    }

    private mutating func consumeDigit(in range: ClosedRange<UInt8>) -> Bool {
        guard index < bytes.count, range.contains(bytes[index]) else { return false }
        index += 1
        return true
    }

    private mutating func consume(ascii: Character) -> Bool {
        guard let value = ascii.asciiValue, index < bytes.count, bytes[index] == value else {
            return false
        }
        index += 1
        return true
    }

    private mutating func consume(literal: StaticString) -> Bool {
        let literalBytes = literal.withUTF8Buffer { Array($0) }
        guard index + literalBytes.count <= bytes.count else { return false }
        guard bytes[index..<(index + literalBytes.count)].elementsEqual(literalBytes) else {
            return false
        }
        index += literalBytes.count
        return true
    }

    private mutating func skipWhitespace() {
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
            index += 1
        }
    }

    private static func erase(_ bytes: inout ContiguousArray<UInt8>) {
        bytes.withUnsafeMutableBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress, !buffer.isEmpty else { return }
            _ = memset_s(baseAddress, buffer.count, 0, buffer.count)
        }
        bytes.removeAll(keepingCapacity: false)
    }
}
