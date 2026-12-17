import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import SimToolCore
import SimToolNetworkLogger

/// One decrypted connection: the app's HTTP/2 on one side, the backend's on
/// the other, one to one — no pool, no other app's streams. Each stream the
/// app opens gets one of the backend's; GOAWAY and the end of either
/// connection reach the other. The proxy answers the app's PINGs itself and
/// asks the backend in turn, so an app's keepalive still learns when the
/// backend is gone.
final class H2Session: @unchecked Sendable {
    let server: ProxyServer
    let connection: ConnectionFacts
    let client: Channel
    let upstream: Channel
    private var timing: ConnectionTiming?
    private(set) var upstreamMultiplexer: NIOHTTP2Handler.StreamMultiplexer?
    /// The newest stream the app opened: what a GOAWAY passed on to it names.
    private(set) var newestClientStream = HTTP2StreamID.rootStream
    private var pingDeadline: Scheduled<Void>?
    private var pings: UInt64 = 0

    init(server: ProxyServer, connection: ConnectionFacts, client: Channel, upstream: Channel) {
        self.server = server
        self.connection = connection
        self.client = client
        self.upstream = upstream
    }

    static func connectionConfiguration(server: Bool) -> NIOHTTP2Handler.ConnectionConfiguration {
        var configuration = NIOHTTP2Handler.ConnectionConfiguration()
        var settings: HTTP2Settings = [
            HTTP2Setting(parameter: .maxHeaderListSize, value: 256 * 1024),
            HTTP2Setting(parameter: .initialWindowSize, value: 1 << 20),
        ]
        // The app may open as many streams as a backend usually lets it; a
        // backend never pushes to the proxy.
        settings.append(server ? HTTP2Setting(parameter: .maxConcurrentStreams, value: 256) : HTTP2Setting(parameter: .enablePush, value: 0))
        configuration.initialSettings = settings
        configuration.targetWindowSize = 4 << 20
        return configuration
    }

    static var streamConfiguration: NIOHTTP2Handler.StreamConfiguration {
        var configuration = NIOHTTP2Handler.StreamConfiguration()
        configuration.targetWindowSize = 1 << 20
        return configuration
    }

    /// HTTP/2 to the backend, at once: its SETTINGS arrive right after the
    /// handshake, before the app is answered.
    func configureUpstream() throws {
        let upstreamPipeline = upstream.pipeline.syncOperations
        upstreamMultiplexer = try upstreamPipeline.configureHTTP2Pipeline(
            mode: .client,
            connectionConfiguration: Self.connectionConfiguration(server: false),
            streamConfiguration: Self.streamConfiguration,
            streamDelegate: nil,
            position: .last
        ) { channel in
            // A stream the backend opens (a push it was told not to send).
            channel.close()
        }
        try upstreamPipeline.addHandler(RootFrameHandler(session: self, side: .upstream))
        // Until the app is answered, the setup holds the session.
    }

    /// HTTP/2 to the app, behind the TLS the proxy answers it with.
    func configureClient(timing: ConnectionTiming) throws {
        self.timing = timing
        let clientPipeline = client.pipeline.syncOperations
        _ = try clientPipeline.configureHTTP2Pipeline(
            mode: .server,
            connectionConfiguration: Self.connectionConfiguration(server: true),
            streamConfiguration: Self.streamConfiguration,
            streamDelegate: nil,
            position: .last
        ) { [weak self] channel in
            guard let self else { return channel.close() }
            return channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(ClientStreamHandler(exchange: H2Exchange(session: self)))
            }
        }
        try clientPipeline.addHandler(RootFrameHandler(session: self, side: .client))
        let upstream = upstream, client = client
        client.closeFuture.whenComplete { _ in upstream.close(promise: nil) }
        upstream.closeFuture.whenComplete { _ in client.close(promise: nil) }
    }

    /// The setup's timing, for the first exchange on the connection.
    func takeTiming() -> ConnectionTiming? {
        defer { timing = nil }
        return timing
    }

    func clientHandshake(_ result: Result<String?, Error>, took milliseconds: Double) {
        switch result {
        case .success:
            if timing != nil { timing?.clientTLSMs = milliseconds }
        case let .failure(error):
            guard TLSFailure.isRejection(error) else {
                client.close(promise: nil)
                return
            }
            let reason = "the app did not trust SimTool's interception authority for \(connection.host) (\(TLSFailure.describe(error))): trust the authority, or the app pins its certificates; the host goes through as it is from now on"
            server.degrade(connection.host, reason: reason)
            server.recorder.tlsFailure(connection, at: Date(), reason: reason)
            client.close(promise: nil)
        }
    }

    func noteClientStream(_ channel: Channel) {
        if let id = try? channel.syncOptions?.getOption(HTTP2StreamChannelOptions.streamID), id > newestClientStream {
            newestClientStream = id
        }
    }

    // MARK: Root frames

    func clientPinged() {
        guard pingDeadline == nil else { return }
        pings &+= 1
        upstream.writeAndFlush(HTTP2Frame(streamID: .rootStream, payload: .ping(HTTP2PingData(withInteger: pings), ack: false)), promise: nil)
        pingDeadline = upstream.eventLoop.scheduleTask(in: server.configuration.upstreamPingTimeout) { [weak self] in
            guard let self else { return }
            DebugLog.write("proxy", "\(self.connection.host) did not answer a PING: the app's connection is closed")
            self.client.close(promise: nil)
            self.upstream.close(promise: nil)
        }
    }

    func upstreamPingAcknowledged() {
        pingDeadline?.cancel()
        pingDeadline = nil
    }

    /// The backend takes no new streams: neither does the proxy on this
    /// connection, the app opens a new one.
    func upstreamWentAway() {
        client.writeAndFlush(HTTP2Frame(streamID: .rootStream, payload: .goAway(lastStreamID: newestClientStream, errorCode: .noError, opaqueData: nil)), promise: nil)
    }
}

/// Watches a connection's own frames (stream 0) behind its HTTP/2 handler.
final class RootFrameHandler: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame

    enum Side { case client, upstream }

    /// The app's side holds the session for as long as its connection is
    /// open; the pipeline lets go of it as the connection closes.
    private var session: H2Session?
    private let side: Side

    init(session: H2Session, side: Side) {
        self.session = session
        self.side = side
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        session = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch (side, frame.payload) {
        case (.client, .ping(_, ack: false)):
            session?.clientPinged()
        case (.upstream, .ping(_, ack: true)):
            session?.upstreamPingAcknowledged()
        case (.upstream, .goAway):
            session?.upstreamWentAway()
        default:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // A connection error closes the connection; the other follows.
        context.close(promise: nil)
    }
}

// MARK: - One stream

/// One request of the app and its answer: the app's stream on one side, the
/// backend's on the other. Frames pass as they come — a side that cannot
/// take more stops the other from reading, so flow control holds end to end
/// — and the exchange is logged once it ends: as a call, or, for a gRPC
/// stream (a second message either way), as a session of events as they come.
final class H2Exchange: @unchecked Sendable {
    let session: H2Session
    let id = UUID().uuidString
    private(set) var client: Channel?
    private var upstream: Channel?
    private enum Upstream { case none, deciding, opening, open, failed, mocked }
    private var upstreamState = Upstream.none
    private var queued: [HTTP2Frame.FramePayload] = []

    private var requestHeaders: [(String, String)] = []
    private var responseHeaders: [(String, String)]?
    private var trailers: [(String, String)]?
    private var path = ""
    private var isGRPC = false
    private var request = BodyCapture()
    private var response = BodyCapture()
    private var requestReader = GRPCMessageReader()
    private var responseReader = GRPCMessageReader()
    private let startedAt = Date()
    private var upstreamStart: Date?
    private var upstreamEnd: Date?
    private var timing: ConnectionTiming?
    private var finished = false
    private var mockRuleId: String?
    /// A `passthrough` rule's changes to the request's headers: made to its
    /// first HEADERS frame as it goes to the backend.
    private var rewrite: RequestRewrite?
    private var requestHeadWritten = false
    /// The request's fields as they went on, when a rule changed them, and
    /// what it changed — for the log; matching saw `requestHeaders`.
    private var sentHeaders: [(String, String)]?
    private var headerChanges: [HeaderChange] = []
    /// The backend's answer is held until then (a `passthrough` mock with a delay).
    private var holdUntil: NIODeadline?
    private var held: [HTTP2Frame.FramePayload] = []
    /// Where the answer passed on to the app stands, message by message: a
    /// message of SimTool's goes in only between two.
    private var responseBoundary = GRPCBoundaryTracker()
    private var responseHeadersSent = false
    private var pendingInjections: [(message: GRPCMessage, source: String)] = []
    private var registered = false
    /// What the session's end says it was: SimTool ended or cut it.
    private var endedBy: [String: String] = [:]

    // A gRPC stream, logged as it goes.
    private var streaming = false
    private var connectedSaid = false
    private var connectedAt: Date?
    private var sequence = 0
    private var early: [(direction: NetworkLoggerStreamDirection, message: GRPCMessage, at: Date)] = []

    init(session: H2Session) {
        self.session = session
    }

    private var recorder: ExchangeRecorder { session.server.recorder }

    func clientAdded(_ channel: Channel) {
        client = channel
    }

    // MARK: The app's side

    func clientFrame(_ payload: HTTP2Frame.FramePayload) {
        switch payload {
        case let .headers(headers):
            if requestHeaders.isEmpty {
                start(headers.headers)
            }
            send(payload)
        case let .data(data):
            let bytes = Self.bytes(of: data)
            if isGRPC {
                for message in requestReader.append(bytes) { note(.outgoing, message) }
            } else {
                request.append(bytes)
            }
            send(payload)
            // A rule that matches on the body decides once the body is in.
            if upstreamState == .deciding, (isGRPC && request.messages > 0) || data.endStream { decideMock() }
        case let .rstStream(code):
            // Recorded first: resetting the backend's stream closes it at once.
            let wasOpen = upstreamState == .open
            upstreamState = .failed
            finish(error: code == .cancel ? "cancelled by the app" : "the app reset the stream (\(code))", cancelled: true)
            if wasOpen { upstream?.writeAndFlush(HTTP2Frame.FramePayload.rstStream(.cancel), promise: nil) }
        default:
            break
        }
    }

    private func start(_ headers: HPACKHeaders) {
        requestHeaders = headers.map { ($0.name, $0.value) }
        path = ExchangeRecorder.value(":path", in: requestHeaders) ?? "/"
        isGRPC = ExchangeRecorder.isGRPC(requestHeaders)
        timing = session.takeTiming()
        if let client { session.noteClientStream(client) }
        if isGRPC, session.server.configuration.bodies.schemas?.isStreaming(path: path) == true {
            streaming = true
        }
        guard let engine = session.server.mocks, !engine.candidates(for: mockRequest).isEmpty else { return openUpstream() }
        // A rule that matches on the body waits for it; the others decide now.
        if engine.candidates(for: mockRequest).contains(where: { $0.match.bodyMatch != nil }), !(headers.first(name: ":method") == "GET") {
            upstreamState = .deciding
        } else {
            decideMock()
        }
    }

    // MARK: Mocks

    private var mockRequest: MockEngine.Request {
        var headers: [String: String] = [:]
        for (name, value) in requestHeaders where !name.hasPrefix(":") { headers[name.lowercased()] = headers[name.lowercased()].map { $0 + ", " + value } ?? value }
        let authority = ExchangeRecorder.value(":authority", in: requestHeaders) ?? session.connection.host
        let host = authority.split(separator: ":").first.map(String.init) ?? authority
        return MockEngine.Request(host: host, path: path, isGRPC: isGRPC, httpMethod: ExchangeRecorder.value(":method", in: requestHeaders) ?? "GET", headers: headers)
    }

    /// The rule that answers this request, if one does: its answer, or the
    /// backend's held back, rewritten or cut off; else the backend's as it is.
    private func decideMock() {
        guard let engine = session.server.mocks else {
            upstreamState = .none
            sayWhatWaited()
            return openUpstream()
        }
        let schemas = session.server.configuration.bodies.schemas
        let rule = engine.decide(mockRequest) { [request, isGRPC, path] in
            guard !request.bytes.isEmpty else { return nil }
            if isGRPC { return schemas?.decodeRequest(path: path, payload: request.bytes)?.loggerValue }
            return (try? ProtoJSONValue.parse(String(decoding: request.bytes, as: UTF8.self)))?.loggerValue
        }
        if let rule, let rewrite = RequestRewrite(rule) {
            let changes = rewrite.changes(from: requestHeaders)
            if !changes.isEmpty {
                self.rewrite = rewrite
                sentHeaders = rewrite.apply(to: requestHeaders, lowercase: true)
                headerChanges = changes
            }
        }
        guard let rule else {
            upstreamState = .none
            sayWhatWaited()
            return openUpstream()
        }
        mockRuleId = rule.id
        let delay = TimeAmount.milliseconds(Int64(max(0, rule.delayMs)))
        if rule.response.passthrough == true {
            if rule.delayMs > 0 { holdUntil = .now() + delay }
            upstreamState = .none
            sayWhatWaited()
            return openUpstream()
        }
        upstreamState = .mocked
        queued.removeAll()
        sayWhatWaited()
        guard let client else { return }
        if isGRPC, let steps = rule.response.stream {
            let start = { [self] in runStreamMock(rule, steps: steps, on: client) }
            if rule.delayMs > 0 { client.eventLoop.scheduleTask(in: delay) { start() } } else { start() }
            return
        }
        let answer = { [self] in
            guard !finished else { return }
            if rule.response.reset == true {
                finish(error: "cut off by mock \(rule.id)")
                client.writeAndFlush(HTTP2Frame.FramePayload.rstStream(.internalError), promise: nil)
            } else {
                respond(with: rule, on: client)
            }
        }
        if rule.delayMs > 0 {
            client.eventLoop.scheduleTask(in: delay) { answer() }
        } else {
            answer()
        }
    }

    /// The rule's answer, as the backend would have given it.
    private func respond(with rule: MockRule, on client: Channel) {
        let mock = rule.response
        var frames: [HTTP2Frame.FramePayload] = []
        func data(_ bytes: [UInt8], end: Bool) -> HTTP2Frame.FramePayload {
            var buffer = client.allocator.buffer(capacity: bytes.count)
            buffer.writeBytes(bytes)
            return .data(.init(data: .byteBuffer(buffer), endStream: end))
        }
        if isGRPC {
            var head: HPACKHeaders = [":status": "200", "content-type": ExchangeRecorder.value("content-type", in: requestHeaders) ?? "application/grpc"]
            for (name, value) in mock.headers ?? [:] { head.add(name: name.lowercased(), value: value) }
            var trailers = HPACKHeaders()
            var status = mock.kind == .error ? (GRPCStatus.code(named: mock.grpcStatus ?? "unknown") ?? 2) : 0
            var message = mock.kind == .error ? mock.message : nil
            var body: [UInt8]?
            if mock.kind == .success {
                do {
                    body = try mockMessage(mock)
                } catch {
                    status = 13
                    message = "SimTool mock \(rule.id) could not write its body: \(error)"
                }
            }
            frames.append(.headers(.init(headers: head)))
            if let body {
                let message = GRPCMessage(compressed: false, payload: body)
                frames.append(data(message.framed, end: false))
                response.appendMessage(message)
            }
            trailers.add(name: "grpc-status", value: String(status))
            if let message { trailers.add(name: "grpc-message", value: GRPCStatus.encodeMessage(message)) }
            for (name, value) in mock.trailers ?? [:] { trailers.add(name: name.lowercased(), value: value) }
            frames.append(.headers(.init(headers: trailers, endStream: true)))
            responseHeaders = head.map { ($0.name, $0.value) }
            self.trailers = trailers.map { ($0.name, $0.value) }
        } else {
            let body: [UInt8] = mock.bodyBase64.flatMap { Data(base64Encoded: $0) }.map(Array.init) ?? Array((mock.bodyJSON ?? "").utf8)
            var head: HPACKHeaders = [":status": String(mock.httpStatus ?? (mock.kind == .error ? 500 : 200))]
            if mock.bodyJSON != nil, mock.headers?.keys.contains(where: { $0.lowercased() == "content-type" }) != true {
                head.add(name: "content-type", value: "application/json")
            }
            for (name, value) in mock.headers ?? [:] { head.add(name: name.lowercased(), value: value) }
            head.add(name: "content-length", value: String(body.count))
            frames.append(.headers(.init(headers: head, endStream: body.isEmpty)))
            if !body.isEmpty { frames.append(data(body, end: true)) }
            response.append(body)
            responseHeaders = head.map { ($0.name, $0.value) }
        }
        if streaming { sayConnected(at: Date()) }
        // Recorded first: the last frame closes the app's stream at once.
        finish(error: nil)
        for frame in frames { client.write(frame, promise: nil) }
        client.flush()
    }

    /// A gRPC mock's message: its bytes as given, or its JSON body written
    /// through the method's schema.
    private func mockMessage(_ mock: MockResponse) throws -> [UInt8] {
        if let base64 = mock.bodyBase64 {
            guard let bytes = Data(base64Encoded: base64) else { throw ProtoJSONError("bodyBase64 is not base64") }
            return Array(bytes)
        }
        guard let json = mock.bodyJSON, !json.isEmpty else { return [] }
        guard let schemas = session.server.configuration.bodies.schemas else { throw ProtoJSONError("no schema for \(path)") }
        return Array(try schemas.encodeResponse(path: path, json: try ProtoJSONValue.parse(json)))
    }

    private func openUpstream() {
        guard upstreamState == .none, let multiplexer = session.upstreamMultiplexer, let client else { return }
        upstreamState = .opening
        let promise = client.eventLoop.makePromise(of: Channel.self)
        multiplexer.createStreamChannel(promise: promise) { [self] channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(UpstreamStreamHandler(exchange: self))
            }
        }
        promise.futureResult.whenComplete { [self] result in
            switch result {
            case let .success(channel):
                guard upstreamState == .opening else { channel.close(promise: nil); return }
                upstream = channel
                upstreamState = .open
                let pending = queued
                queued.removeAll()
                for payload in pending { write(payload, to: channel) }
            case let .failure(error):
                upstreamState = .failed
                queued.removeAll()
                client.writeAndFlush(HTTP2Frame.FramePayload.rstStream(.refusedStream), promise: nil)
                finish(error: "no stream to the backend: \(error)")
            }
        }
    }

    private func send(_ payload: HTTP2Frame.FramePayload) {
        switch upstreamState {
        case .open: if let upstream { write(payload, to: upstream) }
        case .opening, .none, .deciding: queued.append(payload)
        case .failed, .mocked: break
        }
    }

    private func write(_ payload: HTTP2Frame.FramePayload, to channel: Channel) {
        var payload = payload
        if case var .headers(frame) = payload, !requestHeadWritten {
            // The request's own headers — not its trailers — as the rule has them.
            requestHeadWritten = true
            upstreamStart = upstreamStart ?? Date()
            if let rewrite {
                frame.headers = rewrite.apply(to: frame.headers)
                payload = .headers(frame)
            }
        }
        channel.writeAndFlush(payload, promise: nil)
    }

    // MARK: The backend's side

    func upstreamFrame(_ payload: HTTP2Frame.FramePayload) {
        if let holdUntil {
            // A `passthrough` mock with a delay: the answer waits.
            if held.isEmpty, let client {
                client.eventLoop.scheduleTask(deadline: holdUntil) { [self] in
                    self.holdUntil = nil
                    let frames = held
                    held.removeAll()
                    for frame in frames { upstreamFrame(frame) }
                }
            }
            held.append(payload)
            switch payload {
            case let .headers(headers) where headers.endStream: upstreamEnd = upstreamEnd ?? Date()
            case let .data(data) where data.endStream: upstreamEnd = upstreamEnd ?? Date()
            default: break
            }
            return
        }
        switch payload {
        case let .headers(headers):
            let fields = headers.headers.map { ($0.name, $0.value) }
            if responseHeaders == nil {
                responseHeaders = fields
                if streaming { sayConnected(at: Date()) }
            } else {
                trailers = fields
            }
            // The exchange ends before its last frame goes on: passing it
            // closes the app's stream at once.
            if headers.endStream { upstreamEnded() }
            client?.writeAndFlush(payload, promise: nil)
            if !headers.endStream {
                responseHeadersSent = true
                flushInjections()
            }
        case let .data(data):
            let bytes = Self.bytes(of: data)
            if isGRPC {
                for message in responseReader.append(bytes) { note(.incoming, message) }
                responseBoundary.consume(bytes)
            } else {
                response.append(bytes)
            }
            if data.endStream { upstreamEnded() }
            client?.writeAndFlush(payload, promise: nil)
            if !data.endStream { flushInjections() }
        case let .rstStream(code):
            upstreamEnd = Date()
            finish(error: "the backend reset the stream (\(code))")
            client?.writeAndFlush(payload, promise: nil)
        default:
            break
        }
    }

    private func upstreamEnded() {
        if upstreamEnd == nil { upstreamEnd = Date() }
        finish(error: nil)
    }

    // MARK: Messages

    private func note(_ direction: NetworkLoggerStreamDirection, _ message: GRPCMessage) {
        let now = Date()
        if direction == .outgoing { request.appendMessage(message) } else { response.appendMessage(message) }
        if streaming {
            guard upstreamState != .deciding else {
                // A rule that matches on the body is still to choose: the
                // session's start waits for it, to say the request as it goes on.
                early.append((direction, message, now))
                return
            }
            // Known to stream from its descriptor: the session starts with its
            // first message when that comes before the backend's headers.
            sayConnected(at: now)
            say(.message(direction: direction, payload: message.payload, compressed: message.compressed, size: message.payload.count), at: now)
            return
        }
        early.append((direction, message, now))
        let count = direction == .outgoing ? request.messages : response.messages
        if count >= 2 { becomeStream() }
    }

    /// A stream known from its descriptor whose first message waited for a
    /// rule to decide on it: said from its start, now the request is known as
    /// it goes on.
    private func sayWhatWaited() {
        if streaming, !early.isEmpty { becomeStream() }
    }

    /// A second message one way: a stream. Said from its start.
    private func becomeStream() {
        streaming = true
        sayConnected(at: early.first?.at ?? Date())
        for entry in early {
            say(.message(direction: entry.direction, payload: entry.message.payload, compressed: entry.message.compressed, size: entry.message.payload.count), at: entry.at)
        }
        early.removeAll()
    }

    private func sayConnected(at date: Date) {
        guard !connectedSaid else { return }
        connectedSaid = true
        connectedAt = date
        say(.connected, at: date)
        register()
    }

    /// An open stream SimTool may write into, end or cut, through the API.
    private func register() {
        guard isGRPC, !registered, !finished, let client else { return }
        registered = true
        let authority = ExchangeRecorder.value(":authority", in: requestHeaders) ?? session.connection.host
        session.server.streams.add(self, on: client.eventLoop, OpenStream(
            session: id,
            path: path,
            host: authority.split(separator: ":").first.map(String.init) ?? authority,
            // Only a stream the rule answers is the rule's: one it lets
            // through (held back, rewritten) is the backend's, and lives on
            // when the rule goes.
            mockRuleId: upstreamState == .mocked ? mockRuleId : nil,
            since: NetworkLoggerTimestamp.string(from: connectedAt ?? Date())
        ))
    }

    private func say(_ kind: StreamFacts.Kind, at date: Date, since: Date? = nil, metadata: [String: String] = [:]) {
        recorder.stream(StreamFacts(
            exchangeId: id,
            sequence: sequence,
            connection: session.connection,
            path: path,
            requestHeaders: requestHeaders,
            responseHeaders: responseHeaders,
            at: date,
            since: since,
            kind: kind,
            mockRuleId: mockRuleId,
            metadata: metadata,
            sentHeaders: sentHeaders,
            headerChanges: headerChanges
        ))
        sequence += 1
    }

    // MARK: The end

    private func finish(error: String?, cancelled: Bool = false) {
        guard !finished else { return }
        finished = true
        if registered { session.server.streams.remove(id) }
        let now = Date()
        if streaming {
            if let error, !cancelled {
                say(.error(error), at: now, since: connectedAt, metadata: endedBy)
            } else {
                let status = ExchangeRecorder.value("grpc-status", in: trailers ?? responseHeaders ?? []).flatMap(Int.init)
                let message = ExchangeRecorder.value("grpc-message", in: trailers ?? responseHeaders ?? []).map(GRPCStatus.decodeMessage)
                say(.disconnected(code: cancelled ? nil : status, reason: cancelled ? error : message), at: now, since: connectedAt, metadata: endedBy)
            }
            return
        }
        recorder.exchange(ExchangeFacts(
            id: id,
            connection: session.connection,
            timing: timing,
            startedAt: startedAt,
            endedAt: now,
            upstreamStart: upstreamStart,
            upstreamEnd: upstreamEnd,
            requestHeaders: requestHeaders,
            responseHeaders: responseHeaders,
            trailers: trailers,
            request: request,
            response: response,
            error: error,
            mockRuleId: mockRuleId,
            sentHeaders: sentHeaders,
            headerChanges: headerChanges
        ))
    }

    func clientClosed() {
        guard !finished else { return }
        let wasOpen = upstreamState == .open
        upstreamState = .failed
        finish(error: "the app's stream closed before the answer ended", cancelled: true)
        if wasOpen { upstream?.writeAndFlush(HTTP2Frame.FramePayload.rstStream(.cancel), promise: nil) }
    }

    func upstreamClosed() {
        // A held answer is passed on when its time comes; the stream it came
        // on may be gone by then.
        guard !finished, holdUntil == nil else { return }
        client?.writeAndFlush(HTTP2Frame.FramePayload.rstStream(.internalError), promise: nil)
        finish(error: "the backend's stream closed before its answer ended")
    }

    // MARK: A live stream, from the API

    /// Puts a message into the app's side of the stream, between the
    /// backend's messages — never inside one.
    func inject(_ payload: [UInt8], from source: String = "injected") throws {
        guard isGRPC, !finished, client != nil else { throw SimToolError("The stream has ended") }
        pendingInjections.append((GRPCMessage(compressed: false, payload: payload), source))
        flushInjections()
    }

    private func flushInjections() {
        guard !pendingInjections.isEmpty, !finished, responseHeadersSent, responseBoundary.atBoundary, let client else { return }
        let messages = pendingInjections
        pendingInjections.removeAll()
        for (message, source) in messages {
            var buffer = client.allocator.buffer(capacity: message.payload.count + 5)
            buffer.writeBytes(message.framed)
            client.write(HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(buffer), endStream: false)), promise: nil)
            response.appendMessage(message)
            say(.message(direction: .incoming, payload: message.payload, compressed: false, size: message.payload.count), at: Date(), metadata: ["simtool": source])
        }
        client.flush()
    }

    /// Ends the app's side with a status, as the backend would; the backend's
    /// side is cancelled.
    func end(status: Int, message: String?, trailers extra: [String: String]) throws {
        guard isGRPC, !finished, let client else { throw SimToolError("The stream has ended") }
        var head = HPACKHeaders()
        if !responseHeadersSent {
            head.add(name: ":status", value: "200")
            head.add(name: "content-type", value: ExchangeRecorder.value("content-type", in: requestHeaders) ?? "application/grpc")
        }
        head.add(name: "grpc-status", value: String(status))
        if let message { head.add(name: "grpc-message", value: GRPCStatus.encodeMessage(message)) }
        for (name, value) in extra { head.add(name: name.lowercased(), value: value) }
        trailers = head.map { ($0.name, $0.value) }
        let wasOpen = upstreamState == .open
        upstreamState = .failed
        endedBy = ["simtool": "ended"]
        finish(error: nil)
        client.writeAndFlush(HTTP2Frame.FramePayload.headers(.init(headers: head, endStream: true)), promise: nil)
        if wasOpen { upstream?.writeAndFlush(HTTP2Frame.FramePayload.rstStream(.cancel), promise: nil) }
    }

    /// Cuts the stream off, as a failing network would.
    func cut() throws {
        guard !finished, let client else { throw SimToolError("The stream has ended") }
        let wasOpen = upstreamState == .open
        upstreamState = .failed
        endedBy = ["simtool": "reset"]
        finish(error: "cut off through SimTool")
        client.writeAndFlush(HTTP2Frame.FramePayload.rstStream(.internalError), promise: nil)
        if wasOpen { upstream?.writeAndFlush(HTTP2Frame.FramePayload.rstStream(.cancel), promise: nil) }
    }

    /// A rule's stream: its headers, then its steps — messages, pauses — to
    /// its end, or held open for the API.
    private func runStreamMock(_ rule: MockRule, steps: [MockStreamStep], on client: Channel) {
        guard !finished else { return }
        streaming = true
        let head: HPACKHeaders = [":status": "200", "content-type": ExchangeRecorder.value("content-type", in: requestHeaders) ?? "application/grpc"]
        responseHeaders = head.map { ($0.name, $0.value) }
        client.writeAndFlush(HTTP2Frame.FramePayload.headers(.init(headers: head)), promise: nil)
        responseHeadersSent = true
        sayConnected(at: Date())
        runStep(0, of: steps, rule: rule, on: client)
    }

    private func runStep(_ index: Int, of steps: [MockStreamStep], rule: MockRule, on client: Channel) {
        guard !finished else { return }
        guard index < steps.count else {
            try? end(status: 0, message: nil, trailers: [:])
            return
        }
        let step = steps[index]
        if step.message != nil || step.bodyBase64 != nil {
            do {
                try inject(try streamMessage(step), from: "mock")
            } catch {
                try? end(status: 13, message: "SimTool mock \(rule.id) could not write message \(index + 1): \(error)", trailers: [:])
                return
            }
        }
        let next = { [self] in
            if let end = step.end {
                try? self.end(status: GRPCStatus.code(named: end.grpcStatus ?? "ok") ?? 2, message: end.message, trailers: end.trailers ?? [:])
            } else if step.hold == true {
                return
            } else {
                runStep(index + 1, of: steps, rule: rule, on: client)
            }
        }
        if let delay = step.delayMs, delay > 0 {
            client.eventLoop.scheduleTask(in: .milliseconds(Int64(delay))) { next() }
        } else {
            next()
        }
    }

    private func streamMessage(_ step: MockStreamStep) throws -> [UInt8] {
        if let base64 = step.bodyBase64 {
            guard let bytes = Data(base64Encoded: base64) else { throw ProtoJSONError("bodyBase64 is not base64") }
            return Array(bytes)
        }
        guard let schemas = session.server.configuration.bodies.schemas else { throw ProtoJSONError("no schema for \(path)") }
        return Array(try schemas.encodeResponse(path: path, json: try ProtoJSONValue.parse(step.message ?? "{}")))
    }

    // MARK: Flow control

    func clientWritabilityChanged(_ writable: Bool) {
        _ = upstream?.setOption(ChannelOptions.autoRead, value: writable)
    }

    func upstreamWritabilityChanged(_ writable: Bool) {
        _ = client?.setOption(ChannelOptions.autoRead, value: writable)
    }

    static func bytes(of data: HTTP2Frame.FramePayload.Data) -> [UInt8] {
        if case let .byteBuffer(buffer) = data.data { return Array(buffer.readableBytesView) }
        return []
    }
}

/// The app's end of a stream.
final class ClientStreamHandler: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame.FramePayload
    typealias OutboundOut = HTTP2Frame.FramePayload

    let exchange: H2Exchange

    init(exchange: H2Exchange) {
        self.exchange = exchange
    }

    func handlerAdded(context: ChannelHandlerContext) {
        exchange.clientAdded(context.channel)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        exchange.clientFrame(unwrapInboundIn(data))
    }

    func channelInactive(context: ChannelHandlerContext) {
        exchange.clientClosed()
        context.fireChannelInactive()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        exchange.clientWritabilityChanged(context.channel.isWritable)
        context.fireChannelWritabilityChanged()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// The backend's end of a stream.
final class UpstreamStreamHandler: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame.FramePayload
    typealias OutboundOut = HTTP2Frame.FramePayload

    let exchange: H2Exchange

    init(exchange: H2Exchange) {
        self.exchange = exchange
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        exchange.upstreamFrame(unwrapInboundIn(data))
    }

    func channelInactive(context: ChannelHandlerContext) {
        exchange.upstreamClosed()
        context.fireChannelInactive()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        exchange.upstreamWritabilityChanged(context.channel.isWritable)
        context.fireChannelWritabilityChanged()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
