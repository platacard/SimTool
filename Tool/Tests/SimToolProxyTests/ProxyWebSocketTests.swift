import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket
import SimToolCore
import SimToolNetworkLogger
@testable import SimToolProxy
import XCTest

// MARK: - A backend on HTTP/1.1

/// What the HTTP/1.1 backend saw of the upgrades it took.
final class UpgradeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var heads: [HTTPRequestHead] = []
    func append(_ head: HTTPRequestHead) { lock.withLock { heads.append(head) } }
    var all: [HTTPRequestHead] { lock.withLock { heads } }
}

/// HTTP/1.1 with TLS: `GET /h1/json` answers JSON; `/ws` is an echo
/// WebSocket that greets first; `/connection/websocket` speaks a little of
/// Centrifugo's protobuf protocol (connect, subscribe, then a publication).
final class H1Backend {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let channel: Channel
    let upgrades = UpgradeLog()
    /// The plain requests it answered, as they reached it.
    let requests = UpgradeLog()
    var port: Int { channel.localAddress?.port ?? 0 }

    init(certificates: TestCertificates) throws {
        var tls = TLSConfiguration.makeServerConfiguration(certificateChain: certificates.backendChain.map { .certificate($0) }, privateKey: .privateKey(certificates.backendKey))
        tls.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: tls)
        let upgrades = upgrades, requests = requests
        channel = try ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
                    let upgrader = NIOWebSocketServerUpgrader(
                        maxFrameSize: 1 << 20,
                        automaticErrorHandling: true,
                        shouldUpgrade: { channel, head in
                            upgrades.append(head)
                            var headers = HTTPHeaders()
                            if let wanted = head.headers.first(name: "sec-websocket-protocol") { headers.add(name: "Sec-WebSocket-Protocol", value: wanted) }
                            return channel.eventLoop.makeSucceededFuture(headers)
                        },
                        upgradePipelineHandler: { channel, head in
                            channel.pipeline.addHandler(head.uri.hasSuffix("/connection/websocket") ? CentrifugoBackendHandler() as ChannelHandler : EchoWebSocketHandler())
                        }
                    )
                    let plain = PlainHTTPHandler(log: requests)
                    // An upgraded connection carries frames: the HTTP handler goes.
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(withServerUpgrade: (upgraders: [upgrader], completionHandler: { context in
                        context.pipeline.syncOperations.removeHandler(plain, promise: nil)
                    }))
                    try channel.pipeline.syncOperations.addHandler(plain)
                }
            }
            .bind(host: "127.0.0.1", port: 0).wait()
    }

    func stop() {
        try? channel.close().wait()
        try? group.syncShutdownGracefully()
    }
}

final class PlainHTTPHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private var head: HTTPRequestHead?
    private let log: UpgradeLog?

    init(log: UpgradeLog? = nil) { self.log = log }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head):
            self.head = head
            log?.append(head)
        case .body: break
        case .end:
            let body = Array(#"{"path":"\#(head?.uri ?? "")","token":"secret-value"}"#.utf8)
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/json")
            headers.add(name: "Content-Length", value: String(body.count))
            let closes = head?.headers[canonicalForm: "connection"].contains { $0.lowercased() == "close" } == true
            if closes { headers.add(name: "Connection", value: "close") }
            context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))), promise: nil)
            context.write(wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(bytes: body)))), promise: nil)
            // `Connection: close`: the answer ends with the connection.
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in if closes { context.close(promise: nil) } }
        }
    }
}

final class EchoWebSocketHandler: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    func handlerAdded(context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: context.channel.allocator.buffer(string: "hello"))), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text:
            let text = String(buffer: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: context.channel.allocator.buffer(string: "echo: " + text))), promise: nil)
        case .connectionClose:
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .connectionClose, data: frame.unmaskedData))).whenComplete { _ in context.close(promise: nil) }
        default:
            break
        }
    }
}

/// Connect and subscribe answered; a publication with an offset follows a subscribe.
final class CentrifugoBackendHandler: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.opcode == .binary, let pool = Centrifugo.pool, let commands = Centrifugo.split(Array(frame.unmaskedData.readableBytesView)) else { return }
        var out: [UInt8] = []
        for bytes in commands {
            guard let command = try? ProtoJSON.decode(Data(bytes), messageType: Centrifugo.commandType, pool: pool) else { continue }
            let id = command["id"] ?? .number("0")
            if command["connect"] != nil {
                out += reply(.object([("id", id), ("connect", .object([("client", .string("client-1")), ("version", .string("test")), ("ping", .number("25")), ("pong", .bool(true))]))]), pool)
            } else if let subscribe = command["subscribe"] {
                out += reply(.object([("id", id), ("subscribe", .object([("recoverable", .bool(true)), ("offset", .string("4"))]))]), pool)
                let channel = subscribe["channel"] ?? .string("")
                out += reply(.object([("push", .object([("channel", channel), ("pub", .object([("data", .string(Data(#"{"text":"from the server"}"#.utf8).base64EncodedString())), ("offset", .string("5"))]))]))]), pool)
            }
        }
        if !out.isEmpty {
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .binary, data: context.channel.allocator.buffer(bytes: out))), promise: nil)
        }
    }

    private func reply(_ value: ProtoJSONValue, _ pool: DescriptorPool) -> [UInt8] {
        Centrifugo.delimited(Array((try? ProtoJSON.encode(value, messageType: Centrifugo.replyType, pool: pool)) ?? Data()))
    }
}

// MARK: - The app's side

final class FrameCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    private let lock = NSLock()
    private var frames: [WebSocketFrame] = []
    private var closed = false

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        lock.withLock { frames.append(frame) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        lock.withLock { closed = true }
    }

    var all: [WebSocketFrame] { lock.withLock { frames } }
    var isClosed: Bool { lock.withLock { closed } }

    func wait(seconds: Double = 10, until predicate: ([WebSocketFrame]) -> Bool) -> [WebSocketFrame] {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !predicate(all) { Thread.sleep(forTimeInterval: 0.02) }
        return all
    }
}

final class HTTPResponseCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    private let done: EventLoopPromise<(HTTPResponseHead, [UInt8])>
    private var head: HTTPResponseHead?
    private var body: [UInt8] = []

    init(done: EventLoopPromise<(HTTPResponseHead, [UInt8])>) { self.done = done }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .head(head): self.head = head
        case let .body(buffer): body += buffer.readableBytesView
        case .end: if let head { done.succeed((head, body)) }
        }
    }
}

final class ProxyWebSocketTests: XCTestCase {
    private var certificates: TestCertificates!
    private var backend: H1Backend!
    private var proxy: ProxyServer!
    private var sink: RecordSink!
    private var rules: MockRuleRegistry!
    private let token = "test-token-0123456789"

    override func setUp() async throws {
        certificates = try await TestCertificates.make()
        backend = try H1Backend(certificates: certificates)
        sink = RecordSink()
        rules = MockRuleRegistry()
        var configuration = ProxyConfiguration(patterns: InterceptPatterns([testHost]), token: token, authority: certificates.interception)
        configuration.additionalTrustRoots = [try certificates.backendRoot()]
        configuration.connectAddress = { _ in "127.0.0.1" }
        let sink = sink!, rules = rules!
        proxy = ProxyServer(configuration: configuration) { sink.append($0) }
        proxy.mocks = MockEngine(rules: { rules.list(since: nil).rules })
        try proxy.start()
    }

    override func tearDown() {
        proxy?.stop()
        backend?.stop()
        certificates?.remove()
    }

    /// TLS with HTTP/1.1 through the proxy, trusting its authority.
    private func tunnel(_ client: TestClient) throws -> Channel {
        let (channel, status) = try client.connect(proxyPort: proxy.port, target: "\(testHost):\(backend.port)", token: token)
        XCTAssertEqual(status, "HTTP/1.1 200 Connection Established")
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.trustRoots = .certificates([try certificates.interceptionRoot()])
        tls.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: tls)
        try channel.eventLoop.submit { try channel.pipeline.syncOperations.addHandler(try NIOSSLClientHandler(context: context, serverHostname: testHost)) }.wait()
        return channel
    }

    private func get(_ path: String, headers: [(String, String)] = []) throws -> (HTTPResponseHead, [UInt8]) {
        let client = TestClient()
        defer { client.close() }
        let channel = try tunnel(client)
        let done = channel.eventLoop.makePromise(of: (HTTPResponseHead, [UInt8]).self)
        try channel.eventLoop.submit {
            try channel.pipeline.syncOperations.addHTTPClientHandlers()
            try channel.pipeline.syncOperations.addHandler(HTTPResponseCollector(done: done))
        }.wait()
        var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path)
        head.headers.add(name: "Host", value: testHost)
        for (name, value) in headers { head.headers.add(name: name, value: value) }
        channel.write(HTTPClientRequestPart.head(head), promise: nil)
        try channel.writeAndFlush(HTTPClientRequestPart.end(nil)).wait()
        return try waitFor(done.futureResult)
    }

    /// A WebSocket through the proxy, upgraded, its frames collected.
    private func socket(_ client: TestClient, path: String, subprotocol: String? = nil) throws -> (Channel, FrameCollector) {
        let channel = try tunnel(client)
        let collector = FrameCollector()
        let upgraded = channel.eventLoop.makePromise(of: Void.self)
        let upgrader = NIOWebSocketClientUpgrader(requestKey: "dGhlIHNhbXBsZSBub25jZQ==", maxFrameSize: 1 << 20, automaticErrorHandling: false) { channel, _ in
            channel.pipeline.addHandler(collector).map { upgraded.succeed(()) }
        }
        try channel.eventLoop.submit {
            try channel.pipeline.syncOperations.addHTTPClientHandlers(withClientUpgrade: (upgraders: [upgrader], completionHandler: { _ in }))
        }.wait()
        var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: path)
        head.headers.add(name: "Host", value: testHost)
        head.headers.add(name: "Sec-WebSocket-Extensions", value: "permessage-deflate; client_max_window_bits")
        if let subprotocol { head.headers.add(name: "Sec-WebSocket-Protocol", value: subprotocol) }
        head.headers.add(name: "Authorization", value: "Bearer secret")
        channel.write(HTTPClientRequestPart.head(head), promise: nil)
        try channel.writeAndFlush(HTTPClientRequestPart.end(nil)).wait()
        try waitFor(upgraded.futureResult)
        return (channel, collector)
    }

    private func texts(_ frames: [WebSocketFrame]) -> [String] {
        frames.filter { $0.opcode == .text }.map { String(buffer: $0.unmaskedData) }
    }

    private func openSession() async throws -> String {
        for _ in 0..<100 {
            if let open = proxy.openStreams.first(where: { $0.kind == "websocket" }) { return open.session }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestTimeout()
    }

    // MARK: HTTP/1.1

    func testAnHTTP1RequestIsDecryptedAndLogged() throws {
        let (head, body) = try get("/h1/json?token=abc")
        XCTAssertEqual(head.status, .ok)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"path":"/h1/json?token=abc","token":"secret-value"}"#)
        let event = try XCTUnwrap(sink.wait { $0.contains { $0.networkProtocol == .http } }.first { $0.networkProtocol == .http })
        XCTAssertEqual(event.rawMetadata["httpVersion"], .string("1.1"))
        XCTAssertEqual(event.request.path, "/h1/json")
        XCTAssertEqual(event.request.url, "https://\(testHost)/h1/json?token=<redacted>")
        XCTAssertTrue(event.response?.bodyPreview?.contains("<redacted>") == true)
        XCTAssertNil(event.rawMetadata["responseBase64"], "a body with a secret hidden keeps no bytes")
        guard case let .object(timing)? = event.rawMetadata["timing"] else { return XCTFail("no timing") }
        XCTAssertNotNil(timing["clientTLSMs"], "the first call on the connection carries the app's handshake, as on HTTP/2")
    }

    /// `passthrough` with a delay holds the backend's answer back; a backend
    /// that ends it by closing (`Connection: close`) does not lose it.
    func testAHeldBackAnswerOutlivesTheBackendClosingAfterIt() throws {
        let created = rules.add(MockRuleDraft(match: MockMatch(method: "/h1/*", httpMethod: "GET"), response: MockResponse(kind: .success, passthrough: true), delayMs: 600))
        let started = Date()
        let (head, body) = try get("/h1/held", headers: [("Connection", "close")])
        XCTAssertEqual(head.status, .ok)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.55)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"path":"/h1/held","token":"secret-value"}"#)
        let event = try XCTUnwrap(sink.wait { $0.contains { $0.networkProtocol == .http } }.first { $0.networkProtocol == .http })
        XCTAssertNil(event.error)
        XCTAssertEqual(event.response?.statusCode, 200)
        XCTAssertTrue(event.mocked, "the rule held it: the row says so")
        XCTAssertEqual(event.mockRuleId, created.id)
    }

    /// A `passthrough` rule's headers on HTTP/1.1: the backend gets them,
    /// names as the rule gives them; the app gets the backend's answer; a
    /// request the rule no longer matches goes on as the app sent it.
    func testAnHTTP1RequestGoesOnWithTheRulesHeaders() throws {
        let rule = rules.add(MockRuleDraft(
            match: MockMatch(method: "/h1/*", httpMethod: "GET"),
            response: MockResponse(kind: .success, passthrough: true, requestHeaders: ["X-Device-Model": "iPhone 17 Pro"], removeRequestHeaders: ["x-debug"])
        ))
        let (head, body) = try get("/h1/json", headers: [("x-device-model", "iPhone Duo"), ("X-Debug", "1"), ("Accept", "application/json")])
        XCTAssertEqual(head.status, .ok)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"path":"/h1/json","token":"secret-value"}"#, "the backend's own answer")
        let sent = try XCTUnwrap(backend.requests.all.last).headers
        XCTAssertEqual(sent[canonicalForm: "x-device-model"], ["iPhone 17 Pro"], "replaced, not added beside the app's")
        XCTAssertTrue(sent.contains { $0.name == "X-Device-Model" }, "the name as the rule gives it")
        XCTAssertEqual(sent[canonicalForm: "x-debug"], [], "dropped")
        XCTAssertEqual(sent.first(name: "accept"), "application/json")
        XCTAssertEqual(sent.first(name: "host"), testHost)
        let event = try XCTUnwrap(sink.wait { $0.contains { $0.networkProtocol == .http } }.first { $0.networkProtocol == .http })
        XCTAssertEqual(event.request.headers["x-device-model"], "iPhone 17 Pro")
        XCTAssertNil(event.request.headers["x-debug"])
        XCTAssertEqual(event.rawMetadata["rewrittenHeaders"], .object([
            "x-device-model": .object(["from": .string("iPhone Duo"), "to": .string("iPhone 17 Pro")]),
            "x-debug": .object(["from": .string("1"), "to": .null]),
        ]))
        XCTAssertEqual(event.mockRuleId, rule.id)

        // Another path: the rule does not match it.
        _ = try get("/other", headers: [("x-device-model", "iPhone Duo")])
        XCTAssertEqual(backend.requests.all.last?.headers.first(name: "x-device-model"), "iPhone Duo")
        // The rule gone: as the app sent it.
        rules.remove(id: rule.id)
        _ = try get("/h1/json", headers: [("x-device-model", "iPhone Duo"), ("X-Debug", "1")])
        XCTAssertEqual(backend.requests.all.last?.headers.first(name: "x-device-model"), "iPhone Duo")
        XCTAssertEqual(backend.requests.all.last?.headers.first(name: "x-debug"), "1")
        let events = sink.wait { $0.filter { $0.networkProtocol == .http }.count >= 3 }.filter { $0.networkProtocol == .http }
        XCTAssertEqual(events.count, 3)
        XCTAssertNil(events.last?.rawMetadata["rewrittenHeaders"])
        XCTAssertNil(events[1].rawMetadata["rewrittenHeaders"])
    }

    func testAnHTTP1RuleAnswersInTheBackendsPlace() throws {
        rules.add(MockRuleDraft(match: MockMatch(method: "/h1/*", httpMethod: "GET"), response: MockResponse(kind: .success, bodyJSON: #"{"mocked":true}"#, httpStatus: 418)))
        let (head, body) = try get("/h1/json")
        XCTAssertEqual(head.status.code, 418)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"mocked":true}"#)
        XCTAssertTrue(sink.wait { $0.contains(where: \.mocked) }.contains(where: \.mocked))
    }

    // MARK: WebSocket

    /// An upgrade that does not switch ends the session it opened, with why.
    func testARefusedUpgradeEndsItsSession() throws {
        let rule = rules.add(MockRuleDraft(match: MockMatch(method: "/socket", httpMethod: "GET"), response: MockResponse(kind: .success, httpStatus: 503)))
        let (head, _) = try get("/socket", headers: [("Connection", "Upgrade"), ("Upgrade", "websocket"), ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="), ("Sec-WebSocket-Version", "13")])
        XCTAssertEqual(head.status.code, 503)
        let events = sink.wait { $0.contains { $0.stream?.kind == .error } }.filter { $0.stream != nil }
        XCTAssertEqual(events.map(\.stream!.kind), [.connecting, .error])
        XCTAssertEqual(Set(events.map(\.stream!.sessionId)).count, 1)
        XCTAssertEqual(events.last?.stream?.code, 503)
        XCTAssertEqual(events.last?.stream?.reason, "mock \(rule.id) answered 503 instead of switching to WebSocket")
    }

    func testAWebSocketIsLoggedFrameByFrameWithoutCompression() async throws {
        let client = TestClient()
        defer { client.close() }
        let (channel, frames) = try socket(client, path: "/ws?token=abc")
        _ = frames.wait { texts($0).contains("hello") }
        try await channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: channel.allocator.buffer(string: "ping me"))).get()
        XCTAssertTrue(texts(frames.wait { texts($0).contains("echo: ping me") }).contains("echo: ping me"))
        XCTAssertNil(backend.upgrades.all.first?.headers.first(name: "sec-websocket-extensions"), "no extension reaches the backend")

        let session = try await openSession()
        // SimTool's own messages, both ways.
        try await proxy.send(session: session, data: Data("from SimTool".utf8), text: true, toApp: true)
        try await proxy.send(session: session, data: Data("to the backend".utf8), text: true, toApp: false)
        XCTAssertTrue(texts(frames.wait { texts($0).contains("echo: to the backend") }).contains("from SimTool"))

        try await proxy.close(session: session, code: 4001, reason: "test")
        _ = frames.wait { $0.contains { $0.opcode == .connectionClose } }
        let close = try XCTUnwrap(frames.all.first { $0.opcode == .connectionClose })
        XCTAssertEqual(Array(close.unmaskedData.readableBytesView.prefix(2)), [0x0F, 0xA1])

        let events = sink.wait { $0.contains { $0.stream?.kind == .disconnected } }.filter { $0.networkProtocol == .websocket }
        XCTAssertEqual(events.first?.stream?.kind, .connecting)
        XCTAssertEqual(events.dropFirst().first?.stream?.kind, .connected, "the 101 opens the session")
        XCTAssertEqual(events.dropFirst().first?.stream?.metadata["upgrade"]?.lowercased(), "websocket")
        XCTAssertEqual(events.first?.request.headers["authorization"], "<redacted>")
        XCTAssertEqual(events.first?.request.url, "wss://\(testHost)/ws?token=<redacted>")
        let messages = events.filter { $0.stream?.kind == .message }
        XCTAssertEqual(messages.compactMap { $0.stream?.payloadPreview }, ["hello", "ping me", "echo: ping me", "from SimTool", "to the backend", "echo: to the backend"])
        XCTAssertEqual(messages.filter { $0.stream?.metadata["simtool"] == "injected" }.count, 2)
        XCTAssertEqual(events.last?.stream?.code, 4001)
        XCTAssertEqual(Set(events.compactMap { $0.stream?.sessionId }).count, 1)
    }

    func testADroppedSocketClosesWithoutACloseFrame() async throws {
        let client = TestClient()
        defer { client.close() }
        let (_, frames) = try socket(client, path: "/ws")
        _ = frames.wait { texts($0).contains("hello") }
        try await proxy.drop(session: try await openSession())
        _ = frames.wait { _ in frames.isClosed }
        XCTAssertTrue(frames.isClosed)
        XCTAssertFalse(frames.all.contains { $0.opcode == .connectionClose })
    }

    // MARK: Centrifugo

    private func command(_ value: ProtoJSONValue) throws -> WebSocketFrame {
        let pool = try XCTUnwrap(Centrifugo.pool)
        let bytes = Centrifugo.delimited(Array(try ProtoJSON.encode(value, messageType: Centrifugo.commandType, pool: pool)))
        return WebSocketFrame(fin: true, opcode: .binary, maskKey: .random(), data: ByteBuffer(bytes: bytes))
    }

    private func replies(_ frames: [WebSocketFrame]) -> [ProtoJSONValue] {
        frames.filter { $0.opcode == .binary }.flatMap { frame in
            (Centrifugo.split(Array(frame.unmaskedData.readableBytesView)) ?? []).compactMap { try? ProtoJSON.decode(Data($0), messageType: Centrifugo.replyType, pool: Centrifugo.pool!) }
        }
    }

    func testCentrifugoIsReadAndTakesAPublication() async throws {
        let client = TestClient()
        defer { client.close() }
        let (channel, frames) = try socket(client, path: "/centrifugo/connection/websocket", subprotocol: "centrifuge-protobuf")
        try await channel.writeAndFlush(try command(.object([("id", .number("1")), ("connect", .object([("token", .string("jwt-secret")), ("name", .string("ios"))]))]))).get()
        try await channel.writeAndFlush(try command(.object([("id", .number("2")), ("subscribe", .object([("channel", .string("chat:1")), ("token", .string("sub-secret"))]))]))).get()
        _ = frames.wait { self.replies($0).count >= 3 }

        let session = try await openSession()
        XCTAssertEqual(proxy.openStreams.first?.subprotocol, "centrifuge-protobuf")
        try await proxy.publish(session: session, channel: "chat:1", data: Data(#"{"text":"from SimTool"}"#.utf8), tags: ["kind": "test"])
        let all = replies(frames.wait { self.replies($0).count >= 4 })
        let injected = try XCTUnwrap(all.last?["push"]?["pub"])
        XCTAssertEqual(all.last?["push"]?["channel"], .string("chat:1"))
        XCTAssertNil(injected["offset"], "no offset: the app's place in the channel stays")
        XCTAssertEqual(injected["data"]?.stringValue.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) }, #"{"text":"from SimTool"}"#)

        let events = sink.wait { $0.filter { $0.stream?.kind == "publication" }.count >= 2 }.filter { $0.networkProtocol == .websocket }
        let kinds = events.compactMap { $0.stream?.kind.rawValue }
        XCTAssertTrue(kinds.contains("connect") && kinds.contains("connected") && kinds.contains("subscribing") && kinds.contains("subscribed"), "\(kinds)")
        XCTAssertEqual(events.filter { $0.stream?.kind == .connected }.count, 1, "Centrifugo's connect reply alone opens the session")
        let connected = try XCTUnwrap(events.first { $0.stream?.kind == .connected })
        XCTAssertEqual(connected.stream?.metadata["client"], "client-1")
        let connect = try XCTUnwrap(events.first { $0.stream?.kind == "connect" })
        XCTAssertFalse(connect.stream?.payloadPreview?.contains("jwt-secret") ?? true, "tokens are hidden")
        let subscribed = try XCTUnwrap(events.first { $0.stream?.kind == .subscribed })
        XCTAssertEqual(subscribed.stream?.channel, "chat:1")
        let publications = events.filter { $0.stream?.kind == "publication" }
        XCTAssertEqual(publications.first?.stream?.metadata["offset"], "5")
        XCTAssertTrue(publications.first?.stream?.payloadPreview?.contains("from the server") == true)
        XCTAssertEqual(publications.last?.stream?.metadata["simtool"], "injected")
        XCTAssertEqual(publications.last?.stream?.metadata["tag.kind"], "test")

        // A frame sent to the backend reads as the app's commands do: an empty command is a pong.
        try await proxy.send(session: session, data: Data(Centrifugo.delimited([])), text: false, toApp: false)
        let sent = try XCTUnwrap(sink.wait { $0.contains { $0.stream?.metadata["simtool"] == "injected" && $0.stream?.direction == .outgoing } }
            .first { $0.stream?.metadata["simtool"] == "injected" && $0.stream?.direction == .outgoing })
        XCTAssertEqual(sent.stream?.kind, "pong")
    }
}
