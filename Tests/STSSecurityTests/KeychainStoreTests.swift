import Foundation
import Security
@testable import STSSecurity
import Testing

@Suite("KeychainStoreTests")
struct KeychainStoreTests {
    @Test func usesGenericPasswordServiceAndAccount() {
        let query = SystemKeychainBackend.baseQuery(
            service: KeychainStore.defaultService,
            account: KeychainStore.defaultAccount
        )

        #expect((query[kSecClass] as! String) == (kSecClassGenericPassword as String))
        #expect(query[kSecAttrService] as? String == "sts-live.gemini")
        #expect(query[kSecAttrAccount] as? String == "api-key")
        #expect(query[kSecAttrSynchronizable] as? Bool == false)
    }

    @Test func savesLoadsUpdatesAndDeletesAPIKey() throws {
        let backend = InMemoryKeychainBackend()
        let store = KeychainStore(backend: backend)

        try store.save(Secret("first-api-key"))
        let loadedFirst = try store.load()
        let first = try #require(loadedFirst)
        #expect(readTestSecret(first) == "first-api-key")

        try store.save(Secret("replacement-api-key"))
        let loadedReplacement = try store.load()
        let replacement = try #require(loadedReplacement)
        #expect(readTestSecret(replacement) == "replacement-api-key")

        try store.delete()
        #expect(try store.load() == nil)
        #expect(backend.lastAddress == .init(service: "sts-live.gemini", account: "api-key"))
    }

    @Test func secretDescriptionsNeverRevealBytesAndEraseClearsStorage() {
        let secret = Secret("literal-secret")

        #expect(String(describing: secret) == "[REDACTED]")
        #expect(String(reflecting: secret) == "[REDACTED]")
        #expect(readTestSecret(secret) == "literal-secret")

        secret.erase()

        #expect(secret.isEmpty)
        #expect(readTestSecret(secret).isEmpty)
    }
}

private func readTestSecret(_ secret: Secret) -> String {
    var result = ""
    secret.withUTF8String { result = $0 }
    return result
}

private final class InMemoryKeychainBackend: KeychainBackend, @unchecked Sendable {
    struct Address: Equatable {
        let service: String
        let account: String
    }

    private let lock = NSLock()
    private var values: [Address: Data] = [:]
    private(set) var lastAddress: Address?

    func read(service: String, account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let address = Address(service: service, account: account)
        lastAddress = address
        return values[address]
    }

    func write(_ data: Data, service: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let address = Address(service: service, account: account)
        lastAddress = address
        values[address] = data
    }

    func delete(service: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let address = Address(service: service, account: account)
        lastAddress = address
        values.removeValue(forKey: address)
    }
}

extension InMemoryKeychainBackend.Address: Hashable {}
