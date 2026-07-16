import Darwin
import Foundation
import STSProtocol
import STSService
import Testing

@Suite("LoopbackServerTests", .serialized)
struct LoopbackServerTests {
    @Test func rendezvousIsPrivateAndAtomic() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "run/sidecar.json")
        let expected = Rendezvous(
            port: 54_321,
            processID: 9,
            sessionToken: "local-secret"
        )

        let previousMask = Darwin.umask(0)
        defer { Darwin.umask(previousMask) }
        try await RendezvousStore().write(expected, to: url)

        let directoryAttributes = try FileManager.default.attributesOfItem(
            atPath: url.deletingLastPathComponent().path
        )
        let directoryMode = directoryAttributes[.posixPermissions] as? NSNumber
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = attributes[.posixPermissions] as? NSNumber
        #expect(directoryMode?.intValue == 0o700)
        #expect(mode?.intValue == 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(
            at: url.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.contains(".tmp") }
        #expect(leftovers.isEmpty)
        #expect(try await RendezvousStore().read(from: url) == expected)
    }

    @Test func rendezvousLockIsExclusiveAndCleanupRequiresOwnership() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "run/sidecar.json")
        let store = RendezvousStore()
        let owner = Rendezvous(port: 1, processID: 10, sessionToken: "owner")
        let stranger = Rendezvous(port: 2, processID: 11, sessionToken: "stranger")

        let lock = try await store.acquireExclusiveLock(for: url)
        do {
            _ = try await store.acquireExclusiveLock(for: url)
            Issue.record("Expected the second sidecar lock to fail")
        } catch let error as RendezvousStoreError {
            #expect(error == .alreadyRunning)
        }

        try await store.write(owner, to: url)
        #expect(try await !store.remove(ifMatching: stranger, from: url))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try await store.remove(ifMatching: owner, from: url))
        #expect(!FileManager.default.fileExists(atPath: url.path))

        lock.release()
        let replacement = try await store.acquireExclusiveLock(for: url)
        replacement.release()
    }

    @Test func authorizationRequiresExactBearerToken() {
        #expect(LocalAuthorization.accepts(
            header: "Bearer local-secret",
            sessionToken: "local-secret"
        ))
        #expect(!LocalAuthorization.accepts(
            header: "Bearer wrong",
            sessionToken: "local-secret"
        ))
        #expect(!LocalAuthorization.accepts(
            header: "Token local-secret",
            sessionToken: "local-secret"
        ))
        #expect(!LocalAuthorization.accepts(header: nil, sessionToken: "local-secret"))
    }

    @Test(.timeLimit(.minutes(1)))
    func executableOwnsRendezvousServesHTTPSessionsAndCleansUp() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let rendezvousURL = directory.appending(path: "run/sidecar.json")
        let executableURL = try sidecarExecutableURL()
        let preSessionProcess = sidecarProcess(
            executableURL: executableURL,
            rendezvousURL: rendezvousURL
        )
        defer {
            if preSessionProcess.isRunning { preSessionProcess.terminate() }
        }

        try preSessionProcess.run()
        let rendezvous = try await waitForRendezvous(at: rendezvousURL)
        let preSessionClient = try await SidecarHTTPClient.open(rendezvous)
        try? await preSessionClient.send(.serviceShutdown)
        #expect(await waitForExit(preSessionProcess))
        #expect(preSessionProcess.terminationStatus == EXIT_SUCCESS)

        let primary = sidecarProcess(executableURL: executableURL, rendezvousURL: rendezvousURL)
        defer {
            if primary.isRunning { primary.terminate() }
        }
        try primary.run()
        let restartedRendezvous = try await waitForRendezvous(at: rendezvousURL)
        #expect(restartedRendezvous != rendezvous)

        let duplicate = sidecarProcess(
            executableURL: executableURL,
            rendezvousURL: rendezvousURL
        )
        try duplicate.run()
        #expect(await waitForExit(duplicate))
        #expect(duplicate.terminationStatus != EXIT_SUCCESS)
        #expect(primary.isRunning)
        #expect(try await RendezvousStore().read(from: rendezvousURL) == restartedRendezvous)

        let owner = try await SidecarHTTPClient.open(restartedRendezvous)
        let contender = try await SidecarHTTPClient.open(restartedRendezvous)

        try await owner.send(.sessionOpen(.init(
            filePath: "/tmp/movie.mkv",
            trackID: 1,
            mediaTime: 10,
            targetLanguage: .simplifiedChinese,
            generationID: 1
        )))
        #expect(try await owner.receive() == .sessionState(.init(
            state: .connecting,
            bufferSeconds: 0,
            degradationReason: nil
        )))

        try await contender.send(.sessionOpen(.init(
            filePath: "/tmp/second.mkv",
            trackID: 2,
            mediaTime: 20,
            targetLanguage: .simplifiedChinese,
            generationID: 1
        )))
        guard case let .sessionError(error) = try await contender.receive() else {
            Issue.record("Expected session_in_use from the second client")
            return
        }
        #expect(error.code == .sessionInUse)
        #expect(!error.retryable)

        try await contender.send(.serviceShutdown)
        try await Task.sleep(for: .milliseconds(100))
        #expect(primary.isRunning)
        try await contender.close()

        for index in 0..<3 {
            let transient = try await SidecarHTTPClient.open(restartedRendezvous)
            try await transient.send(.sessionOpen(.init(
                filePath: "/tmp/transient-\(index).mkv",
                trackID: index,
                mediaTime: 0,
                targetLanguage: .simplifiedChinese,
                generationID: UInt64(index + 2)
            )))
            try await transient.close()
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(primary.isRunning)

        try? await owner.send(.serviceShutdown)
        #expect(await waitForExit(primary))
        #expect(primary.terminationStatus == EXIT_SUCCESS)
        #expect(!FileManager.default.fileExists(atPath: rendezvousURL.path))
    }

    @Test func idleLeaseSignalsAfterSixtySecondsWithoutClients() {
        var lease = ClientLease(idleTimeout: .seconds(60), now: .zero)
        lease.clientConnected(at: .seconds(1))
        lease.clientDisconnected(at: .seconds(10))

        #expect(!lease.shouldShutDown(at: .seconds(69)))
        #expect(lease.shouldShutDown(at: .seconds(70)))
    }

    @Test func activeSessionPreventsIdleShutdownAfterClientDisconnects() {
        var lease = ClientLease(idleTimeout: .seconds(60), now: .zero)
        lease.clientConnected(at: .seconds(1))
        lease.sessionStarted(at: .seconds(2))
        lease.clientDisconnected(at: .seconds(10))

        #expect(!lease.shouldShutDown(at: .seconds(100)))
        lease.sessionEnded(at: .seconds(101))
        #expect(!lease.shouldShutDown(at: .seconds(160)))
        #expect(lease.shouldShutDown(at: .seconds(161)))
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "sts-live-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func sidecarExecutableURL() throws -> URL {
        let executable = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        ).appending(path: ".build/debug/sts-live-sidecar")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw SidecarIntegrationTestError.executableNotFound(executable.path)
        }
        return executable
    }

    private func sidecarProcess(executableURL: URL, rendezvousURL: URL) -> Process {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["--rendezvous", rendezvousURL.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        return process
    }

    private func waitForRendezvous(at url: URL) async throws -> Rendezvous {
        for _ in 0..<200 {
            if let rendezvous = try? await RendezvousStore().read(from: url) {
                return rendezvous
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SidecarIntegrationTestError.rendezvousTimedOut
    }

    private func waitForExit(_ process: Process) async -> Bool {
        for _ in 0..<200 {
            if !process.isRunning { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return !process.isRunning
    }
}

private actor SidecarHTTPClient {
    private let endpoint: LoopbackEndpoint
    private let token: String
    private let id: LoopbackConnectionID
    private var cursor: UInt64

    private init(
        endpoint: LoopbackEndpoint,
        token: String,
        id: LoopbackConnectionID,
        cursor: UInt64
    ) {
        self.endpoint = endpoint
        self.token = token
        self.id = id
        self.cursor = cursor
    }

    static func open(_ rendezvous: Rendezvous) async throws -> SidecarHTTPClient {
        let endpoint = LoopbackEndpoint(host: "127.0.0.1", port: Int(rendezvous.port))
        let response = try await sidecarRequest(
            endpoint: endpoint,
            token: rendezvous.sessionToken,
            method: "POST",
            path: "/v1/client/open"
        )
        guard response.status == 201 else {
            throw SidecarIntegrationTestError.unexpectedStatus(response.status)
        }
        let open = try JSONDecoder().decode(SidecarOpenResponse.self, from: response.body)
        guard let id = LoopbackConnectionID(headerValue: open.clientID) else {
            throw SidecarIntegrationTestError.invalidClientID
        }
        return SidecarHTTPClient(
            endpoint: endpoint,
            token: rendezvous.sessionToken,
            id: id,
            cursor: open.nextSequence
        )
    }

    func send(_ message: ClientMessage) async throws {
        let response = try await sidecarRequest(
            endpoint: endpoint,
            token: token,
            method: "POST",
            path: "/v1/message",
            clientID: id,
            body: JSONEncoder.sts.encode(message)
        )
        guard response.status == 202 else {
            throw SidecarIntegrationTestError.unexpectedStatus(response.status)
        }
    }

    func receive() async throws -> ServerMessage {
        let response = try await sidecarRequest(
            endpoint: endpoint,
            token: token,
            method: "GET",
            path: "/v1/events",
            clientID: id,
            cursor: cursor
        )
        guard response.status == 200 else {
            throw SidecarIntegrationTestError.unexpectedStatus(response.status)
        }
        let batch = try JSONDecoder.sts.decode(HTTPEventBatch.self, from: response.body)
        guard let event = batch.events.first else {
            throw SidecarIntegrationTestError.emptyEventBatch
        }
        cursor = event.sequence
        return event.message
    }

    func close() async throws {
        let response = try await sidecarRequest(
            endpoint: endpoint,
            token: token,
            method: "POST",
            path: "/v1/client/close",
            clientID: id
        )
        guard response.status == 204 else {
            throw SidecarIntegrationTestError.unexpectedStatus(response.status)
        }
    }
}

private struct SidecarOpenResponse: Decodable {
    let clientID: String
    let nextSequence: UInt64

    private enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case nextSequence = "next_sequence"
    }
}

private struct SidecarHTTPResponse: Sendable {
    let status: Int
    let body: Data
}

private func sidecarRequest(
    endpoint: LoopbackEndpoint,
    token: String,
    method: String,
    path: String,
    clientID: LoopbackConnectionID? = nil,
    cursor: UInt64? = nil,
    body: Data? = nil
) async throws -> SidecarHTTPResponse {
    guard let url = URL(string: "http://\(endpoint.host):\(endpoint.port)\(path)") else {
        throw SidecarIntegrationTestError.invalidURL
    }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpBody = body
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    if let clientID {
        request.setValue(clientID.headerValue, forHTTPHeaderField: "X-STS-Client-ID")
    }
    if let cursor {
        request.setValue(String(cursor), forHTTPHeaderField: "X-STS-Event-Cursor")
    }
    if body != nil {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let response = response as? HTTPURLResponse else {
        throw SidecarIntegrationTestError.nonHTTPResponse
    }
    return SidecarHTTPResponse(status: response.statusCode, body: data)
}

private enum SidecarIntegrationTestError: Error {
    case executableNotFound(String)
    case rendezvousTimedOut
    case unexpectedStatus(Int)
    case invalidClientID
    case emptyEventBatch
    case invalidURL
    case nonHTTPResponse
}
