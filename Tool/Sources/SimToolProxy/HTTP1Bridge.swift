import Foundation
import NIOCore
import NIOHTTP1
import SimToolCore
import SimToolNetworkLogger

/// One decrypted HTTP/1.1 connection: the app's requests go one after
/// another to the backend's connection, each logged as a call; a mock rule
/// answers one in the backend's place. An upgrade to a WebSocket goes to the
/// backend without `Sec-WebSocket-Extensions` — so no compression is agreed
/// and frames can be read — and once the backend switches, both connections
/// carry frames (`WebSocketSession`).
final class H1Session: @unchecked Sendable {
    let server: ProxyServer
    let connection: ConnectionFacts
    let client: Channel
    let upstream: Channel
    private var timing: ConnectionTiming?
    private var current: H1Exchange?
    private var clientCodec: (encoder: HTTPResponseEncoder, decoder: ByteToMessageHandler<HTTPRequestDecoder>, handler: H1ClientHandler)?
    private var upstreamCodec: (encoder: HTTPRequestEncoder, decoder: ByteToMessageHandler<HTTPResponseDecoder>, handler: H1UpstreamHandler)?
    /// The app's requests that came while one was in flight.
    private var waiting: [HTTPServerRequestPart] = []
    private var sequence = 0

    init(server: ProxyServer, connection: ConnectionFacts, client: Channel, upstream: Channel) {
        self.server = server
        self.connection = connection
        self.client = client
        self.upstream = upstream
    }

    func configureUpstream() throws {
        let encoder = HTTPRequestEncoder()
        let decoder = ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes))
        let handler = H1UpstreamHandler(session: self)
        try upstream.pipeline.syncOperations.addHandlers([encoder, decoder, handler])
        upstreamCodec = (encoder, decoder, handler)
    }

    func configureClient(timing: ConnectionTiming) throws {
        self.timing = timing
        let encoder = HTTPResponseEncoder()
        let decoder = ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes))
        let handler = H1ClientHandler(session: self)
        try client.pipeline.syncOperations.addHandlers([encoder, decoder, handler])
        clientCodec = (encoder, decoder, handler)
        let upstream = upstream, client = client
        client.closeFuture.whenComplete { _ in upstream.close(promise: nil) }
        upstream.closeFuture.whenComplete { [weak self] _ in
            self?.current?.failed("the backend closed the connection")
            client.close(promise: nil)
        }
    }

    // MARK: The app's requests

    func clientPart(_ part: HTTPServerRequestPart) {
        if current?.isDone == false || !waiting.isEmpty, case .head = part {
            waiting.append(part)
            return
        }
        if !waiting.isEmpty, current?.isDone == false {
            waiting.append(part)
            return
        }
        switch part {
        case let .head(head):
            let exchange = H1Exchange(session: self, head: head, timing: timing)
            timing = nil
            current = exchange
            exchange.start()
        case let .body(buffer):
            current?.requestBody(buffer)
        case let .end(trailers):
            current?.requestEnd(trailers)
        }
    }

    /// The exchange ended: the next request the app sent waits no more.
    func exchangeEnded() {
        let parts = waiting
        waiting.removeAll()
        for part in parts { clientPart(part) }
    }

    func upstreamPart(_ part: HTTPClientResponsePart) {
        current?.responsePart(part)
    }

    func writeToApp(_ part: HTTPServerResponsePart, flush: Bool = true) -> EventLoopFuture<Void> {
        flush ? client.writeAndFlush(part) : client.write(part)
    }

    func writeToBackend(_ part: HTTPClientRequestPart) {
        upstream.writeAndFlush(part, promise: nil)
    }

    // MARK: The switch to WebSocket

    /// The backend switched protocols: the 101 goes to the app, then both
    /// connections drop HTTP for WebSocket frames — what either already sent
    /// past the switch goes to the frame decoders.
    func switchToWebSocket(_ exchange: H1Exchange, response: HTTPResponseHead) {
        guard let clientCodec, let upstreamCodec else { return }
        let subprotocol = response.headers.first(name: "sec-websocket-protocol")
        let session = WebSocketSession(
            id: exchange.id, server: server, connection: connection, client: client, upstream: upstream,
            url: exchange.url, path: exchange.path, requestHeaders: exchange.requestHeaders, subprotocol: subprotocol,
            sequence: exchange.websocketSequence
        )
        exchange.websocket = session
        session.opened(responseHeaders: response.headers.map { ($0.name, $0.value) })
        _ = client.write(HTTPServerResponsePart.head(response))
        let client = client, upstream = upstream
        _ = client.writeAndFlush(HTTPServerResponsePart.end(nil))
        // On the next turn of the loop: the decoders that saw the switch are
        // done with their bytes by then.
        client.eventLoop.execute { [self] in
            do {
                try session.install(clientAfter: clientCodec.decoder, upstreamAfter: upstreamCodec.decoder)
                let clientPipeline = client.pipeline.syncOperations
                clientPipeline.removeHandler(clientCodec.handler, promise: nil)
                clientPipeline.removeHandler(clientCodec.encoder, promise: nil)
                clientPipeline.removeHandler(clientCodec.decoder, promise: nil)
                let upstreamPipeline = upstream.pipeline.syncOperations
                upstreamPipeline.removeHandler(upstreamCodec.handler, promise: nil)
                upstreamPipeline.removeHandler(upstreamCodec.encoder, promise: nil)
                upstreamPipeline.removeHandler(upstreamCodec.decoder, promise: nil)
            } catch {
                DebugLog.write("proxy", "the WebSocket to \(self.connection.host) could not switch: \(error)")
                client.close(promise: nil)
            }
        }
    }
}

/// One request of the app on HTTP/1.1, and its answer.
final class H1Exchange {
    let session: H1Session
    let id = UUID().uuidString
    let head: HTTPRequestHead
    private let startedAt = Date()
    private var timing: ConnectionTiming?
    private var request = BodyCapture()
    private var response = BodyCapture()
    private var responseHead: HTTPResponseHead?
    private var upstreamStart: Date?
    private var upstreamEnd: Date?
    private var mock: MockRule?
    private var deciding = false
    private var held: [HTTPServerRequestPart] = []
    private(set) var isDone = false
    var websocket: WebSocketSession?
    private(set) var websocketSequence = 0
    let isUpgrade: Bool

    init(session: H1Session, head: HTTPRequestHead, timing: ConnectionTiming?) {
        self.session = session
        self.head = head
        self.timing = timing
        isUpgrade = head.headers[canonicalForm: "connection"].contains { $0.lowercased() == "upgrade" }
            && head.headers.first(name: "upgrade")?.lowercased() == "websocket"
    }

    var host: String {
        let authority = head.headers.first(name: "host") ?? session.connection.host
        return authority.split(separator: ":").first.map(String.init) ?? authority
    }

    var path: String { head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri }

    var url: String {
        let authority = head.headers.first(name: "host") ?? session.connection.host
        return (isUpgrade ? "wss://" : "https://") + authority + head.uri
    }

    /// The request's fields as the log's model takes them.
    var requestHeaders: [(String, String)] {
        [(":method", head.method.rawValue), (":path", head.uri), (":authority", head.headers.first(name: "host") ?? session.connection.host)]
            + head.headers.map { ($0.name, $0.value) }
    }

    private var mockRequest: MockEngine.Request {
        var headers: [String: String] = [:]
        for (name, value) in head.headers { headers[name.lowercased()] = headers[name.lowercased()].map { $0 + ", " + value } ?? value }
        return MockEngine.Request(host: host, path: head.uri, isGRPC: false, httpMethod: head.method.rawValue, headers: headers)
    }

    func start() {
        if isUpgrade {
            websocketSequence = 1
            session.server.recorder.websocket(session.connection, url: url, path: path, headers: requestHeaders,
                                              stream: NetworkLoggerStream(sessionId: id, sequence: 0, kind: .connecting), since: nil, error: nil)
        }
        if let engine = session.server.mocks, !engine.candidates(for: mockRequest).isEmpty {
            if engine.candidates(for: mockRequest).contains(where: { $0.match.bodyMatch != nil }) {
                deciding = true
                return
            }
            if decide() { return }
        }
        forwardHead()
    }

    /// Answers whether a rule took the request.
    private func decide() -> Bool {
        deciding = false
        guard let engine = session.server.mocks else { return false }
        let rule = engine.decide(mockRequest) { [request] in
            guard !request.bytes.isEmpty else { return nil }
            return (try? ProtoJSONValue.parse(String(decoding: request.bytes, as: UTF8.self)))?.loggerValue
        }
        guard let rule else { return false }
        mock = rule
        if rule.response.passthrough == true { return false }
        return true
    }

    private func forwardHead() {
        var forwarded = head
        // No extension is agreed, so frames stay readable both ways.
        if isUpgrade { forwarded.headers.remove(name: "sec-websocket-extensions") }
        upstreamStart = Date()
        session.writeToBackend(.head(forwarded))
        for part in held { forward(part) }
        held.removeAll()
    }

    private func forward(_ part: HTTPServerRequestPart) {
        switch part {
        case let .body(buffer): session.writeToBackend(.body(.byteBuffer(buffer)))
        case let .end(trailers): session.writeToBackend(.end(trailers))
        case .head: break
        }
    }

    func requestBody(_ buffer: ByteBuffer) {
        request.append(Array(buffer.readableBytesView))
        if deciding || (mock != nil && mock?.response.passthrough != true) {
            held.append(.body(buffer))
            return
        }
        forward(.body(buffer))
    }

    func requestEnd(_ trailers: HTTPHeaders?) {
        if deciding {
            held.append(.end(trailers))
            if !decide() {
                forwardHead()
            } else {
                answerWithMock()
            }
            return
        }
        if let mock, mock.response.passthrough != true {
            _ = mock
            answerWithMock()
            return
        }
        forward(.end(trailers))
    }

    // MARK: A rule's answer

    private func answerWithMock() {
        guard let rule = mock else { return }
        held.removeAll()
        let respond = { [self] in
            if rule.response.reset == true {
                failed("cut off by mock \(rule.id)")
                session.client.close(promise: nil)
                return
            }
            let body: [UInt8] = rule.response.bodyBase64.flatMap { Data(base64Encoded: $0) }.map(Array.init) ?? Array((rule.response.bodyJSON ?? "").utf8)
            var headers = HTTPHeaders()
            if rule.response.bodyJSON != nil, rule.response.headers?.keys.contains(where: { $0.lowercased() == "content-type" }) != true {
                headers.add(name: "Content-Type", value: "application/json")
            }
            for (name, value) in rule.response.headers ?? [:] { headers.add(name: name, value: value) }
            headers.add(name: "Content-Length", value: String(body.count))
            let status = HTTPResponseStatus(statusCode: rule.response.httpStatus ?? (rule.response.kind == .error ? 500 : 200))
            let head = HTTPResponseHead(version: self.head.version, status: status, headers: headers)
            responseHead = head
            response.append(body)
            finish(error: nil)
            _ = session.writeToApp(.head(head), flush: false)
            if !body.isEmpty { _ = session.writeToApp(.body(.byteBuffer(session.client.allocator.buffer(bytes: body))), flush: false) }
            _ = session.writeToApp(.end(nil))
        }
        if rule.delayMs > 0 {
            session.client.eventLoop.scheduleTask(in: .milliseconds(Int64(rule.delayMs))) { respond() }
        } else {
            respond()
        }
    }

    // MARK: The backend's answer

    private var heldResponse: [HTTPClientResponsePart] = []
    private var holdScheduled = false

    func responsePart(_ part: HTTPClientResponsePart) {
        // A `passthrough` rule with a delay: the answer waits.
        if let rule = mock, rule.response.passthrough == true, rule.delayMs > 0 {
            let due = startedAt.addingTimeInterval(Double(rule.delayMs) / 1000)
            if Date() < due {
                heldResponse.append(part)
                if case .end = part { upstreamEnd = Date() }
                if !holdScheduled {
                    holdScheduled = true
                    session.client.eventLoop.scheduleTask(in: .milliseconds(Int64(due.timeIntervalSinceNow * 1000))) { [self] in
                        mock = nil
                        let parts = heldResponse
                        heldResponse.removeAll()
                        for part in parts { responsePart(part) }
                    }
                }
                return
            }
        }
        switch part {
        case let .head(head):
            responseHead = head
            if isUpgrade, head.status == .switchingProtocols {
                upstreamEnd = Date()
                isDone = true
                session.switchToWebSocket(self, response: head)
                return
            }
            _ = session.writeToApp(.head(head), flush: false)
        case let .body(buffer):
            response.append(Array(buffer.readableBytesView))
            _ = session.writeToApp(.body(.byteBuffer(buffer)))
        case let .end(trailers):
            if websocket != nil { return }
            if upstreamEnd == nil { upstreamEnd = Date() }
            finish(error: nil)
            _ = session.writeToApp(.end(trailers))
            session.exchangeEnded()
        }
    }

    func failed(_ reason: String) {
        guard !isDone else { return }
        finish(error: reason)
    }

    private func finish(error: String?) {
        guard !isDone else { return }
        isDone = true
        var responseHeaders: [(String, String)]?
        if let responseHead {
            responseHeaders = [(":status", String(responseHead.status.code))] + responseHead.headers.map { ($0.name, $0.value) }
        }
        session.server.recorder.exchange(ExchangeFacts(
            id: id,
            connection: session.connection,
            timing: timing,
            startedAt: startedAt,
            endedAt: Date(),
            upstreamStart: upstreamStart,
            upstreamEnd: upstreamEnd,
            requestHeaders: requestHeaders,
            responseHeaders: responseHeaders,
            trailers: nil,
            request: request,
            response: response,
            error: error,
            mockRuleId: mock?.id
        ))
        if mock != nil, mock?.response.passthrough != true {
            session.client.eventLoop.execute { [session] in session.exchangeEnded() }
        }
    }
}

/// The app's end of an HTTP/1.1 connection.
final class H1ClientHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    private let session: H1Session

    init(session: H1Session) { self.session = session }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        session.clientPart(unwrapInboundIn(data))
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// The backend's end of an HTTP/1.1 connection.
final class H1UpstreamHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPClientResponsePart
    private let session: H1Session

    init(session: H1Session) { self.session = session }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        session.upstreamPart(unwrapInboundIn(data))
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
