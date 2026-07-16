import Foundation
import NIOCore
import NIOHTTP1
import STSProtocol

final class HTTPControlHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private struct RequestState {
        let head: HTTPRequestHead
        var body: ByteBuffer
        var isOversized: Bool
    }

    private struct Response: Sendable {
        let status: HTTPResponseStatus
        let body: Data
        let event: LoopbackEvent?

        init(
            status: HTTPResponseStatus,
            body: Data = Data(),
            event: LoopbackEvent? = nil
        ) {
            self.status = status
            self.body = body
            self.event = event
        }
    }

    private let sessionToken: String
    private let registry: HTTPClientRegistry
    private let eventEmitter: LoopbackEventEmitter
    private let maxRequestBodyBytes: Int
    private var request: RequestState?
    private var isProcessing = false

    init(
        sessionToken: String,
        registry: HTTPClientRegistry,
        eventEmitter: LoopbackEventEmitter,
        maxRequestBodyBytes: Int
    ) {
        self.sessionToken = sessionToken
        self.registry = registry
        self.eventEmitter = eventEmitter
        self.maxRequestBodyBytes = maxRequestBodyBytes
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            guard !isProcessing, request == nil else {
                write(Response(status: .conflict), keepAlive: false, to: context.channel)
                return
            }
            let declaredLength = head.headers.first(name: "Content-Length").flatMap(Int.init)
            request = RequestState(
                head: head,
                body: context.channel.allocator.buffer(capacity: min(declaredLength ?? 0, maxRequestBodyBytes)),
                isOversized: declaredLength.map { $0 > maxRequestBodyBytes } ?? false
            )

        case var .body(buffer):
            guard var request else { return }
            if request.body.readableBytes + buffer.readableBytes > maxRequestBodyBytes {
                request.isOversized = true
            } else if !request.isOversized {
                request.body.writeBuffer(&buffer)
            }
            self.request = request

        case .end:
            guard let request else { return }
            self.request = nil
            isProcessing = true
            let channel = context.channel
            let keepAlive = request.head.isKeepAlive
            Task {
                let response = await route(request)
                channel.eventLoop.execute { [weak self] in
                    self?.isProcessing = false
                    self?.write(response, keepAlive: keepAlive, to: channel)
                }
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private func route(_ request: RequestState) async -> Response {
        guard LocalAuthorization.accepts(
            header: request.head.headers.first(name: "Authorization"),
            sessionToken: sessionToken
        ) else {
            return Response(status: .unauthorized)
        }
        guard !request.isOversized else {
            return Response(status: .badRequest)
        }

        switch (request.head.method, request.head.uri) {
        case (.GET, "/v1/health"):
            return jsonResponse(status: .ok, value: HealthPayload(status: "ok"))

        case (.POST, "/v1/client/open"):
            let client = await registry.openClient()
            return jsonResponse(
                status: .created,
                value: client,
                event: .connected(client.id)
            )

        case (.POST, "/v1/message"):
            guard
                contentTypeIsJSON(request.head.headers),
                let clientID = clientID(from: request.head.headers)
            else {
                return Response(status: .badRequest)
            }
            do {
                try await registry.recordActivity(for: clientID)
                let data = Data(request.body.readableBytesView)
                let message = try JSONDecoder.sts.decode(ClientMessage.self, from: data)
                return Response(
                    status: .accepted,
                    event: .message(connectionID: clientID, message: message)
                )
            } catch let error as HTTPClientRegistryError {
                return response(for: error)
            } catch {
                return Response(status: .badRequest)
            }

        case (.GET, "/v1/events"):
            guard
                let clientID = clientID(from: request.head.headers),
                let cursorHeader = request.head.headers.first(name: "X-STS-Event-Cursor"),
                let cursor = UInt64(cursorHeader)
            else {
                return Response(status: .badRequest)
            }
            do {
                let events = try await registry.events(for: clientID, after: cursor)
                return jsonResponse(status: .ok, value: events)
            } catch let error as HTTPClientRegistryError {
                if error == .duplicatePoll || error == .cursorInvalid || error == .queueOverflow {
                    return Response(
                        status: response(for: error).status,
                        event: .disconnected(clientID)
                    )
                }
                return response(for: error)
            } catch {
                return Response(status: .internalServerError)
            }

        case (.POST, "/v1/client/close"):
            guard let clientID = clientID(from: request.head.headers) else {
                return Response(status: .badRequest)
            }
            do {
                try await registry.closeClient(clientID)
                return Response(
                    status: .noContent,
                    event: .disconnected(clientID)
                )
            } catch let error as HTTPClientRegistryError {
                return response(for: error)
            } catch {
                return Response(status: .internalServerError)
            }

        default:
            return Response(status: .notFound)
        }
    }

    private func response(for error: HTTPClientRegistryError) -> Response {
        switch error {
        case .clientNotFound:
            return Response(status: .notFound)
        case .duplicatePoll:
            return Response(status: .conflict)
        case .cursorInvalid, .queueOverflow:
            return Response(status: .gone)
        case .stopped:
            return Response(status: .serviceUnavailable)
        }
    }

    private func jsonResponse<Value: Encodable>(
        status: HTTPResponseStatus,
        value: Value,
        event: LoopbackEvent? = nil
    ) -> Response {
        do {
            return Response(
                status: status,
                body: try JSONEncoder.sts.encode(value),
                event: event
            )
        } catch {
            return Response(status: .internalServerError)
        }
    }

    private func contentTypeIsJSON(_ headers: HTTPHeaders) -> Bool {
        headers.first(name: "Content-Type")?
            .lowercased()
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespaces) == "application/json"
    }

    private func clientID(from headers: HTTPHeaders) -> LoopbackConnectionID? {
        guard let value = headers.first(name: "X-STS-Client-ID") else { return nil }
        return LoopbackConnectionID(headerValue: value)
    }

    private func write(
        _ response: Response,
        keepAlive: Bool,
        to channel: any Channel
    ) {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: String(response.body.count))
        if !response.body.isEmpty {
            headers.add(name: "Content-Type", value: "application/json")
        }
        if !keepAlive {
            headers.add(name: "Connection", value: "close")
        }

        let head = HTTPResponseHead(
            version: .http1_1,
            status: response.status,
            headers: headers
        )
        channel.write(HTTPServerResponsePart.head(head), promise: nil)
        if !response.body.isEmpty {
            var buffer = channel.allocator.buffer(capacity: response.body.count)
            buffer.writeBytes(response.body)
            channel.write(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)
        }
        channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { [eventEmitter] result in
            if case .success = result, let event = response.event {
                eventEmitter.emit(event)
            }
            if !keepAlive { channel.close(promise: nil) }
        }
    }
}

private struct HealthPayload: Encodable {
    let status: String
}
