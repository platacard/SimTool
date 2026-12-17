import Foundation
import NIOCore
import NIOHTTP2
import NIOPosix
import NIOSSL
import NIOTLS
import SimToolCore
import SimToolNetworkLogger

/// What the proxy is told as it starts.
public struct ProxyConfiguration: Sendable {
    /// The hosts it decrypts (`network.intercept`); empty: none, every
    /// connection goes through as it is.
    public var patterns: InterceptPatterns
    /// The Basic password an app must carry: what SimTool gave the apps it launched.
    public var token: String
    /// What signs the hosts' certificates; nil: nothing is decrypted.
    public var authority: InterceptionAuthority?
    public var bodies: ProxyBodies
    /// WebSocket paths read with a protocol's decoder (`network.websocket`).
    public var websocketDecoders: [ProjectNetworkConfig.WebSocketDecoder] = []
    /// Roots a backend's certificate may chain to beyond this Mac's trust —
    /// for tests that run their own backend. The product never sets them.
    var additionalTrustRoots: [NIOSSLCertificate] = []
    /// How long the backend may take to answer the proxy's PING before the
    /// app's connection is closed.
    var upstreamPingTimeout: TimeAmount = .seconds(10)
    /// How long the proxy tries to reach a backend — every address the
    /// host has — before the app is answered 504.
    var connectTimeout: TimeAmount = .seconds(15)
    /// How long the backend may take to finish TLS with the proxy before the
    /// app's connection is closed and the attempt is logged as failed.
    var upstreamTLSTimeout: TimeAmount = .seconds(10)
    /// Where a host is reached — for tests, whose backend is on loopback
    /// under a name. The product reaches every host by its name and never
    /// this Mac's loopback.
    var connectAddress: (@Sendable (String) -> String)?
    /// Where a host's addresses come from — for tests, whose DNS can name an
    /// address that never answers. The product asks the system.
    var resolver: (@Sendable (EventLoop) -> any Resolver & Sendable)?

    public init(patterns: InterceptPatterns, token: String, authority: InterceptionAuthority?, bodies: ProxyBodies = ProxyBodies()) {
        self.patterns = patterns
        self.token = token
        self.authority = authority
        self.bodies = bodies
    }
}

/// SimTool's proxy: an HTTP CONNECT proxy on this Mac's loopback for the
/// apps SimTool launches — in the simulator directly, on a physical device
/// behind the network door's TLS.
///
/// A connection to a host the project names in `network.intercept` is
/// decrypted: the proxy reads the app's ClientHello, opens TLS to the backend
/// itself with the app's own ALPN offer and the Mac's normal certificate
/// checks, then answers the app with a certificate of SimTool's interception
/// authority and the protocol the backend chose. HTTP/2 is ended on both
/// sides and every request goes stream to stream, logged as it passes. Any
/// other connection — and one the proxy cannot decrypt — goes through as it
/// is: a tunnel, logged by its host and size.
public final class ProxyServer: @unchecked Sendable {
    public let configuration: ProxyConfiguration
    public let policy: InterceptPolicy
    let recorder: ExchangeRecorder
    let leafs: LeafContexts?
    private let group: MultiThreadedEventLoopGroup
    private let lock = NSLock()
    private var serverChannel: Channel?
    private var upstreamContexts: [String: NIOSSLContext] = [:]
    private var _port: UInt16 = 0
    /// Hears each connection that came with the token, by the launch it
    /// named (the user name of its `SIMTOOL_PROXY_URL`).
    public var connected: (@Sendable (_ launchLabel: String?, _ host: String) -> Void)?
    /// Told once when a host leaves decryption.
    public var degraded: (@Sendable (_ host: String, _ reason: String) -> Void)?
    /// The mock rules, as the server holds them; nil: every request goes to
    /// the backend.
    public var mocks: MockEngine?
    /// The gRPC streams open now, for the API to write into, end or cut.
    let streams = StreamRegistry()
    /// The pictures among recent bodies, whole, for the viewer to show.
    public var images: KeptImages { recorder.images }

    public init(configuration: ProxyConfiguration, threads: Int = 2, deliver: @escaping @Sendable ([ProxyRecord]) -> Void) {
        self.configuration = configuration
        self.policy = InterceptPolicy(patterns: configuration.patterns)
        self.recorder = ExchangeRecorder(bodies: configuration.bodies, deliver: deliver)
        self.leafs = configuration.authority.map(LeafContexts.init)
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: max(1, threads))
    }

    public var port: UInt16 { lock.withLock { _port } }

    /// Opens the proxy on 127.0.0.1 and a port of its own.
    @discardableResult
    public func start() throws -> UInt16 {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelInitializer { [self] channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ProxyFrontHandler(server: self))
                }
            }
        let channel = try bootstrap.bind(host: "127.0.0.1", port: 0).wait()
        let port = UInt16(channel.localAddress?.port ?? 0)
        lock.withLock {
            serverChannel = channel
            _port = port
        }
        DebugLog.info("proxy", "proxy listening on 127.0.0.1:\(port)\(configuration.patterns.isEmpty ? " (nothing decrypted)" : ", decrypting " + configuration.patterns.patterns.joined(separator: ", "))")
        return port
    }

    public func stop() {
        let channel = lock.withLock { () -> Channel? in
            defer { serverChannel = nil }
            return serverChannel
        }
        try? channel?.close().wait()
        try? group.syncShutdownGracefully()
        recorder.drain()
    }

    /// Delivers what was recorded so far (tests).
    public func flushEvents() {
        recorder.drain()
    }

    /// Issues the certificates of the exact hosts in the list ahead of the
    /// first connection to them.
    public func warmUp() {
        guard let leafs else { return }
        for pattern in configuration.patterns.patterns where !pattern.hasPrefix("*") {
            leafs.prepare(host: pattern)
        }
    }

    /// The TLS client context for the backend, for one ALPN offer.
    func upstreamContext(protocols: [String]) throws -> NIOSSLContext {
        let key = protocols.joined(separator: ",")
        return try lock.withLock {
            if let context = upstreamContexts[key] { return context }
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.minimumTLSVersion = .tlsv12
            tls.applicationProtocols = protocols
            if !configuration.additionalTrustRoots.isEmpty {
                tls.additionalTrustRoots = [.certificates(configuration.additionalTrustRoots)]
            }
            let context = try NIOSSLContext(configuration: tls)
            upstreamContexts[key] = context
            return context
        }
    }

    /// A host leaves decryption: said in SimTool's log and to the server, once.
    func degrade(_ host: String, reason: String) {
        guard policy.degrade(host, reason: reason) else { return }
        DebugLog.info("proxy", "\(host) is no longer decrypted: \(reason)")
        degraded?(host, reason)
    }
}

/// The certificates the proxy answers apps with, one per host and ALPN, in
/// memory once issued; issuing one goes through `openssl` and takes a moment,
/// so it happens once per host while connections to it wait.
final class LeafContexts: @unchecked Sendable {
    let authority: InterceptionAuthority
    private let lock = NSLock()
    private var contexts: [String: NIOSSLContext] = [:]
    private var waiting: [String: [(Result<NIOSSLContext, Error>) -> Void]] = [:]

    init(authority: InterceptionAuthority) {
        self.authority = authority
    }

    func prepare(host: String) {
        context(host: host, protocols: ["h2"]) { _ in }
    }

    func context(host: String, protocols: [String], on loop: EventLoop) -> EventLoopFuture<(context: NIOSSLContext, issuedMs: Double?)> {
        let promise = loop.makePromise(of: (context: NIOSSLContext, issuedMs: Double?).self)
        let started = Date()
        let cached = context(host: host, protocols: protocols) { result in
            promise.completeWith(result.map { ($0, Date().timeIntervalSince(started) * 1000) })
        }
        if let cached { promise.succeed((cached, nil)) }
        return promise.futureResult
    }

    /// The context when it is ready, else nil and `done` is called once it is.
    @discardableResult
    private func context(host: String, protocols: [String], done: @escaping (Result<NIOSSLContext, Error>) -> Void) -> NIOSSLContext? {
        let key = host + "|" + protocols.joined(separator: ",")
        let (ready, start): (NIOSSLContext?, Bool) = lock.withLock {
            if let ready = contexts[key] { return (ready, false) }
            let first = waiting[key] == nil
            waiting[key, default: []].append(done)
            return (nil, first)
        }
        if let ready { return ready }
        guard start else { return nil }
        let authority = authority
        Task {
            let result: Result<NIOSSLContext, Error>
            do {
                let files = try await authority.leaf(for: host)
                let chain = try NIOSSLCertificate.fromPEMFile(files.certificate.path)
                let key = try NIOSSLPrivateKey(file: files.key.path, format: .pem)
                var tls = TLSConfiguration.makeServerConfiguration(certificateChain: chain.map { .certificate($0) }, privateKey: .privateKey(key))
                tls.minimumTLSVersion = .tlsv12
                tls.applicationProtocols = protocols
                result = .success(try NIOSSLContext(configuration: tls))
            } catch {
                result = .failure(error)
            }
            let waiters: [(Result<NIOSSLContext, Error>) -> Void] = lock.withLock {
                if case let .success(context) = result { contexts[key] = context }
                return waiting.removeValue(forKey: key) ?? []
            }
            for waiter in waiters { waiter(result) }
        }
        return nil
    }
}

// MARK: - A connection from the app

/// The first handler of every connection: reads the CONNECT, checks the
/// token, reaches the backend, and turns the connection into a tunnel or a
/// decrypted bridge.
final class ProxyFrontHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum Phase { case head, connecting, sniffing, upstreamTLS, answering, done }

    /// The most bytes the app may send before its connection is set up.
    static let bufferLimit = 1_048_576
    static let headLimit = 32 * 1024
    /// A connection that is not set up in this long is let go.
    static let setupTimeout: TimeAmount = .seconds(30)

    private let server: ProxyServer
    private var phase = Phase.head
    private var buffer: ByteBuffer?
    private var host = ""
    private var port = 0
    private var label: String?
    private var upstream: Channel?
    /// The backend's address the proxy is connected to.
    private var address: SocketAddress?
    private var startedAt = Date()
    private var timing = ConnectionTiming()
    private var timeout: Scheduled<Void>?
    private var upstreamTLSDeadline: Scheduled<Void>?

    init(server: ProxyServer) {
        self.server = server
    }

    private var connection: ConnectionFacts {
        ConnectionFacts(host: host, port: port, launchLabel: label, httpVersion: "2", address: address?.ipAddress)
    }

    func handlerAdded(context: ChannelHandlerContext) {
        startedAt = Date()
        timeout = context.eventLoop.scheduleTask(in: Self.setupTimeout) { [weak self] in
            guard let self else { return }
            let reason = "Not set up in \(Self.seconds(Self.setupTimeout)) s: SimTool's proxy was waiting for \(self.awaited)"
            switch self.phase {
            case .done:
                return
            case .head:
                // The app never said where to: nothing to log.
                self.closeAll(context)
            case .connecting:
                // Nothing went to the app yet: it is told.
                self.fail(reason)
                self.refuse(context, 504, "Gateway Timeout", reason)
            case .sniffing, .upstreamTLS, .answering:
                self.fail(reason)
                self.closeAll(context)
            }
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        timeout?.cancel()
        upstreamTLSDeadline?.cancel()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        if buffer == nil { buffer = bytes } else { buffer?.writeBuffer(&bytes) }
        guard (buffer?.readableBytes ?? 0) <= Self.bufferLimit else { return closeAll(context) }
        switch phase {
        case .head: readHead(context)
        case .sniffing: sniff(context)
        case .connecting, .upstreamTLS, .answering, .done: break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if phase != .done {
            // The app gave up first — its own timeout, while the proxy was
            // still reaching the backend: said, not lost.
            if phase != .head {
                fail("The app closed the connection after \(Self.seconds(since: startedAt)) s, while SimTool's proxy was waiting for \(awaited)")
            }
            upstream?.close(promise: nil)
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if phase != .head {
            fail("The app's connection failed after \(Self.seconds(since: startedAt)) s (\(error)), while SimTool's proxy was waiting for \(awaited)")
        }
        closeAll(context)
    }

    private func closeAll(_ context: ChannelHandlerContext) {
        phase = .done
        upstreamTLSDeadline?.cancel()
        upstream?.close(promise: nil)
        context.close(promise: nil)
    }

    /// A connection that ends before it is set up is logged as a failed
    /// attempt that says what it waited for — never a silent close. Once:
    /// the connection is over for the proxy from here.
    private func fail(_ reason: String, note: String? = nil) {
        guard phase != .done else { return }
        phase = .done
        DebugLog.write("proxy", "\(ExchangeRecorder.authority(host, port)): \(reason)")
        server.recorder.tunnel(connection, startedAt: startedAt, endedAt: Date(), bytesUp: 0, bytesDown: 0,
                               mode: server.policy.mode(for: host).rawValue, note: note, error: reason)
    }

    /// What the setup is waiting for, in words.
    private var awaited: String {
        let authority = ExchangeRecorder.authority(host, port)
        switch phase {
        case .head: return "the CONNECT"
        case .connecting: return "a connection to \(authority) (every address it has, IPv6 and IPv4)"
        case .sniffing: return "the app's TLS ClientHello"
        case .upstreamTLS: return "TLS from \(authority)" + (address.map { " at \(Self.endpoint($0))" } ?? "")
        case .answering: return "the certificate it answers the app with"
        case .done: return "nothing"
        }
    }

    static func seconds(_ amount: TimeAmount) -> String {
        let value = Double(amount.nanoseconds) / 1e9
        return value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }

    static func seconds(since start: Date) -> String {
        String(format: "%.1f", Date().timeIntervalSince(start))
    }

    /// `1.2.3.4:443`, `[2001:db8::1]:443`.
    static func endpoint(_ address: SocketAddress) -> String {
        guard let ip = address.ipAddress else { return "\(address)" }
        let host = ip.contains(":") ? "[\(ip)]" : ip
        return address.port.map { "\(host):\($0)" } ?? host
    }

    // MARK: The CONNECT

    private func readHead(_ context: ChannelHandlerContext) {
        guard let view = buffer?.readableBytesView else { return }
        let bytes = Array(view)
        guard let end = Self.headEnd(bytes) else {
            if bytes.count > Self.headLimit { refuse(context, 431, "Request Header Fields Too Large", "The request head is too long") }
            return
        }
        buffer?.moveReaderIndex(forwardBy: end)
        let head = String(decoding: bytes[..<end], as: UTF8.self)
        switch ConnectRequest.parse(head, token: server.configuration.token) {
        case let .refuse(status, phrase, reason):
            refuse(context, status, phrase, reason)
        case .unauthorized:
            refuse(context, 407, "Proxy Authentication Required", "The proxy takes the token SimTool gave the app it launched", headers: [("Proxy-Authenticate", "Basic realm=\"SimTool\"")])
        case let .connect(request):
            host = request.host
            port = request.port
            label = request.user
            server.connected?(label, host)
            connectUpstream(context)
        }
    }

    static func headEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for index in 3..<bytes.count where bytes[index] == 10 && bytes[index - 1] == 13 && bytes[index - 2] == 10 && bytes[index - 3] == 13 {
            return index + 1
        }
        return nil
    }

    private func refuse(_ context: ChannelHandlerContext, _ status: Int, _ phrase: String, _ reason: String, headers: [(String, String)] = []) {
        phase = .done
        let body = (try? JSONSerialization.data(withJSONObject: ["error": reason])) ?? Data()
        let extra = headers.map { "\($0.0): \($0.1)\r\n" }.joined()
        let head = "HTTP/1.1 \(status) \(phrase)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\(extra)\r\n"
        var out = context.channel.allocator.buffer(capacity: head.utf8.count + body.count)
        out.writeString(head)
        out.writeBytes(body)
        context.writeAndFlush(wrapOutboundOut(out)).whenComplete { _ in context.close(promise: nil) }
    }

    /// A TCP connection to the backend. Every address the host has is
    /// tried: IPv6 first, IPv4 250 ms later and so on, raced as Happy
    /// Eyeballs (RFC 8305) does — an address whose packets are lost on the
    /// way costs a moment, not the connection. An address the kernel calls
    /// connected though its socket has no peer (`PeerCheck`) costs nothing:
    /// the next one is tried at once.
    private func connectBackend(on loop: EventLoop) -> EventLoopFuture<Channel> {
        let configuration = server.configuration
        var bootstrap = ClientBootstrap(group: loop)
            .connectTimeout(configuration.connectTimeout)
            .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(PeerCheck())
                }
            }
        if let resolver = configuration.resolver {
            bootstrap = bootstrap.resolver(resolver(loop))
        }
        return bootstrap.connect(host: configuration.connectAddress?(host) ?? host, port: port)
    }

    private func connectUpstream(_ context: ChannelHandlerContext) {
        phase = .connecting
        let begun = Date()
        connectBackend(on: context.eventLoop).whenComplete { [self] result in
            guard phase == .connecting, context.channel.isActive else {
                // The app left, or the proxy gave up: said already.
                if case let .success(channel) = result { channel.close(promise: nil) }
                return
            }
            switch result {
            case let .failure(error):
                let authority = ExchangeRecorder.authority(host, port)
                if Self.isTimeout(error) {
                    let reason = "No address of \(authority) answered this Mac in \(Self.seconds(server.configuration.connectTimeout)) s"
                    fail(reason)
                    refuse(context, 504, "Gateway Timeout", reason)
                } else {
                    let reason = "This Mac could not reach \(authority): \(Self.describe(error))"
                    fail(reason)
                    refuse(context, 502, "Bad Gateway", reason)
                }
            case let .success(channel):
                upstream = channel
                address = channel.remoteAddress
                timing.connectMs = Date().timeIntervalSince(begun) * 1000
                var established = context.channel.allocator.buffer(capacity: 39)
                established.writeString("HTTP/1.1 200 Connection Established\r\n\r\n")
                context.writeAndFlush(wrapOutboundOut(established), promise: nil)
                let mode = server.policy.mode(for: host)
                if mode == .mitm, server.leafs != nil {
                    phase = .sniffing
                    sniff(context)
                } else {
                    startTunnel(context, to: channel, mode: mode == .degraded ? "degraded" : "blind", note: nil)
                }
            }
        }
    }

    /// Every address tried, and what each said.
    static func describe(_ error: Error) -> String {
        if let error = error as? NIOConnectionError {
            if !error.connectionErrors.isEmpty {
                return error.connectionErrors.map { "\(endpoint($0.target)) — \($0.error)" }.joined(separator: "; ")
            }
            if let dns = error.dnsAAAAError ?? error.dnsAError { return "its name did not resolve (\(dns))" }
            return "its name has no address"
        }
        return "\(error)"
    }

    /// Nothing answered in time: no address refused, every one was silent.
    static func isTimeout(_ error: Error) -> Bool {
        func timedOut(_ error: Error) -> Bool {
            if case .connectTimeout = error as? ChannelError { return true }
            return false
        }
        if let error = error as? NIOConnectionError {
            return !error.connectionErrors.isEmpty && error.connectionErrors.allSatisfy { timedOut($0.error) }
        }
        return timedOut(error)
    }

    // MARK: The app's TLS

    private func sniff(_ context: ChannelHandlerContext) {
        guard let view = buffer?.readableBytesView, !view.isEmpty, let upstream else { return }
        switch ClientHello.parse(Array(view)) {
        case .needMore:
            return
        case .notTLS:
            startTunnel(context, to: upstream, mode: "blind", note: "not TLS: passed as it is")
        case .malformed:
            startTunnel(context, to: upstream, mode: "blind", note: "the TLS ClientHello did not read: passed as it is")
        case let .hello(hello):
            startUpstreamTLS(context, hello: hello, upstream: upstream)
        }
    }

    /// TLS to the backend first, with the app's own offer: the app is
    /// answered only once the proxy knows what the backend speaks.
    private func startUpstreamTLS(_ context: ChannelHandlerContext, hello: ClientHello, upstream: Channel) {
        phase = .upstreamTLS
        let name = hello.serverName ?? host
        guard let leafs = server.leafs, leafs.authority.covers(name), server.policy.patterns.matches(name) || name == host else {
            return startTunnel(context, to: upstream, mode: "blind", note: "the app asked for \(name), which is not intercepted")
        }
        let offered = hello.applicationProtocols.filter { $0 == "h2" || $0 == "http/1.1" }
        let begun = Date()
        do {
            let tls = try server.upstreamContext(protocols: offered)
            let serverName = InterceptionAuthorityName.isIPAddress(name) ? nil : name
            try upstream.pipeline.syncOperations.addHandler(try NIOSSLClientHandler(context: tls, serverHostname: serverName))
            try upstream.pipeline.syncOperations.addHandler(TLSHandshakeWatcher { [self] result in
                upstreamTLSDeadline?.cancel()
                guard phase == .upstreamTLS, context.channel.isActive else { upstream.close(promise: nil); return }
                switch result {
                case let .success(negotiated):
                    timing.upstreamTLSMs = Date().timeIntervalSince(begun) * 1000
                    phase = .answering
                    if negotiated == "h2" {
                        let session = H2Session(server: server, connection: connection, client: context.channel, upstream: upstream)
                        do {
                            try session.configureUpstream()
                        } catch {
                            server.degrade(host, reason: "HTTP/2 to the backend could not start: \(error)")
                            return closeAll(context)
                        }
                        answerApp(context, name: name, session: session)
                    } else if negotiated == nil || negotiated == "http/1.1" {
                        // HTTP/1.1: plain requests and WebSockets.
                        var facts = connection
                        facts.httpVersion = "1.1"
                        let session = H1Session(server: server, connection: facts, client: context.channel, upstream: upstream)
                        do {
                            try session.configureUpstream()
                        } catch {
                            server.degrade(host, reason: "HTTP/1.1 to the backend could not start: \(error)")
                            return closeAll(context)
                        }
                        answerAppH1(context, name: name, protocols: negotiated.map { [$0] } ?? [], session: session)
                    } else {
                        replayBlind(context, note: "the backend chose \(negotiated ?? "no protocol"): passed as it is")
                    }
                case let .failure(error):
                    replayBlind(context, note: "TLS from this Mac to \(name) failed (\(TLSFailure.describe(error))): passed as it is")
                }
            })
            // A backend that took the connection and never finishes TLS —
            // its answers lost on the way — would hold the app until it gives
            // up, with nothing in the log.
            upstreamTLSDeadline = context.eventLoop.scheduleTask(in: server.configuration.upstreamTLSTimeout) { [self] in
                guard phase == .upstreamTLS else { return }
                fail("\(awaited) did not finish in \(Self.seconds(server.configuration.upstreamTLSTimeout)) s: the backend, or the way to it, does not answer")
                closeAll(context)
            }
        } catch {
            replayBlind(context, note: "TLS to \(name) could not start (\(error)): passed as it is")
        }
    }

    /// Nothing went to the app yet but `200`: its ClientHello goes to the
    /// backend on a new connection, byte for byte, and the app talks to the
    /// backend as if the proxy were a tunnel all along.
    private func replayBlind(_ context: ChannelHandlerContext, note: String) {
        upstream?.close(promise: nil)
        upstream = nil
        address = nil
        phase = .connecting
        connectBackend(on: context.eventLoop).whenComplete { [self] result in
            guard phase == .connecting, context.channel.isActive else {
                if case let .success(channel) = result { channel.close(promise: nil) }
                return
            }
            switch result {
            case let .failure(error):
                fail("This Mac could not reach \(ExchangeRecorder.authority(host, port)) again: \(Self.describe(error))", note: note)
                context.close(promise: nil)
            case let .success(channel):
                upstream = channel
                address = channel.remoteAddress
                startTunnel(context, to: channel, mode: "blind", note: note)
            }
        }
    }

    /// The backend speaks HTTP/2: the app gets SimTool's certificate for the
    /// host and HTTP/2, and each of its streams goes to one of the backend's.
    private func answerApp(_ context: ChannelHandlerContext, name: String, session: H2Session) {
        guard let leafs = server.leafs else { return replayBlind(context, note: "nothing signs certificates") }
        leafs.context(host: name, protocols: ["h2"], on: context.eventLoop).whenComplete { [self] result in
            guard phase == .answering, context.channel.isActive else { session.upstream.close(promise: nil); return }
            switch result {
            case let .failure(error):
                server.degrade(host, reason: "no certificate for \(name): \(error)")
                replayBlind(context, note: "no certificate for \(name): passed as it is")
            case let .success((tls, issuedMs)):
                timing.leafMs = issuedMs
                do {
                    try bridge(context, tls: tls, session: session)
                } catch {
                    server.degrade(host, reason: "the bridge could not start: \(error)")
                    closeAll(context)
                }
            }
        }
    }

    /// The backend speaks HTTP/1.1: the app gets SimTool's certificate and
    /// the same protocol, and its requests go one by one to the backend's.
    private func answerAppH1(_ context: ChannelHandlerContext, name: String, protocols: [String], session: H1Session) {
        guard let leafs = server.leafs else { return replayBlind(context, note: "nothing signs certificates") }
        leafs.context(host: name, protocols: protocols, on: context.eventLoop).whenComplete { [self] result in
            guard phase == .answering, context.channel.isActive else { session.upstream.close(promise: nil); return }
            switch result {
            case let .failure(error):
                server.degrade(host, reason: "no certificate for \(name): \(error)")
                replayBlind(context, note: "no certificate for \(name): passed as it is")
            case let .success((tls, issuedMs)):
                timing.leafMs = issuedMs
                do {
                    let handshakeBegun = Date()
                    let pipeline = context.pipeline.syncOperations
                    let serverTLS = NIOSSLServerHandler(context: tls)
                    try pipeline.addHandler(serverTLS, position: .after(self))
                    let connection = connection, server = server
                    weak let handshaking = session
                    let watcher = TLSHandshakeWatcher { result in
                        switch result {
                        case .success:
                            handshaking?.clientHandshook(took: Date().timeIntervalSince(handshakeBegun) * 1000)
                        case let .failure(error) where TLSFailure.isRejection(error):
                            let reason = "the app did not trust SimTool's interception authority for \(connection.host) (\(TLSFailure.describe(error))): trust the authority, or the app pins its certificates; the host goes through as it is from now on"
                            server.degrade(connection.host, reason: reason)
                            server.recorder.tlsFailure(connection, at: Date(), reason: reason)
                        case .failure:
                            break
                        }
                    }
                    try pipeline.addHandler(watcher, position: .after(serverTLS))
                    try session.configureClient(timing: timing)
                    phase = .done
                    timeout?.cancel()
                    if let bytes = buffer, bytes.readableBytes > 0 {
                        buffer = nil
                        context.fireChannelRead(wrapInboundOut(bytes))
                    }
                    context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
                } catch {
                    server.degrade(host, reason: "the bridge could not start: \(error)")
                    closeAll(context)
                }
            }
        }
    }

    private func bridge(_ context: ChannelHandlerContext, tls: NIOSSLContext, session: H2Session) throws {
        let handshakeBegun = Date()
        let pipeline = context.pipeline.syncOperations
        let serverTLS = NIOSSLServerHandler(context: tls)
        try pipeline.addHandler(serverTLS, position: .after(self))
        let watcher = TLSHandshakeWatcher { [weak session] result in
            session?.clientHandshake(result, took: Date().timeIntervalSince(handshakeBegun) * 1000)
        }
        try pipeline.addHandler(watcher, position: .after(serverTLS))
        try session.configureClient(timing: timing)
        phase = .done
        timeout?.cancel()
        if let bytes = buffer, bytes.readableBytes > 0 {
            buffer = nil
            context.fireChannelRead(wrapInboundOut(bytes))
        }
        context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
    }

    // MARK: A tunnel

    private func startTunnel(_ context: ChannelHandlerContext, to upstream: Channel, mode: String, note: String?) {
        phase = .done
        timeout?.cancel()
        let recorder = server.recorder
        let connection = connection
        let startedAt = startedAt
        let counter = TunnelCounter { up, down in
            recorder.tunnel(connection, startedAt: startedAt, endedAt: Date(), bytesUp: up, bytesDown: down, mode: mode, note: note, error: nil)
        }
        let (clientSide, upstreamSide) = GlueHandler.matchedPair(counter: counter)
        do {
            _ = context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            _ = upstream.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            try upstream.pipeline.syncOperations.addHandler(upstreamSide)
            try context.pipeline.syncOperations.addHandler(clientSide, position: .after(self))
        } catch {
            return closeAll(context)
        }
        if let bytes = buffer, bytes.readableBytes > 0 {
            buffer = nil
            counter.up(bytes.readableBytes)
            upstream.writeAndFlush(bytes, promise: nil)
        }
        context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
    }
}

/// `CONNECT host:port` with the token in `Proxy-Authorization`.
enum ConnectRequest: Equatable {
    case connect(Target)
    case unauthorized
    case refuse(status: Int, phrase: String, reason: String)

    struct Target: Equatable {
        var host: String
        var port: Int
        /// The Basic user name: the launch the app came from.
        var user: String?
    }

    static func parse(_ head: String, token: String) -> ConnectRequest {
        var lines = head.components(separatedBy: "\r\n")
        while lines.last == "" { lines.removeLast() }
        let start = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard start.count == 3, start[2].hasPrefix("HTTP/1.") else {
            return .refuse(status: 400, phrase: "Bad Request", reason: "Not an HTTP/1.1 request")
        }
        guard start[0] == "CONNECT" else {
            return .refuse(status: 405, phrase: "Method Not Allowed", reason: "SimTool's proxy takes CONNECT only")
        }
        var user: String?
        var authorized = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            guard line[..<colon].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("Proxy-Authorization") == .orderedSame else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let parts = value.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, parts[0].caseInsensitiveCompare("Basic") == .orderedSame,
                  let decoded = Data(base64Encoded: String(parts[1]).trimmingCharacters(in: .whitespaces)),
                  let text = String(data: decoded, encoding: .utf8), let separator = text.firstIndex(of: ":") else { continue }
            if constantTimeEqual(String(text[text.index(after: separator)...]), token) {
                authorized = true
                let name = String(text[..<separator])
                user = name.isEmpty ? nil : name
            }
        }
        guard authorized else { return .unauthorized }
        guard let target = target(start[1]) else {
            return .refuse(status: 400, phrase: "Bad Request", reason: "CONNECT names host:port")
        }
        guard isReachable(target.host) else {
            return .refuse(status: 403, phrase: "Forbidden", reason: "\(target.host) is this Mac's own: not reached through the proxy")
        }
        return .connect(Target(host: target.host, port: target.port, user: user))
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var difference: UInt8 = 0
        for index in x.indices { difference |= x[index] ^ y[index] }
        return difference == 0
    }

    /// `host:port` or `[v6]:port`.
    static func target(_ authority: String) -> (host: String, port: Int)? {
        let host: Substring, portText: Substring
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]"), authority[authority.index(after: close)...].hasPrefix(":") else { return nil }
            host = authority[authority.index(after: authority.startIndex)..<close]
            portText = authority[authority.index(close, offsetBy: 2)...]
        } else {
            guard let colon = authority.lastIndex(of: ":") else { return nil }
            host = authority[..<colon]
            portText = authority[authority.index(after: colon)...]
        }
        guard !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || ".-_:".contains($0) }),
              let port = Int(portText), (1...65535).contains(port) else { return nil }
        return (host.lowercased(), port)
    }

    /// This Mac's loopback is not reached through the proxy.
    static func isReachable(_ host: String) -> Bool {
        let name = host.lowercased()
        if name == "localhost" || name.hasSuffix(".localhost") || name == "::1" || name == "0.0.0.0" || name == "::" { return false }
        if name.hasPrefix("127.") { return false }
        return true
    }
}

enum InterceptionAuthorityName {
    static func isIPAddress(_ text: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
    }
}

/// Fails a connect to the backend that the kernel calls done on a socket
/// with no peer.
///
/// On some Macs a network filter (a VPN's socket filter, for one) answers a
/// non-blocking IPv6 `connect()` with a positive number, neither 0 nor -1,
/// and the socket never connects. NIO takes anything but -1 for a
/// connection made: Happy Eyeballs would end its race on that socket at
/// once, the host's IPv4 addresses would never get their turn, and what the
/// proxy sends would go nowhere. Failed here, the address is one more that
/// did not answer, and the race goes on.
final class PeerCheck: ChannelOutboundHandler, RemovableChannelHandler {
    typealias OutboundIn = Any
    typealias OutboundOut = Any

    /// The kernel said the connect was done; the socket has no peer.
    struct NoPeer: Error, CustomStringConvertible {
        var description: String {
            "connect() said done, but the socket has no peer: a network filter on this Mac, a VPN's for one, holds such connections"
        }
    }

    func connect(context: ChannelHandlerContext, to address: SocketAddress, promise: EventLoopPromise<Void>?) {
        let connected = context.eventLoop.makePromise(of: Void.self)
        context.connect(to: address, promise: connected)
        connected.futureResult.whenComplete { result in
            switch result {
            case let .failure(error):
                promise?.fail(error)
            case .success where context.channel.remoteAddress == nil:
                promise?.fail(NoPeer())
                // NIO is still making the channel active: closed right after.
                context.eventLoop.execute { context.close(promise: nil) }
            case .success:
                context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
                promise?.succeed(())
            }
        }
    }
}

/// Says once how a TLS handshake ended.
final class TLSHandshakeWatcher: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = NIOAny
    private var done: ((Result<String?, Error>) -> Void)?

    init(_ done: @escaping (Result<String?, Error>) -> Void) {
        self.done = done
    }

    private func finish(_ result: Result<String?, Error>) {
        let callback = done
        done = nil
        callback?(result)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? TLSUserEvent, case let .handshakeCompleted(negotiated) = event {
            finish(.success(negotiated))
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(.failure(error))
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(TLSFailure.closed))
        context.fireChannelInactive()
    }
}

enum TLSFailure: Error, CustomStringConvertible {
    case closed

    var description: String { "the connection closed during the handshake" }

    static func describe(_ error: Error) -> String {
        let text: String
        if let error = error as? NIOSSLError, case let .handshakeFailed(underlying) = error {
            text = "\(underlying)"
        } else {
            text = "\(error)"
        }
        // BoringSSL names its source line on the Mac that built SimTool
        // (`… at /private/tmp/…/tls_record.cc:491`): nothing a reader can use.
        return text.replacingOccurrences(of: #" at /[^\s\]),]+:\d+"#, with: "", options: .regularExpression)
    }

    /// Whether the app refused the proxy's certificate (an alert, or a close
    /// in the middle of the handshake).
    static func isRejection(_ error: Error) -> Bool {
        if error is TLSFailure { return true }
        if let error = error as? NIOSSLError {
            switch error {
            case .uncleanShutdown: return true
            case let .handshakeFailed(underlying):
                let text = "\(underlying)".uppercased()
                return text.contains("ALERT")
            default: return false
            }
        }
        if let error = error as? ChannelError, error == .eof || error == .ioOnClosedChannel { return true }
        return false
    }
}

// MARK: - Live streams

/// The streams open through the proxy, by session: gRPC streams and
/// WebSockets.
final class StreamRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (session: AnyObject, loop: EventLoop, info: OpenStream)] = [:]

    func add(_ session: AnyObject, on loop: EventLoop, _ info: OpenStream) {
        lock.withLock { entries[info.session] = (session, loop, info) }
    }

    func remove(_ session: String) {
        lock.withLock { _ = entries.removeValue(forKey: session) }
    }

    var open: [OpenStream] {
        lock.withLock { entries.values.map(\.info).sorted { $0.since < $1.since } }
    }

    /// Runs `action` on the session's own event loop.
    func perform<Session>(_ session: String, as type: Session.Type, _ action: @escaping (Session) throws -> Void) async throws {
        guard let entry = lock.withLock({ entries[session] }) else {
            throw SimToolError("No open stream \(session): it ended, or it does not go through SimTool's proxy")
        }
        guard let typed = entry.session as? Session else {
            throw SimToolError("Stream \(session) is a \(entry.info.kind) session: \(entry.info.kind == "websocket" ? "send, close, drop or publish into it" : "inject into it, end or reset it")")
        }
        try await entry.loop.submit { try action(typed) }.get()
    }

    func sessions(of ruleId: String) -> [String] {
        lock.withLock { entries.values.filter { $0.info.mockRuleId == ruleId }.map(\.info.session) }
    }
}

extension ProxyServer {
    /// The gRPC streams open now.
    public var openStreams: [OpenStream] { streams.open }

    /// The method a session calls, for writing a message of its response type.
    public func streamPath(_ session: String) -> String? {
        streams.open.first { $0.session == session }?.path
    }

    /// A message into the app's side of a live stream: JSON through the
    /// method's schema, or bytes.
    public func inject(session: String, json: String?, bytes: Data?) async throws {
        let payload: [UInt8]
        if let bytes {
            payload = Array(bytes)
        } else {
            guard let path = streamPath(session) else { throw SimToolError("No open stream \(session)") }
            guard let schemas = configuration.bodies.schemas else {
                throw SimToolError("No schema for \(path): give the project's descriptor sets (network.protobuf), or the message as bodyBase64")
            }
            do {
                payload = Array(try schemas.encodeResponse(path: path, json: try ProtoJSONValue.parse(json ?? "{}")))
            } catch let error as ProtoJSONError {
                throw SimToolError(error.message)
            }
        }
        try await streams.perform(session, as: H2Exchange.self) { try $0.inject(payload) }
    }

    /// Ends a live stream with a status and trailers.
    public func endStream(session: String, status: String?, message: String?, trailers: [String: String]) async throws {
        guard let code = GRPCStatus.code(named: status ?? "ok") else { throw SimToolError("Unknown gRPC status \(status ?? "")") }
        try await streams.perform(session, as: H2Exchange.self) { try $0.end(status: code, message: message, trailers: trailers) }
    }

    /// Cuts a live stream off.
    public func cutStream(session: String) async throws {
        try await streams.perform(session, as: H2Exchange.self) { try $0.cut() }
    }

    /// The streams a removed rule held open end: its backend is gone.
    public func endStreams(ofRule ruleId: String) {
        for session in streams.sessions(of: ruleId) {
            Task { try? await self.endStream(session: session, status: "unavailable", message: "SimTool mock \(ruleId) was removed", trailers: [:]) }
        }
    }
}
