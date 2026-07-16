import Darwin
import Foundation
import STSProtocol

public actor RendezvousStore {
    public init() {}

    public func write(_ rendezvous: Rendezvous, to url: URL) throws {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let temporary = url.appendingPathExtension("tmp")

        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        if fileManager.fileExists(atPath: temporary.path) {
            try fileManager.removeItem(at: temporary)
        }
        defer { try? fileManager.removeItem(at: temporary) }

        let data = try JSONEncoder.sts.encode(rendezvous)
        try data.write(to: temporary, options: .atomic)
        try fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporary.path
        )

        guard Darwin.rename(temporary.path, url.path) == 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }
    }

    public func read(from url: URL) throws -> Rendezvous {
        let data = try Data(contentsOf: url)
        return try JSONDecoder.sts.decode(Rendezvous.self, from: data)
    }
}
