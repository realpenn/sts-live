import Darwin
import Foundation

public protocol CredentialStore: Sendable {
    func load() throws -> Secret?
    func save(_ secret: Secret) throws
    func delete() throws
}

public enum DotEnvCredentialStoreError: Error, Equatable, CustomStringConvertible, Sendable {
    case emptySecret
    case invalidFormat
    case symbolicLink
    case notRegularFile
    case wrongOwner
    case unsafePermissions(UInt16)
    case ioFailure(String)

    public var description: String {
        switch self {
        case .emptySecret:
            "The API key cannot be empty"
        case .invalidFormat:
            "The .env file must contain exactly one literal GEMINI_API_KEY value"
        case .symbolicLink:
            "The .env file must not be a symbolic link"
        case .notRegularFile:
            "The .env path must be a regular file"
        case .wrongOwner:
            "The .env file must be owned by the current user"
        case let .unsafePermissions(permissions):
            "The .env file must use 0600 permissions, not \(String(permissions, radix: 8))"
        case let .ioFailure(message):
            message
        }
    }
}

public struct DotEnvCredentialStore: CredentialStore {
    public static let fileName = ".env"
    public static let variableName = "GEMINI_API_KEY"
    public let fileURL: URL

    private static let assignmentPrefix = Array("\(variableName)=".utf8)

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public func load() throws -> Secret? {
        guard let initialMetadata = try metadataIfPresent() else {
            return nil
        }
        try validate(initialMetadata, requireOwnerOnlyPermissions: true)

        let descriptor = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ELOOP {
                throw DotEnvCredentialStoreError.symbolicLink
            }
            throw posixFailure("open")
        }
        defer { _ = Darwin.close(descriptor) }

        var openedMetadata = stat()
        guard fstat(descriptor, &openedMetadata) == 0 else {
            throw posixFailure("inspect")
        }
        try validate(openedMetadata, requireOwnerOnlyPermissions: true)

        var data = try readAll(from: descriptor)
        defer { data.resetBytes(in: 0..<data.count) }
        return try parse(data)
    }

    public func save(_ secret: Secret) throws {
        guard !secret.isEmpty else {
            throw DotEnvCredentialStoreError.emptySecret
        }

        if let existingMetadata = try metadataIfPresent() {
            try validate(existingMetadata, requireOwnerOnlyPermissions: true)
        }

        let directoryURL = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        } catch {
            throw DotEnvCredentialStoreError.ioFailure(
                "Unable to create the credential directory: \(error.localizedDescription)"
            )
        }

        var secretData = secret.withUnsafeBytes { Data($0) }
        defer { secretData.resetBytes(in: 0..<secretData.count) }

        var fileData = Data(Self.assignmentPrefix)
        fileData.append(secretData)
        fileData.append(0x0A)
        defer { fileData.resetBytes(in: 0..<fileData.count) }

        let temporaryURL = directoryURL.appendingPathComponent(
            ".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp"
        )
        let descriptor = Darwin.open(
            temporaryURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            0o600
        )
        guard descriptor >= 0 else {
            throw posixFailure("create temporary file")
        }
        defer {
            _ = Darwin.close(descriptor)
            _ = Darwin.unlink(temporaryURL.path)
        }

        guard fchmod(descriptor, 0o600) == 0 else {
            throw posixFailure("set permissions")
        }
        try writeAll(fileData, to: descriptor)
        guard fsync(descriptor) == 0 else {
            throw posixFailure("synchronize")
        }
        guard Darwin.rename(temporaryURL.path, fileURL.path) == 0 else {
            throw posixFailure("replace")
        }
    }

    public func delete() throws {
        guard let metadata = try metadataIfPresent() else {
            return
        }
        try validate(metadata, requireOwnerOnlyPermissions: false)
        guard Darwin.unlink(fileURL.path) == 0 else {
            if errno == ENOENT {
                return
            }
            throw posixFailure("delete")
        }
    }

    private func metadataIfPresent() throws -> stat? {
        var metadata = stat()
        guard lstat(fileURL.path, &metadata) == 0 else {
            if errno == ENOENT {
                return nil
            }
            throw posixFailure("inspect")
        }
        return metadata
    }

    private func validate(
        _ metadata: stat,
        requireOwnerOnlyPermissions: Bool
    ) throws {
        let fileType = metadata.st_mode & S_IFMT
        guard fileType != S_IFLNK else {
            throw DotEnvCredentialStoreError.symbolicLink
        }
        guard fileType == S_IFREG else {
            throw DotEnvCredentialStoreError.notRegularFile
        }
        guard metadata.st_uid == getuid() else {
            throw DotEnvCredentialStoreError.wrongOwner
        }
        if requireOwnerOnlyPermissions {
            let permissions = UInt16(metadata.st_mode & 0o777)
            guard permissions == 0o600 else {
                throw DotEnvCredentialStoreError.unsafePermissions(permissions)
            }
        }
    }

    private func parse(_ data: Data) throws -> Secret {
        var value: ContiguousArray<UInt8>?
        var lineStart = data.startIndex

        while lineStart < data.endIndex {
            let lineEnd = data[lineStart...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[lineStart..<lineEnd]

            if !line.isEmpty, line.first != 0x23 {
                guard line.starts(with: Self.assignmentPrefix) else {
                    throw DotEnvCredentialStoreError.invalidFormat
                }
                guard value == nil else {
                    throw DotEnvCredentialStoreError.invalidFormat
                }

                let valueBytes = line.dropFirst(Self.assignmentPrefix.count)
                guard !valueBytes.isEmpty, valueBytes.allSatisfy(Self.isLiteralByte) else {
                    throw DotEnvCredentialStoreError.invalidFormat
                }
                value = ContiguousArray(valueBytes)
            }

            lineStart = lineEnd == data.endIndex ? data.endIndex : data.index(after: lineEnd)
        }

        guard let value else {
            throw DotEnvCredentialStoreError.invalidFormat
        }
        return Secret(copying: value)
    }

    private static func isLiteralByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F:
            true
        default:
            false
        }
    }

    private func readAll(from descriptor: Int32) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        defer {
            buffer.withUnsafeMutableBytes { bytes in
                guard let baseAddress = bytes.baseAddress else { return }
                _ = memset_s(baseAddress, bytes.count, 0, bytes.count)
            }
        }

        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count > 0 {
                result.append(buffer, count: count)
            } else if count == 0 {
                return result
            } else if errno != EINTR {
                throw posixFailure("read")
            }
        }
    }

    private func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(
                    descriptor,
                    bytes.baseAddress?.advanced(by: offset),
                    bytes.count - offset
                )
                if count > 0 {
                    offset += count
                } else if count < 0, errno != EINTR {
                    throw posixFailure("write")
                }
            }
        }
    }

    private func posixFailure(_ operation: String) -> DotEnvCredentialStoreError {
        let message = String(cString: strerror(errno))
        return .ioFailure("Unable to \(operation) the credential file: \(message)")
    }
}
