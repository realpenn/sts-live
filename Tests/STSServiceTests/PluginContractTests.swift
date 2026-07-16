import Foundation
import STSProtocol
import STSService
import Testing

@Suite("PluginContractTests", .serialized)
struct PluginContractTests {
    @Test func sharedScenarioProducesReadyCoverageForOpenAndSeek() throws {
        let scenario = try loadScenario()
        let behavior = FakeSidecarBehavior(scenario: scenario)
        let open = ClientMessage.sessionOpen(.init(
            filePath: "/tmp/episode.mkv",
            trackID: 2,
            mediaTime: scenario.initialMediaTime,
            targetLanguage: .simplifiedChinese,
            generationID: scenario.initialGenerationID
        ))

        let expectedOpen: [ServerMessage] = [
            .sessionState(.init(
                state: .prebuffering,
                bufferSeconds: 0,
                degradationReason: nil
            )),
            .sessionReady(.init(
                playableStart: scenario.initialMediaTime,
                coverageEnd: scenario.initialMediaTime + scenario.targetBufferSeconds,
                generationID: scenario.initialGenerationID
            )),
        ]
        #expect(behavior.responses(to: open) == expectedOpen)
        let seek = ClientMessage.transportSeek(.init(
            mediaTime: scenario.seekMediaTime,
            generationID: scenario.seekGenerationID
        ))
        let expectedSeek: [ServerMessage] = [
            .sessionState(.init(
                state: .relocating,
                bufferSeconds: 0,
                degradationReason: nil
            )),
            .sessionReady(.init(
                playableStart: scenario.seekMediaTime,
                coverageEnd: scenario.seekMediaTime + scenario.targetBufferSeconds,
                generationID: scenario.seekGenerationID
            )),
        ]
        #expect(behavior.responses(to: seek) == expectedSeek)
    }

    @Test(.timeLimit(.minutes(1)))
    func fakeSidecarExecutableServesTheSharedHTTPContract() async throws {
        let scenario = try loadScenario()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "sts-fake-sidecar-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rendezvousURL = directory.appending(path: "sidecar.json")
        let process = Process()
        process.executableURL = try fakeSidecarExecutableURL()
        process.arguments = [
            "--rendezvous", rendezvousURL.path,
            "--scenario", scenarioURL().path,
        ]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        defer { if process.isRunning { process.terminate() } }

        try process.run()
        let rendezvous = try await waitForRendezvous(at: rendezvousURL)
        let client = try await ContractHTTPClient.open(rendezvous)
        try await client.send(.sessionOpen(.init(
            filePath: "/tmp/episode.mkv",
            trackID: 2,
            mediaTime: scenario.initialMediaTime,
            targetLanguage: .simplifiedChinese,
            generationID: scenario.initialGenerationID
        )))
        #expect(try await client.receive(count: 2) == [
            .sessionState(.init(
                state: .prebuffering,
                bufferSeconds: 0,
                degradationReason: nil
            )),
            .sessionReady(.init(
                playableStart: scenario.initialMediaTime,
                coverageEnd: scenario.initialMediaTime + scenario.targetBufferSeconds,
                generationID: scenario.initialGenerationID
            )),
        ])

        try await client.send(.transportSeek(.init(
            mediaTime: scenario.seekMediaTime,
            generationID: scenario.seekGenerationID
        )))
        #expect(try await client.receive(count: 2) == [
            .sessionState(.init(
                state: .relocating,
                bufferSeconds: 0,
                degradationReason: nil
            )),
            .sessionReady(.init(
                playableStart: scenario.seekMediaTime,
                coverageEnd: scenario.seekMediaTime + scenario.targetBufferSeconds,
                generationID: scenario.seekGenerationID
            )),
        ])

        try await client.send(.serviceShutdown)
        #expect(await waitForExit(process))
        #expect(process.terminationStatus == EXIT_SUCCESS)
        #expect(!FileManager.default.fileExists(atPath: rendezvousURL.path))
    }

    private func loadScenario() throws -> FakeSidecarScenario {
        try JSONDecoder.sts.decode(
            FakeSidecarScenario.self,
            from: Data(contentsOf: scenarioURL())
        )
    }

    private func scenarioURL() -> URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: "Fixtures/protocol/plugin-contract.json")
    }

    private func fakeSidecarExecutableURL() throws -> URL {
        let executable = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        ).appending(path: ".build/debug/sts-fake-sidecar")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ContractTestError.executableNotFound
        }
        return executable
    }

    private func waitForRendezvous(at url: URL) async throws -> Rendezvous {
        for _ in 0..<200 {
            if let rendezvous = try? await RendezvousStore().read(from: url) {
                return rendezvous
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw ContractTestError.rendezvousTimedOut
    }

    private func waitForExit(_ process: Process) async -> Bool {
        for _ in 0..<200 {
            if !process.isRunning { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return !process.isRunning
    }
}

private actor ContractHTTPClient {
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

    static func open(_ rendezvous: Rendezvous) async throws -> ContractHTTPClient {
        let endpoint = LoopbackEndpoint(host: "127.0.0.1", port: Int(rendezvous.port))
        let response = try await request(
            endpoint: endpoint,
            token: rendezvous.sessionToken,
            method: "POST",
            path: "/v1/client/open"
        )
        guard response.status == 201 else { throw ContractTestError.unexpectedStatus }
        let payload = try JSONDecoder().decode(ContractOpenResponse.self, from: response.body)
        guard let id = LoopbackConnectionID(headerValue: payload.clientID) else {
            throw ContractTestError.invalidClientID
        }
        return ContractHTTPClient(
            endpoint: endpoint,
            token: rendezvous.sessionToken,
            id: id,
            cursor: payload.nextSequence
        )
    }

    func send(_ message: ClientMessage) async throws {
        let response = try await Self.request(
            endpoint: endpoint,
            token: token,
            method: "POST",
            path: "/v1/message",
            clientID: id,
            body: JSONEncoder.sts.encode(message)
        )
        guard response.status == 202 else { throw ContractTestError.unexpectedStatus }
    }

    func receive(count: Int) async throws -> [ServerMessage] {
        var result: [ServerMessage] = []
        while result.count < count {
            let response = try await Self.request(
                endpoint: endpoint,
                token: token,
                method: "GET",
                path: "/v1/events",
                clientID: id,
                cursor: cursor
            )
            guard response.status == 200 else { throw ContractTestError.unexpectedStatus }
            let batch = try JSONDecoder.sts.decode(HTTPEventBatch.self, from: response.body)
            for event in batch.events where event.sequence > cursor {
                result.append(event.message)
                cursor = event.sequence
            }
        }
        return result
    }

    private static func request(
        endpoint: LoopbackEndpoint,
        token: String,
        method: String,
        path: String,
        clientID: LoopbackConnectionID? = nil,
        cursor: UInt64? = nil,
        body: Data? = nil
    ) async throws -> ContractHTTPResponse {
        guard let url = URL(string: "http://\(endpoint.host):\(endpoint.port)\(path)") else {
            throw ContractTestError.invalidURL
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
            throw ContractTestError.nonHTTPResponse
        }
        return ContractHTTPResponse(status: response.statusCode, body: data)
    }
}

private struct ContractOpenResponse: Decodable {
    let clientID: String
    let nextSequence: UInt64

    private enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case nextSequence = "next_sequence"
    }
}

private struct ContractHTTPResponse: Sendable {
    let status: Int
    let body: Data
}

private enum ContractTestError: Error {
    case executableNotFound
    case rendezvousTimedOut
    case unexpectedStatus
    case invalidClientID
    case invalidURL
    case nonHTTPResponse
}
