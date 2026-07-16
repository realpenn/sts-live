import Foundation
import STSProtocol
import STSService
import Testing

@Suite("LoopbackHTTPTests", .serialized)
struct LoopbackHTTPTests {
    @Test func serverBindsLoopbackAndRequiresAuthorizationOnEveryRoute() async throws {
        let server = LoopbackServer(sessionToken: "local-secret")

        do {
            let endpoint = try await server.start()
            #expect(endpoint.host == "127.0.0.1")
            #expect(endpoint.port > 0)

            let unauthorized = try await request(endpoint, method: "GET", path: "/v1/health")
            #expect(unauthorized.status == 401)
            #expect(unauthorized.body.isEmpty)

            let authorized = try await request(
                endpoint,
                method: "GET",
                path: "/v1/health",
                token: "local-secret"
            )
            #expect(authorized.status == 200)
            #expect(try JSONDecoder().decode(HealthResponse.self, from: authorized.body).status == "ok")
            try await server.stop()
        } catch {
            try? await server.stop()
            throw error
        }
    }

    @Test func authenticatedHTTPRoutesAreConnectionAwareAndBidirectional() async throws {
        let server = LoopbackServer(sessionToken: "local-secret")

        do {
            let endpoint = try await server.start()
            var events = server.events.makeAsyncIterator()
            let client = try await openClient(endpoint, token: "local-secret")
            let connected = try #require(await events.next())
            #expect(connected == .connected(client.id))

            let expected = ClientMessage.playerTime(.init(
                timePosition: 12.5,
                eventSequence: 41,
                generationID: 7
            ))
            let sent = try await request(
                endpoint,
                method: "POST",
                path: "/v1/message",
                token: "local-secret",
                clientID: client.id,
                body: JSONEncoder.sts.encode(expected)
            )
            #expect(sent.status == 202)
            #expect(sent.body.isEmpty)
            #expect(await events.next() == .message(connectionID: client.id, message: expected))

            let reply = ServerMessage.sessionReady(.init(
                playableStart: 12.5,
                coverageEnd: 20.5,
                generationID: 7
            ))
            try await server.send(reply, to: client.id)
            let polled = try await request(
                endpoint,
                method: "GET",
                path: "/v1/events",
                token: "local-secret",
                clientID: client.id,
                cursor: 0
            )
            #expect(polled.status == 200)
            let batch = try JSONDecoder.sts.decode(HTTPEventBatch.self, from: polled.body)
            #expect(batch == HTTPEventBatch(
                events: [HTTPEvent(sequence: 1, message: reply)],
                nextSequence: 1
            ))

            let closed = try await request(
                endpoint,
                method: "POST",
                path: "/v1/client/close",
                token: "local-secret",
                clientID: client.id
            )
            #expect(closed.status == 204)
            #expect(await events.next() == .disconnected(client.id))
            try await server.stop()
        } catch {
            try? await server.stop()
            throw error
        }
    }

    @Test func routesReturnStableClientAndPayloadErrors() async throws {
        let server = LoopbackServer(sessionToken: "local-secret")

        do {
            let endpoint = try await server.start()
            let unknown = LoopbackConnectionID()

            #expect(try await request(
                endpoint,
                method: "GET",
                path: "/missing",
                token: "local-secret"
            ).status == 404)
            #expect(try await request(
                endpoint,
                method: "POST",
                path: "/v1/message",
                token: "local-secret",
                body: Data("{}".utf8)
            ).status == 400)
            #expect(try await request(
                endpoint,
                method: "POST",
                path: "/v1/message",
                token: "local-secret",
                clientID: unknown,
                body: Data("{}".utf8)
            ).status == 404)

            let client = try await openClient(endpoint, token: "local-secret")
            #expect(try await request(
                endpoint,
                method: "POST",
                path: "/v1/message",
                token: "local-secret",
                clientID: client.id,
                body: Data("not-json".utf8)
            ).status == 400)
            #expect(try await request(
                endpoint,
                method: "GET",
                path: "/v1/events",
                token: "local-secret",
                clientID: client.id,
                cursor: 1
            ).status == 410)
            #expect(try await request(
                endpoint,
                method: "GET",
                path: "/v1/events",
                token: "local-secret",
                clientID: client.id,
                cursor: 0
            ).status == 410)
            try await server.stop()
        } catch {
            try? await server.stop()
            throw error
        }
    }

    @Test func duplicateLongPollReturnsConflictAndClosesTheLease() async throws {
        let server = LoopbackServer(
            sessionToken: "local-secret",
            pollTimeout: .seconds(30)
        )

        do {
            let endpoint = try await server.start()
            var events = server.events.makeAsyncIterator()
            let client = try await openClient(endpoint, token: "local-secret")
            #expect(await events.next() == .connected(client.id))
            let first = Task {
                try await request(
                    endpoint,
                    method: "GET",
                    path: "/v1/events",
                    token: "local-secret",
                    clientID: client.id,
                    cursor: 0
                )
            }
            try await Task.sleep(for: .milliseconds(25))

            let duplicate = try await request(
                endpoint,
                method: "GET",
                path: "/v1/events",
                token: "local-secret",
                clientID: client.id,
                cursor: 0
            )
            #expect(duplicate.status == 409)
            #expect(try await first.value.status == 409)
            #expect(await events.next() == .disconnected(client.id))
            #expect(try await request(
                endpoint,
                method: "GET",
                path: "/v1/events",
                token: "local-secret",
                clientID: client.id,
                cursor: 0
            ).status == 409)
            try await server.stop()
            #expect(await events.next() == nil)
        } catch {
            try? await server.stop()
            throw error
        }
    }

    @Test func oversizedBodyAndQueueOverflowReturnProtocolStatuses() async throws {
        let server = LoopbackServer(
            sessionToken: "local-secret",
            maxRequestBodyBytes: 32,
            maxQueueDepth: 1
        )

        do {
            let endpoint = try await server.start()
            var events = server.events.makeAsyncIterator()
            let client = try await openClient(endpoint, token: "local-secret")
            #expect(await events.next() == .connected(client.id))
            let oversized = try await request(
                endpoint,
                method: "POST",
                path: "/v1/message",
                token: "local-secret",
                clientID: client.id,
                body: Data(repeating: 0x61, count: 33)
            )
            #expect(oversized.status == 400)

            let message = ServerMessage.sessionState(.init(
                state: .prebuffering,
                bufferSeconds: 0,
                degradationReason: nil
            ))
            try await server.send(message, to: client.id)
            await #expect(throws: HTTPClientRegistryError.queueOverflow) {
                try await server.send(message, to: client.id)
            }
            #expect(await events.next() == .disconnected(client.id))
            #expect(try await request(
                endpoint,
                method: "GET",
                path: "/v1/events",
                token: "local-secret",
                clientID: client.id,
                cursor: 0
            ).status == 410)
            try await server.stop()
        } catch {
            try? await server.stop()
            throw error
        }
    }

    @Test func inactiveClientLeaseExpiresButHealthDoesNotRenewIt() async throws {
        let server = LoopbackServer(
            sessionToken: "local-secret",
            leaseTimeout: .milliseconds(75),
            leaseSweepInterval: .milliseconds(10)
        )

        do {
            let endpoint = try await server.start()
            var events = server.events.makeAsyncIterator()
            let client = try await openClient(endpoint, token: "local-secret")
            #expect(await events.next() == .connected(client.id))

            for _ in 0..<3 {
                try await Task.sleep(for: .milliseconds(30))
                #expect(try await request(
                    endpoint,
                    method: "GET",
                    path: "/v1/health",
                    token: "local-secret"
                ).status == 200)
            }

            #expect(await events.next() == .disconnected(client.id))
            #expect(try await request(
                endpoint,
                method: "POST",
                path: "/v1/client/close",
                token: "local-secret",
                clientID: client.id
            ).status == 404)
            try await server.stop()
        } catch {
            try? await server.stop()
            throw error
        }
    }
}

private struct HealthResponse: Decodable {
    let status: String
}

private struct OpenResponse: Decodable {
    let clientID: String
    let nextSequence: UInt64

    private enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case nextSequence = "next_sequence"
    }
}

private struct HTTPResponse: Sendable {
    let status: Int
    let body: Data
}

private func openClient(
    _ endpoint: LoopbackEndpoint,
    token: String
) async throws -> HTTPOpenClient {
    let response = try await request(
        endpoint,
        method: "POST",
        path: "/v1/client/open",
        token: token
    )
    guard response.status == 201 else {
        throw HTTPTestError.unexpectedStatus(response.status)
    }
    let payload = try JSONDecoder().decode(OpenResponse.self, from: response.body)
    guard let id = LoopbackConnectionID(headerValue: payload.clientID) else {
        throw HTTPTestError.invalidClientID
    }
    return HTTPOpenClient(id: id, nextSequence: payload.nextSequence)
}

private func request(
    _ endpoint: LoopbackEndpoint,
    method: String,
    path: String,
    token: String? = nil,
    clientID: LoopbackConnectionID? = nil,
    cursor: UInt64? = nil,
    body: Data? = nil
) async throws -> HTTPResponse {
    let url = try #require(URL(string: "http://\(endpoint.host):\(endpoint.port)\(path)"))
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.httpBody = body
    if let token {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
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
    let http = try #require(response as? HTTPURLResponse)
    return HTTPResponse(status: http.statusCode, body: data)
}

private enum HTTPTestError: Error {
    case unexpectedStatus(Int)
    case invalidClientID
}
