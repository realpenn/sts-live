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
            "Credential paths must not be symbolic links"
        case .notRegularFile:
            "Credential paths have an unexpected file type"
        case .wrongOwner:
            "Credential paths must be owned by the current user"
        case let .unsafePermissions(permissions):
            "A credential path has unsafe permissions: \(String(permissions, radix: 8))"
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
        guard let directoryDescriptor = try openParentDirectory(
            createIfMissing: false,
            allowPermissionTightening: false
        ) else {
            return nil
        }
        defer { _ = Darwin.close(directoryDescriptor) }

        guard let initialMetadata = try metadataIfPresent(in: directoryDescriptor) else {
            return nil
        }
        try validateFileMetadata(initialMetadata, requireOwnerOnlyPermissions: true)

        let descriptor = Darwin.openat(
            directoryDescriptor,
            fileURL.lastPathComponent,
            O_RDONLY | O_NOFOLLOW
        )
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
        try validateFileMetadata(openedMetadata, requireOwnerOnlyPermissions: true)

        var data = try readAll(from: descriptor)
        defer { data.resetBytes(in: 0..<data.count) }
        return try parse(data)
    }

    public func save(_ secret: Secret) throws {
        var secretData = try secret.withUnsafeBytes { bytes -> Data in
            guard !bytes.isEmpty else {
                throw DotEnvCredentialStoreError.emptySecret
            }
            guard bytes.allSatisfy(Self.isLiteralByte) else {
                throw DotEnvCredentialStoreError.invalidFormat
            }
            return Data(bytes)
        }
        defer { secretData.resetBytes(in: 0..<secretData.count) }

        guard let directoryDescriptor = try openParentDirectory(
            createIfMissing: true,
            allowPermissionTightening: true
        ) else {
            throw DotEnvCredentialStoreError.ioFailure(
                "Unable to create the credential directory"
            )
        }
        defer { _ = Darwin.close(directoryDescriptor) }

        if let existingMetadata = try metadataIfPresent(in: directoryDescriptor) {
            try validateFileMetadata(existingMetadata, requireOwnerOnlyPermissions: true)
        }

        var fileData = Data(Self.assignmentPrefix)
        fileData.append(secretData)
        fileData.append(0x0A)
        defer { fileData.resetBytes(in: 0..<fileData.count) }

        let temporaryName = (
            ".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp"
        )
        let descriptor = Darwin.openat(
            directoryDescriptor,
            temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            0o600
        )
        guard descriptor >= 0 else {
            throw posixFailure("create temporary file")
        }
        defer {
            _ = Darwin.close(descriptor)
            _ = Darwin.unlinkat(directoryDescriptor, temporaryName, 0)
        }

        guard fchmod(descriptor, 0o600) == 0 else {
            throw posixFailure("set permissions")
        }
        try writeAll(fileData, to: descriptor)
        guard fsync(descriptor) == 0 else {
            throw posixFailure("synchronize")
        }
        guard Darwin.renameat(
            directoryDescriptor,
            temporaryName,
            directoryDescriptor,
            fileURL.lastPathComponent
        ) == 0 else {
            throw posixFailure("replace")
        }
    }

    public func delete() throws {
        guard let directoryDescriptor = try openParentDirectory(
            createIfMissing: false,
            allowPermissionTightening: false
        ) else {
            return
        }
        defer { _ = Darwin.close(directoryDescriptor) }

        guard let metadata = try metadataIfPresent(in: directoryDescriptor) else {
            return
        }
        try validateFileMetadata(metadata, requireOwnerOnlyPermissions: false)
        guard Darwin.unlinkat(directoryDescriptor, fileURL.lastPathComponent, 0) == 0 else {
            if errno == ENOENT {
                return
            }
            throw posixFailure("delete")
        }
    }

    private func openParentDirectory(
        createIfMissing: Bool,
        allowPermissionTightening: Bool
    ) throws -> Int32? {
        let directoryURL = fileURL.deletingLastPathComponent()
        var metadata = stat()
        if lstat(directoryURL.path, &metadata) != 0 {
            if errno == ENOENT, !createIfMissing {
                return nil
            }
            if errno == ENOENT {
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
                guard lstat(directoryURL.path, &metadata) == 0 else {
                    throw posixFailure("inspect the credential directory")
                }
            } else {
                throw posixFailure("inspect the credential directory")
            }
        }

        try validateDirectoryMetadata(
            metadata,
            allowPermissionTightening: allowPermissionTightening
        )

        let descriptor = Darwin.open(
            directoryURL.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW
        )
        guard descriptor >= 0 else {
            if errno == ELOOP {
                throw DotEnvCredentialStoreError.symbolicLink
            }
            throw posixFailure("open the credential directory")
        }

        do {
            var openedMetadata = stat()
            guard fstat(descriptor, &openedMetadata) == 0 else {
                throw posixFailure("inspect the credential directory")
            }
            try validateDirectoryMetadata(
                openedMetadata,
                allowPermissionTightening: allowPermissionTightening
            )

            let permissions = UInt16(openedMetadata.st_mode & 0o777)
            if permissions != 0o700 {
                guard fchmod(descriptor, 0o700) == 0 else {
                    throw posixFailure("secure the credential directory")
                }
                guard fstat(descriptor, &openedMetadata) == 0 else {
                    throw posixFailure("verify the credential directory")
                }
                try validateDirectoryMetadata(
                    openedMetadata,
                    allowPermissionTightening: false
                )
            }
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }

        return descriptor
    }

    private func metadataIfPresent(in directoryDescriptor: Int32) throws -> stat? {
        var metadata = stat()
        guard fstatat(
            directoryDescriptor,
            fileURL.lastPathComponent,
            &metadata,
            AT_SYMLINK_NOFOLLOW
        ) == 0 else {
            if errno == ENOENT {
                return nil
            }
            throw posixFailure("inspect")
        }
        return metadata
    }

    private func validateFileMetadata(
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

    private func validateDirectoryMetadata(
        _ metadata: stat,
        allowPermissionTightening: Bool
    ) throws {
        let fileType = metadata.st_mode & S_IFMT
        guard fileType != S_IFLNK else {
            throw DotEnvCredentialStoreError.symbolicLink
        }
        guard fileType == S_IFDIR else {
            throw DotEnvCredentialStoreError.notRegularFile
        }
        guard metadata.st_uid == getuid() else {
            throw DotEnvCredentialStoreError.wrongOwner
        }

        let permissions = UInt16(metadata.st_mode & 0o777)
        guard permissions == 0o700 || allowPermissionTightening else {
            throw DotEnvCredentialStoreError.unsafePermissions(permissions)
        }
    }

    private func parse(_ data: Data) throws -> Secret {
        var extractedValue = ContiguousArray<UInt8>()
        return try Self.parse(data, extractedValue: &extractedValue)
    }

    static func parse(
        _ data: Data,
        extractedValue: inout ContiguousArray<UInt8>
    ) throws -> Secret {
        defer { erase(&extractedValue) }
        var foundValue = false
        var lineStart = data.startIndex

        while lineStart < data.endIndex {
            let lineEnd = data[lineStart...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[lineStart..<lineEnd]

            if !line.isEmpty, line.first != 0x23 {
                guard line.starts(with: Self.assignmentPrefix) else {
                    throw DotEnvCredentialStoreError.invalidFormat
                }
                guard !foundValue else {
                    throw DotEnvCredentialStoreError.invalidFormat
                }

                let valueBytes = line.dropFirst(Self.assignmentPrefix.count)
                guard !valueBytes.isEmpty, valueBytes.allSatisfy(Self.isLiteralByte) else {
                    throw DotEnvCredentialStoreError.invalidFormat
                }
                extractedValue = ContiguousArray(valueBytes)
                foundValue = true
            }

            lineStart = lineEnd == data.endIndex ? data.endIndex : data.index(after: lineEnd)
        }

        guard foundValue else {
            throw DotEnvCredentialStoreError.invalidFormat
        }
        return Secret(copying: extractedValue)
    }

    private static func erase(_ bytes: inout ContiguousArray<UInt8>) {
        bytes.withUnsafeMutableBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress, !buffer.isEmpty else { return }
            _ = memset_s(baseAddress, buffer.count, 0, buffer.count)
        }
        bytes.removeAll(keepingCapacity: false)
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
        return .ioFailure("Unable to \(operation) the credential path: \(message)")
    }
}
