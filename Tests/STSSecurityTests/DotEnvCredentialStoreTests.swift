import Darwin
import Foundation
@testable import STSSecurity
import Testing

@Suite("DotEnvCredentialStoreTests")
struct DotEnvCredentialStoreTests {
    @Test func savesLoadsUpdatesAndDeletesWithOwnerOnlyPermissions() throws {
        let fixture = try DotEnvFixture()
        defer { fixture.remove() }
        let store = DotEnvCredentialStore(fileURL: fixture.fileURL)
        let _: any CredentialStore = store

        try store.save(Secret("first-api-key"))
        #expect(try fixture.permissions() == 0o600)
        let first = try #require(try store.load())
        #expect(readTestSecret(first) == "first-api-key")

        try store.save(Secret("replacement-api-key"))
        let replacement = try #require(try store.load())
        #expect(readTestSecret(replacement) == "replacement-api-key")

        try store.delete()
        #expect(try store.load() == nil)
    }

    @Test func parsesOnlyOneLiteralGeminiAPIKey() throws {
        let fixture = try DotEnvFixture(contents: "# local only\n\nGEMINI_API_KEY=test-key\n")
        defer { fixture.remove() }
        let secret = try #require(try
            DotEnvCredentialStore(fileURL: fixture.fileURL).load()
        )
        #expect(readTestSecret(secret) == "test-key")
    }

    @Test(arguments: [
        "GEMINI_API_KEY=\n",
        "GEMINI_API_KEY=first\nGEMINI_API_KEY=second\n",
        "GEMINI_API_KEY=$(security find-generic-password -w)\n",
    ])
    func rejectsInvalidOrExecutableSyntax(_ contents: String) throws {
        let fixture = try DotEnvFixture(contents: contents)
        defer { fixture.remove() }
        #expect(throws: DotEnvCredentialStoreError.self) {
            try DotEnvCredentialStore(fileURL: fixture.fileURL).load()
        }
    }

    @Test func erasesExtractedCredentialWhenTrailingAssignmentIsInvalid() throws {
        var extracted = ContiguousArray<UInt8>()

        #expect(throws: DotEnvCredentialStoreError.self) {
            _ = try DotEnvCredentialStore.parse(
                Data("GEMINI_API_KEY=first-key\nINVALID=trailing\n".utf8),
                extractedValue: &extracted
            )
        }

        #expect(extracted.isEmpty)
    }

    @Test func rejectsWidePermissionsAndSymbolicLinks() throws {
        let fixture = try DotEnvFixture(contents: "GEMINI_API_KEY=test-key\n")
        defer { fixture.remove() }
        try fixture.chmod(0o644)
        #expect(throws: DotEnvCredentialStoreError.unsafePermissions(0o644)) {
            try DotEnvCredentialStore(fileURL: fixture.fileURL).load()
        }
        try fixture.replaceWithSymbolicLink()
        #expect(throws: DotEnvCredentialStoreError.symbolicLink) {
            try DotEnvCredentialStore(fileURL: fixture.fileURL).load()
        }
    }

    @Test func rejectsWideParentDirectoryPermissionsWhenLoading() throws {
        let fixture = try DotEnvFixture(contents: "GEMINI_API_KEY=parent-mode-key\n")
        defer { fixture.remove() }
        try fixture.chmodDirectory(0o755)

        #expect(throws: DotEnvCredentialStoreError.unsafePermissions(0o755)) {
            try DotEnvCredentialStore(fileURL: fixture.fileURL).load()
        }
    }

    @Test func safelyTightensWideParentDirectoryPermissionsWhenSaving() throws {
        let fixture = try DotEnvFixture()
        defer { fixture.remove() }
        try fixture.chmodDirectory(0o755)

        try DotEnvCredentialStore(fileURL: fixture.fileURL).save(Secret("parent-mode-key"))

        #expect(try fixture.directoryPermissions() == 0o700)
        #expect(try fixture.permissions() == 0o600)
    }

    @Test func rejectsParentDirectorySymbolicLinks() throws {
        let fixture = try DotEnvFixture()
        defer { fixture.remove() }
        try fixture.replaceDirectoryWithSymbolicLink()
        let store = DotEnvCredentialStore(fileURL: fixture.fileURL)
        let secret = Secret("symbolic-parent-key")
        defer { secret.erase() }

        #expect(throws: DotEnvCredentialStoreError.symbolicLink) {
            try store.load()
        }
        #expect(throws: DotEnvCredentialStoreError.symbolicLink) {
            try store.save(secret)
        }
    }

    @Test func rejectsParentDirectoriesOwnedByAnotherUserWhenAvailable() throws {
        guard getuid() != 0 else { return }
        let fileURL = URL(fileURLWithPath: "/.sts-live-owner-check-\(UUID().uuidString)")

        #expect(throws: DotEnvCredentialStoreError.wrongOwner) {
            try DotEnvCredentialStore(fileURL: fileURL).load()
        }
    }

    @Test func rejectsSecretsThatCannotRoundTripAsOneLiteralAssignment() throws {
        let fixture = try DotEnvFixture()
        defer { fixture.remove() }
        let store = DotEnvCredentialStore(fileURL: fixture.fileURL)
        let multilineSecret = Secret("first-line\nsecond-line")
        let commandSecret = Secret("$(credential-command)")
        defer {
            multilineSecret.erase()
            commandSecret.erase()
        }

        #expect(throws: DotEnvCredentialStoreError.invalidFormat) {
            try store.save(multilineSecret)
        }
        #expect(throws: DotEnvCredentialStoreError.invalidFormat) {
            try store.save(commandSecret)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.fileURL.path))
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

private final class DotEnvFixture {
    let directoryURL: URL
    let fileURL: URL

    init(contents: String? = nil) throws {
        directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DotEnvCredentialStoreTests-\(UUID().uuidString)", isDirectory: true)
        fileURL = directoryURL.appendingPathComponent(DotEnvCredentialStore.fileName)
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: false
        )
        try chmodDirectory(0o700)

        if let contents {
            try Data(contents.utf8).write(to: fileURL)
            try chmod(0o600)
        }
    }

    func permissions() throws -> UInt16 {
        var metadata = stat()
        guard lstat(fileURL.path, &metadata) == 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        return UInt16(metadata.st_mode & 0o777)
    }

    func directoryPermissions() throws -> UInt16 {
        var metadata = stat()
        guard lstat(directoryURL.path, &metadata) == 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        return UInt16(metadata.st_mode & 0o777)
    }

    func chmod(_ permissions: mode_t) throws {
        guard Darwin.chmod(fileURL.path, permissions) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func chmodDirectory(_ permissions: mode_t) throws {
        guard Darwin.chmod(directoryURL.path, permissions) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func replaceWithSymbolicLink() throws {
        let targetURL = directoryURL.appendingPathComponent("target.env")
        try Data("GEMINI_API_KEY=target\n".utf8).write(to: targetURL)
        guard Darwin.chmod(targetURL.path, 0o600) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.removeItem(at: fileURL)
        try FileManager.default.createSymbolicLink(
            at: fileURL,
            withDestinationURL: targetURL
        )
    }

    func replaceDirectoryWithSymbolicLink() throws {
        let targetURL = directoryURL
            .deletingLastPathComponent()
            .appendingPathComponent("DotEnvCredentialStoreTarget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: targetURL,
            withIntermediateDirectories: false
        )
        guard Darwin.chmod(targetURL.path, 0o700) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.removeItem(at: directoryURL)
        try FileManager.default.createSymbolicLink(
            at: directoryURL,
            withDestinationURL: targetURL
        )
        symbolicLinkTargetURL = targetURL
    }

    func remove() {
        try? FileManager.default.removeItem(at: directoryURL)
        if let symbolicLinkTargetURL {
            try? FileManager.default.removeItem(at: symbolicLinkTargetURL)
        }
    }

    private var symbolicLinkTargetURL: URL?
}
