import Foundation
import STSCore
import STSProtocol
import STSSecurity
import STSService

@main
enum STSLiveSidecarMain {
    static func main() async {
        do {
            try await run(arguments: Array(CommandLine.arguments.dropFirst()))
        } catch {
            let message = Redactor().redact("sts-live-sidecar: \(error)\n")
            FileHandle.standardError.write(Data(message.utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }

    private static func run(arguments: [String]) async throws {
        if arguments == ["--version"] {
            print(
                "sts-live-sidecar 0.1.0 "
                    + "protocol=\(STSProtocolVersion.current) "
                    + "core=\(STSCoreVersion.current)"
            )
            return
        }

        guard
            arguments.count == 2,
            arguments[0] == "--rendezvous"
        else {
            throw SidecarCommandError.invalidArguments
        }

        let rendezvousURL = URL(fileURLWithPath: arguments[1])
        let token = makeSessionToken()
        let server = LoopbackServer(sessionToken: token)
        let store = RendezvousStore()

        do {
            let endpoint = try await server.start()
            guard let port = UInt16(exactly: endpoint.port) else {
                throw SidecarCommandError.invalidPort(endpoint.port)
            }
            let rendezvous = Rendezvous(
                port: port,
                processID: Int32(ProcessInfo.processInfo.processIdentifier),
                sessionToken: token
            )
            try await store.write(rendezvous, to: rendezvousURL)

            var idleShutdown = makeIdleShutdownTask(for: server)
            for await message in server.messages {
                idleShutdown.cancel()
                if message == .serviceShutdown {
                    break
                }
                idleShutdown = makeIdleShutdownTask(for: server)
            }
            idleShutdown.cancel()
            try await server.stop()
            try? FileManager.default.removeItem(at: rendezvousURL)
        } catch {
            try? await server.stop()
            try? FileManager.default.removeItem(at: rendezvousURL)
            throw error
        }
    }

    private static func makeSessionToken() -> String {
        (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    private static func makeIdleShutdownTask(
        for server: LoopbackServer
    ) -> Task<Void, Never> {
        Task {
            do {
                try await Task.sleep(for: .seconds(60))
                try await server.stop()
            } catch {
                // Cancellation is the normal path when a client message refreshes the lease.
            }
        }
    }
}

private enum SidecarCommandError: Error, CustomStringConvertible {
    case invalidArguments
    case invalidPort(Int)

    var description: String {
        switch self {
        case .invalidArguments:
            return "expected --version or --rendezvous <path>"
        case let .invalidPort(port):
            return "bound port is outside UInt16 range: \(port)"
        }
    }
}
