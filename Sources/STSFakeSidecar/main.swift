import Foundation
import STSProtocol
import STSService

@main
enum STSFakeSidecarMain {
    static func main() async {
        do {
            try await run(arguments: Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("sts-fake-sidecar failed\n".utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }

    private static func run(arguments: [String]) async throws {
        guard
            arguments.count == 4,
            arguments[0] == "--rendezvous",
            arguments[2] == "--scenario"
        else {
            throw FakeSidecarCommandError.invalidArguments
        }

        let rendezvousURL = URL(fileURLWithPath: arguments[1])
        let scenarioURL = URL(fileURLWithPath: arguments[3])
        let scenario = try JSONDecoder.sts.decode(
            FakeSidecarScenario.self,
            from: Data(contentsOf: scenarioURL)
        )
        let behavior = FakeSidecarBehavior(scenario: scenario)
        let token = makeSessionToken()
        let server = LoopbackServer(sessionToken: token)
        let store = RendezvousStore()
        let lock = try await store.acquireExclusiveLock(for: rendezvousURL)
        var published: Rendezvous?

        do {
            let endpoint = try await server.start()
            guard let port = UInt16(exactly: endpoint.port) else {
                throw FakeSidecarCommandError.invalidPort
            }
            let rendezvous = Rendezvous(
                port: port,
                processID: Int32(ProcessInfo.processInfo.processIdentifier),
                sessionToken: token
            )
            try await store.write(rendezvous, to: rendezvousURL)
            published = rendezvous
            var owner: LoopbackConnectionID?

            eventLoop: for await event in server.events {
                switch event {
                case .connected:
                    break

                case let .disconnected(id):
                    if owner == id { owner = nil }

                case let .message(id, message):
                    switch message {
                    case .sessionOpen:
                        if let owner, owner != id {
                            try? await server.send(
                                .sessionError(.init(
                                    code: .sessionInUse,
                                    retryable: false,
                                    userMessage: "Another player session is already active."
                                )),
                                to: id
                            )
                            continue
                        }
                        owner = id
                        for response in behavior.responses(to: message) {
                            try await server.send(response, to: id)
                        }

                    case .transportSeek:
                        guard owner == id else { continue }
                        for response in behavior.responses(to: message) {
                            try await server.send(response, to: id)
                        }

                    case .serviceShutdown:
                        if owner == nil || owner == id { break eventLoop }

                    default:
                        break
                    }
                }
            }

            try await server.stop()
            if let published {
                _ = try await store.remove(ifMatching: published, from: rendezvousURL)
            }
            lock.release()
        } catch {
            try? await server.stop()
            if let published {
                _ = try? await store.remove(ifMatching: published, from: rendezvousURL)
            }
            lock.release()
            throw error
        }
    }

    private static func makeSessionToken() -> String {
        (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }
}

private enum FakeSidecarCommandError: Error {
    case invalidArguments
    case invalidPort
}
