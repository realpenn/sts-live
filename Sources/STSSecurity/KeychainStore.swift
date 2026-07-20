import Foundation
import Security

public protocol KeychainBackend: Sendable {
    func read(service: String, account: String) throws -> Data?
    func write(_ data: Data, service: String, account: String) throws
    func delete(service: String, account: String) throws
}

public enum KeychainBackendError: Error, Equatable, CustomStringConvertible, Sendable {
    case invalidData
    case unexpectedStatus(operation: String, status: OSStatus)

    public var description: String {
        switch self {
        case .invalidData:
            "Keychain returned an invalid generic-password value"
        case let .unexpectedStatus(operation, status):
            "Keychain \(operation) failed with status \(status)"
        }
    }
}

public struct SystemKeychainBackend: KeychainBackend {
    public init() {}

    static func baseQuery(service: String, account: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: false,
        ]
    }

    public func read(service: String, account: String) throws -> Data? {
        var query = Self.baseQuery(service: service, account: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else {
                throw KeychainBackendError.invalidData
            }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainBackendError.unexpectedStatus(operation: "read", status: status)
        }
    }

    public func write(_ data: Data, service: String, account: String) throws {
        let query = Self.baseQuery(service: service, account: account)
        let attributes: [CFString: Any] = [kSecValueData: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)

        switch updateStatus {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var newItem = query
            newItem[kSecValueData] = data
            newItem[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            if addStatus == errSecDuplicateItem {
                let retryStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
                guard retryStatus == errSecSuccess else {
                    throw KeychainBackendError.unexpectedStatus(
                        operation: "write",
                        status: retryStatus
                    )
                }
            } else if addStatus != errSecSuccess {
                throw KeychainBackendError.unexpectedStatus(operation: "write", status: addStatus)
            }
        default:
            throw KeychainBackendError.unexpectedStatus(operation: "write", status: updateStatus)
        }
    }

    public func delete(service: String, account: String) throws {
        let status = SecItemDelete(Self.baseQuery(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainBackendError.unexpectedStatus(operation: "delete", status: status)
        }
    }
}

public enum KeychainStoreError: Error, Equatable, CustomStringConvertible, Sendable {
    case emptySecret

    public var description: String {
        switch self {
        case .emptySecret:
            "The API key cannot be empty"
        }
    }
}

public struct KeychainStore: Sendable {
    public static let defaultService = "sts-live.gemini"
    public static let defaultAccount = "api-key"

    private let service: String
    private let account: String
    private let backend: any KeychainBackend

    public init(
        service: String = Self.defaultService,
        account: String = Self.defaultAccount,
        backend: any KeychainBackend = SystemKeychainBackend()
    ) {
        self.service = service
        self.account = account
        self.backend = backend
    }

    public func load() throws -> Secret? {
        guard var data = try backend.read(service: service, account: account) else {
            return nil
        }
        defer { data.resetBytes(in: 0..<data.count) }
        return Secret(copying: data)
    }

    public func save(_ secret: Secret) throws {
        guard !secret.isEmpty else {
            throw KeychainStoreError.emptySecret
        }

        var data = secret.withUnsafeBytes { Data($0) }
        defer { data.resetBytes(in: 0..<data.count) }
        try backend.write(data, service: service, account: account)
    }

    public func delete() throws {
        try backend.delete(service: service, account: account)
    }
}
