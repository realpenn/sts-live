import Darwin
import Foundation

/// Mutable secret storage whose bytes are explicitly zeroed when erased or released.
///
/// The value is intentionally neither `Codable` nor printable. Callers receive a
/// temporary UTF-8 view only inside a closure so plaintext does not become part of
/// ordinary diagnostics or request snapshots.
public final class Secret: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let lock = NSLock()
    private var storage: ContiguousArray<UInt8>

    public init(_ value: String) {
        storage = ContiguousArray(value.utf8)
    }

    init(copying data: Data) {
        storage = ContiguousArray(data)
    }

    init(copying bytes: ContiguousArray<UInt8>) {
        storage = bytes
    }

    deinit {
        erase()
    }

    public var description: String { "[REDACTED]" }
    public var debugDescription: String { "[REDACTED]" }

    public var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage.isEmpty
    }

    public func withUTF8String(_ body: (String) throws -> Void) rethrows {
        lock.lock()
        let value = String(decoding: storage, as: UTF8.self)
        lock.unlock()
        try body(value)
    }

    func withUnsafeBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try storage.withUnsafeBytes(body)
    }

    func copy() -> Secret {
        lock.lock()
        defer { lock.unlock() }
        return Secret(copying: storage)
    }

    public func erase() {
        lock.lock()
        defer { lock.unlock() }

        storage.withUnsafeMutableBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress, !buffer.isEmpty else { return }
            _ = memset_s(baseAddress, buffer.count, 0, buffer.count)
        }
        storage.removeAll(keepingCapacity: false)
    }
}
