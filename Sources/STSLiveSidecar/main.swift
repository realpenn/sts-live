import Foundation
import STSCore
import STSProtocol
import STSSecurity
import STSService

@main
enum STSLiveSidecarMain {
    typealias ConfigureAPIKey = @MainActor @Sendable (any CredentialStore) throws -> Bool

    static let configurationCancelledExitStatus: Int32 = 2

    static func main() async {
        do {
            let status = try await run(arguments: Array(CommandLine.arguments.dropFirst()))
            if status != EXIT_SUCCESS {
                Foundation.exit(status)
            }
        } catch {
            let message = Redactor().redact("sts-live-sidecar: \(error)\n")
            FileHandle.standardError.write(Data(message.utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }

    static func run(
        arguments: [String],
        configureAPIKey: ConfigureAPIKey = { credentials in
            try SecureKeyPrompt(credentials: credentials).promptAndSave()
        }
    ) async throws -> Int32 {
        if arguments == ["--version"] {
            print(
                "sts-live-sidecar 0.1.0 "
                    + "protocol=\(STSProtocolVersion.current) "
                    + "core=\(STSCoreVersion.current)"
            )
            return EXIT_SUCCESS
        }

        if arguments.count == 3,
           arguments[0] == "--configure-api-key",
           arguments[1] == "--data-root" {
            let dataRootURL = URL(fileURLWithPath: arguments[2]).standardizedFileURL
            let store = DotEnvCredentialStore(
                fileURL: dataRootURL.appendingPathComponent(DotEnvCredentialStore.fileName)
            )
            let saved = try await MainActor.run {
                try configureAPIKey(store)
            }
            return saved ? EXIT_SUCCESS : configurationCancelledExitStatus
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
        let dataRootURL = rendezvousURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dependencies = try DependencyContainer.live(dataRootURL: dataRootURL)
        let coordinator = dependencies.makeSessionCoordinator { message, connectionID in
            try? await server.send(message, to: connectionID)
        }
        await coordinator.start()
        let store = RendezvousStore()
        let lock = try await store.acquireExclusiveLock(for: rendezvousURL)
        var publishedRendezvous: Rendezvous?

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
            publishedRendezvous = rendezvous

            let lease = SidecarLeaseMonitor(now: SystemMonotonicClock().now)
            let idleShutdown = Task {
                while !Task.isCancelled {
                    if await lease.shouldShutDown() {
                        try? await server.stop()
                        return
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            var activeSessionOwner: LoopbackConnectionID?

            eventLoop: for await event in server.events {
                switch event {
                case .connected:
                    await lease.clientConnected()

                case let .disconnected(connectionID):
                    await lease.clientDisconnected()
                    await coordinator.disconnected(connectionID)
                    if activeSessionOwner == connectionID {
                        activeSessionOwner = nil
                        await lease.sessionEnded()
                    }

                case let .message(connectionID, message):
                    switch message {
                    case .serviceShutdown:
                        if activeSessionOwner == nil || activeSessionOwner == connectionID {
                            break eventLoop
                        }

                    case .sessionOpen:
                        if activeSessionOwner == nil {
                            activeSessionOwner = connectionID
                            await lease.sessionStarted()
                        }
                        await coordinator.handle(
                            connectionID: connectionID,
                            message: message
                        )

                    default:
                        await coordinator.handle(
                            connectionID: connectionID,
                            message: message
                        )
                    }
                }
            }

            idleShutdown.cancel()
            await coordinator.stop()
            try await server.stop()
            if let publishedRendezvous {
                _ = try await store.remove(ifMatching: publishedRendezvous, from: rendezvousURL)
            }
            lock.release()
        } catch {
            await coordinator.stop()
            try? await server.stop()
            if let publishedRendezvous {
                _ = try? await store.remove(
                    ifMatching: publishedRendezvous,
                    from: rendezvousURL
                )
            }
            lock.release()
            throw error
        }
        return EXIT_SUCCESS
    }

    private static func makeSessionToken() -> String {
        (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }
}

private actor SidecarLeaseMonitor {
    private let clock = SystemMonotonicClock()
    private var lease: ClientLease

    init(now: Duration) {
        lease = ClientLease(now: now)
    }

    func clientConnected() {
        lease.clientConnected(at: clock.now)
    }

    func clientDisconnected() {
        lease.clientDisconnected(at: clock.now)
    }

    func sessionStarted() {
        lease.sessionStarted(at: clock.now)
    }

    func sessionEnded() {
        lease.sessionEnded(at: clock.now)
    }

    func shouldShutDown() -> Bool {
        lease.shouldShutDown(at: clock.now)
    }
}

private enum SidecarCommandError: Error, CustomStringConvertible {
    case invalidArguments
    case invalidPort(Int)

    var description: String {
        switch self {
        case .invalidArguments:
            return "expected --version, --configure-api-key --data-root <path>, or --rendezvous <path>"
        case let .invalidPort(port):
            return "bound port is outside UInt16 range: \(port)"
        }
    }
}
