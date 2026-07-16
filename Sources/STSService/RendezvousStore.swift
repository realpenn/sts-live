import Darwin
import Foundation
import STSProtocol

@_silgen_name("flock")
private func systemFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

public enum RendezvousStoreError: Error, Equatable, Sendable {
    case alreadyRunning
    case posix(Int32)
}

public final class RendezvousLock: @unchecked Sendable {
    private let stateLock = NSLock()
    private var fileDescriptor: Int32?

    fileprivate init(fileDescriptor: Int32) {
        self.fileDescriptor = fileDescriptor
    }

    public func release() {
        stateLock.lock()
        let descriptor = fileDescriptor
        fileDescriptor = nil
        stateLock.unlock()

        guard let descriptor else { return }
        _ = systemFlock(descriptor, LOCK_UN)
        _ = Darwin.close(descriptor)
    }

    deinit {
        release()
    }
}

public actor RendezvousStore {
    public init() {}

    public func acquireExclusiveLock(for url: URL) throws -> RendezvousLock {
        let directory = url.deletingLastPathComponent()
        try preparePrivateDirectory(directory)
        let lockURL = url.appendingPathExtension("lock")
        let descriptor = Darwin.open(
            lockURL.path,
            O_RDWR | O_CREAT | O_CLOEXEC,
            mode_t(0o600)
        )
        guard descriptor >= 0 else { throw posixError() }

        guard Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else {
            let error = posixError()
            _ = Darwin.close(descriptor)
            throw error
        }

        guard systemFlock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            _ = Darwin.close(descriptor)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw RendezvousStoreError.alreadyRunning
            }
            throw RendezvousStoreError.posix(code)
        }

        return RendezvousLock(fileDescriptor: descriptor)
    }

    public func write(_ rendezvous: Rendezvous, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try preparePrivateDirectory(directory)
        let temporary = directory.appending(
            path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp"
        )
        let data = try JSONEncoder.sts.encode(rendezvous)
        let descriptor = Darwin.open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
            mode_t(0o600)
        )
        guard descriptor >= 0 else { throw posixError() }

        var descriptorIsOpen = true
        defer {
            if descriptorIsOpen {
                _ = Darwin.close(descriptor)
            }
            _ = Darwin.unlink(temporary.path)
        }

        guard Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw posixError()
        }
        try writeAll(data, to: descriptor)
        guard Darwin.fsync(descriptor) == 0 else { throw posixError() }
        guard Darwin.close(descriptor) == 0 else { throw posixError() }
        descriptorIsOpen = false

        guard Darwin.rename(temporary.path, url.path) == 0 else {
            throw posixError()
        }
    }

    public func read(from url: URL) throws -> Rendezvous {
        let data = try Data(contentsOf: url)
        return try JSONDecoder.sts.decode(Rendezvous.self, from: data)
    }

    @discardableResult
    public func remove(ifMatching expected: Rendezvous, from url: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        guard try read(from: url) == expected else { return false }
        guard Darwin.unlink(url.path) == 0 else {
            if errno == ENOENT { return false }
            throw posixError()
        }
        return true
    }

    private func preparePrivateDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard Darwin.chmod(directory.path, mode_t(0o700)) == 0 else {
            throw posixError()
        }
    }

    private func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
                if count < 0 {
                    if errno == EINTR { continue }
                    throw posixError()
                }
                offset += count
            }
        }
    }

    private func posixError() -> RendezvousStoreError {
        .posix(errno)
    }
}
