import Foundation
import NIOCore
import NIOWebSocket
import SimToolCore
import SimToolNetworkLogger

/// A WebSocket through the proxy, once its upgrade went through: frames
/// pass one by one each way — masked toward the backend with a fresh key,
/// unmasked toward the app — and are logged as a session, message by
/// message, read as Centrifugo's protocol when the socket speaks it. SimTool
/// can put a message in either way (never inside another's fragments),
/// publish into a Centrifugo channel, close the socket with a code, or drop
/// it without one.
final class WebSocketSession: @unchecked Sendable {
    let id: String
    let server: ProxyServer
    let connection: ConnectionFacts
    let client: Channel
    let upstream: Channel
    let url: String
    let path: String
    let requestHeaders: [(String, String)]
    let subprotocol: String?
    private var sequence: Int
    private let connectedAt = Date()
    private var closed = false
    private var centrifugo: Centrifugo.Reader?
    /// A message each way being put together from its fragments.
    private var fromApp: (opcode: WebSocketOpcode, data: [UInt8])?
    private var fromBackend: (opcode: WebSocketOpcode, data: [UInt8])?
    /// SimTool's own frames waiting for the end of a fragmented message.
    private var waitingToApp: [WebSocketFrame] = []
    private var waitingToBackend: [WebSocketFrame] = []
    private var closeSaid = false

    static let maxFrameSize = 16 * 1_048_576

    init(id: String, server: ProxyServer, connection: ConnectionFacts, client: Channel, upstream: Channel, url: String, path: String,
         requestHeaders: [(String, String)], subprotocol: String?, sequence: Int) {
        self.id = id
        self.server = server
        self.connection = connection
        self.client = client
        self.upstream = upstream
        self.url = url
        self.path = path
        self.requestHeaders = requestHeaders
        self.subprotocol = subprotocol
        self.sequence = sequence
        let decoders = server.configuration.websocketDecoders
        let named = decoders.first { MockEngine.glob($0.path, path) }?.decoder
        if subprotocol == Centrifugo.subprotocol || named == "centrifugo" {
            centrifugo = Centrifugo.Reader(json: subprotocol != Centrifugo.subprotocol, isSensitiveKey: server.configuration.bodies.isSensitiveKey)
        }
    }

    var info: OpenStream {
        OpenStream(session: id, kind: "websocket", path: path, host: connection.host, mockRuleId: nil, subprotocol: subprotocol,
                   since: NetworkLoggerTimestamp.string(from: connectedAt))
    }

    /// Codecs on both channels in place of HTTP's; the session takes the frames.
    func install(clientAfter clientAnchor: ChannelHandler, upstreamAfter upstreamAnchor: ChannelHandler) throws {
        try client.pipeline.syncOperations.addHandlers([
            ByteToMessageHandler(WebSocketFrameDecoder(maxFrameSize: Self.maxFrameSize)),
            WebSocketFrameEncoder(),
            WebSocketSide(session: self, isApp: true),
        ], position: .after(clientAnchor))
        try upstream.pipeline.syncOperations.addHandlers([
            ByteToMessageHandler(WebSocketFrameDecoder(maxFrameSize: Self.maxFrameSize)),
            WebSocketFrameEncoder(),
            WebSocketSide(session: self, isApp: false),
        ], position: .after(upstreamAnchor))
        server.streams.add(self, on: client.eventLoop, info)
        let client = client, upstream = upstream
        client.closeFuture.whenComplete { [weak self] _ in
            self?.ended(reason: "the app closed the connection")
            upstream.close(promise: nil)
        }
        upstream.closeFuture.whenComplete { [weak self] _ in
            self?.ended(reason: "the backend closed the connection")
            client.close(promise: nil)
        }
    }

    /// The backend's 101: the socket is open, with the subprotocol it chose.
    /// Centrifugo says so itself, with its reply to the app's connect.
    func opened(responseHeaders: [(String, String)]) {
        guard centrifugo == nil else { return }
        say(NetworkLoggerStream(sessionId: id, kind: .connected, metadata: server.recorder.fields(responseHeaders)))
    }

    // MARK: Frames

    func frame(_ frame: WebSocketFrame, fromApp: Bool) {
        let data = Array(frame.unmaskedData.readableBytesView)
        // Each frame goes on as it came: masked toward the backend.
        var forwarded = WebSocketFrame(fin: frame.fin, rsv1: frame.rsv1, rsv2: frame.rsv2, rsv3: frame.rsv3, opcode: frame.opcode,
                                       maskKey: fromApp ? .random() : nil, data: frame.unmaskedData)
        forwarded.extensionData = nil
        let target = fromApp ? upstream : client
        target.writeAndFlush(forwarded, promise: nil)
        switch frame.opcode {
        case .text, .binary:
            if frame.fin { message(opcode: frame.opcode, data: data, fromApp: fromApp) } else if fromApp { self.fromApp = (frame.opcode, data) } else { fromBackend = (frame.opcode, data) }
        case .continuation:
            if fromApp, var partial = self.fromApp {
                partial.data += data
                if frame.fin { self.fromApp = nil; message(opcode: partial.opcode, data: partial.data, fromApp: true) } else { self.fromApp = partial }
            } else if !fromApp, var partial = fromBackend {
                partial.data += data
                if frame.fin { fromBackend = nil; message(opcode: partial.opcode, data: partial.data, fromApp: false) } else { fromBackend = partial }
            }
            if frame.fin { flushWaiting(toApp: !fromApp) }
        case .ping:
            say(NetworkLoggerStream(sessionId: id, kind: "ping", direction: fromApp ? .outgoing : .incoming, payloadByteCount: data.count))
        case .pong:
            say(NetworkLoggerStream(sessionId: id, kind: "pong", direction: fromApp ? .outgoing : .incoming, payloadByteCount: data.count))
        case .connectionClose:
            let code = data.count >= 2 ? Int(data[0]) << 8 | Int(data[1]) : nil
            let reason = data.count > 2 ? String(decoding: data[2...], as: UTF8.self) : nil
            if !closeSaid {
                closeSaid = true
                say(NetworkLoggerStream(sessionId: id, kind: .disconnected, code: code, reason: reason, metadata: ["closedBy": fromApp ? "app" : "backend"]))
            }
        default:
            break
        }
    }

    private func message(opcode: WebSocketOpcode, data: [UInt8], fromApp: Bool) {
        let direction: NetworkLoggerStreamDirection = fromApp ? .outgoing : .incoming
        if let centrifugo, let events = fromApp ? centrifugo.commands(data) : centrifugo.replies(data) {
            for event in events {
                say(NetworkLoggerStream(sessionId: id, subprotocol: subprotocol, kind: event.kind, direction: event.kind == .connected || event.kind == .subscribed ? nil : direction,
                                        channel: event.channel, payloadPreview: event.payload.map(clip), payloadEncoding: event.payloadEncoding,
                                        payloadByteCount: data.count, code: event.code, reason: event.reason, metadata: event.metadata))
            }
            return
        }
        let preview = Self.preview(data, text: opcode == .text, bodies: server.configuration.bodies)
        say(NetworkLoggerStream(sessionId: id, subprotocol: subprotocol, kind: .message, direction: direction,
                                payloadPreview: preview.text.map(clip), payloadEncoding: preview.encoding, payloadByteCount: data.count))
    }

    static func preview(_ data: [UInt8], text: Bool, bodies: ProxyBodies) -> (text: String?, encoding: String?) {
        if let string = String(bytes: data, encoding: .utf8), text || !string.contains("\0") {
            if var value = try? ProtoJSONValue.parse(string) {
                if bodies.redactBodies { value = value.redactingKeys(where: bodies.isSensitiveKey) }
                return (value.rendered(pretty: true), nil)
            }
            return (string, nil)
        }
        return (Data(data.prefix(bodies.previewBytes)).base64EncodedString(), "base64")
    }

    private func clip(_ text: String) -> String {
        let limit = server.configuration.bodies.previewBytes
        guard text.utf8.count > limit else { return text }
        return String(text.utf8.prefix(limit)).map { $0 + "\n…" } ?? text
    }

    func say(_ stream: NetworkLoggerStream, error: String? = nil) {
        var stream = stream
        stream.sequence = sequence
        if stream.subprotocol == nil { stream.subprotocol = subprotocol }
        sequence += 1
        let since = stream.kind == .disconnected || stream.kind == .error ? connectedAt : nil
        server.recorder.websocket(connection, url: url, path: path, headers: [], stream: stream, since: since, error: error)
    }

    private func ended(reason: String) {
        guard !closed else { return }
        closed = true
        server.streams.remove(id)
        if !closeSaid {
            closeSaid = true
            say(NetworkLoggerStream(sessionId: id, kind: .error, reason: reason), error: reason)
        }
    }

    // MARK: From the API

    /// A message from SimTool, to the app (`in`) or to the backend (`out`).
    func send(_ data: [UInt8], text: Bool, toApp: Bool, source: String = "injected") throws {
        guard !closed else { throw SimToolError("The socket has closed") }
        let frame = WebSocketFrame(fin: true, opcode: text ? .text : .binary, maskKey: toApp ? nil : .random(), data: client.allocator.buffer(bytes: data))
        let busy = toApp ? fromBackend != nil : fromApp != nil
        if busy {
            if toApp { waitingToApp.append(frame) } else { waitingToBackend.append(frame) }
        } else {
            (toApp ? client : upstream).writeAndFlush(frame, promise: nil)
        }
        // Read as the frames that pass are, whichever way it goes.
        let direction: NetworkLoggerStreamDirection = toApp ? .incoming : .outgoing
        if let centrifugo, let events = toApp ? centrifugo.replies(data) : centrifugo.commands(data) {
            for event in events {
                say(NetworkLoggerStream(sessionId: id, subprotocol: subprotocol, kind: event.kind, direction: direction, channel: event.channel,
                                        payloadPreview: event.payload.map(clip), payloadEncoding: event.payloadEncoding, payloadByteCount: data.count,
                                        code: event.code, reason: event.reason, metadata: event.metadata.merging(["simtool": source]) { $1 }))
            }
            return
        }
        let preview = Self.preview(data, text: text, bodies: server.configuration.bodies)
        say(NetworkLoggerStream(sessionId: id, subprotocol: subprotocol, kind: .message, direction: direction, payloadPreview: preview.text.map(clip),
                                payloadEncoding: preview.encoding, payloadByteCount: data.count, metadata: ["simtool": source]))
    }

    private func flushWaiting(toApp: Bool) {
        let frames = toApp ? waitingToApp : waitingToBackend
        guard !frames.isEmpty else { return }
        if toApp { waitingToApp.removeAll() } else { waitingToBackend.removeAll() }
        for frame in frames { (toApp ? client : upstream).write(frame, promise: nil) }
        (toApp ? client : upstream).flush()
    }

    /// A publication on a Centrifugo channel, to the app — without an offset.
    func publish(channel: String, data: [UInt8], tags: [String: String]) throws {
        guard let centrifugo else { throw SimToolError("This socket does not speak Centrifugo's protocol") }
        let frame = try Centrifugo.publication(channel: channel, data: data, tags: tags, json: centrifugo.json)
        try send(frame, text: centrifugo.json, toApp: true)
    }

    /// A close frame to the app with this code; the backend's side closes.
    func close(code: Int, reason: String?) throws {
        guard !closed else { throw SimToolError("The socket has closed") }
        var payload = [UInt8(code >> 8 & 0xFF), UInt8(code & 0xFF)]
        payload += Array((reason ?? "").utf8)
        closeSaid = true
        say(NetworkLoggerStream(sessionId: id, kind: .disconnected, code: code, reason: reason, metadata: ["simtool": "closed"]))
        let frame = WebSocketFrame(fin: true, opcode: .connectionClose, data: client.allocator.buffer(bytes: payload))
        let upstream = upstream
        client.writeAndFlush(frame).whenComplete { _ in upstream.close(promise: nil) }
    }

    /// Both connections dropped without a close frame, as a failing network would.
    func drop() throws {
        guard !closed else { throw SimToolError("The socket has closed") }
        closeSaid = true
        say(NetworkLoggerStream(sessionId: id, kind: .error, reason: "dropped through SimTool", metadata: ["simtool": "dropped"]), error: "dropped through SimTool")
        client.close(promise: nil)
        upstream.close(promise: nil)
    }
}

/// One side of a WebSocket: its frames to the session.
final class WebSocketSide: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    private let session: WebSocketSession
    private let isApp: Bool

    init(session: WebSocketSession, isApp: Bool) {
        self.session = session
        self.isApp = isApp
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        session.frame(unwrapInboundIn(data), fromApp: isApp)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

extension ProxyServer {
    /// A message from SimTool into a WebSocket: to the app (`toApp`) or to the backend.
    public func send(session: String, data: Data, text: Bool, toApp: Bool) async throws {
        try await streams.perform(session, as: WebSocketSession.self) { try $0.send(Array(data), text: text, toApp: toApp) }
    }

    /// A publication on a Centrifugo channel, to the app.
    public func publish(session: String, channel: String, data: Data, tags: [String: String]) async throws {
        try await streams.perform(session, as: WebSocketSession.self) { try $0.publish(channel: channel, data: Array(data), tags: tags) }
    }

    /// Closes a WebSocket toward the app with a code; the backend's side closes.
    public func close(session: String, code: Int, reason: String?) async throws {
        try await streams.perform(session, as: WebSocketSession.self) { try $0.close(code: code, reason: reason) }
    }

    /// Drops a WebSocket without a close frame.
    public func drop(session: String) async throws {
        try await streams.perform(session, as: WebSocketSession.self) { try $0.drop() }
    }
}
