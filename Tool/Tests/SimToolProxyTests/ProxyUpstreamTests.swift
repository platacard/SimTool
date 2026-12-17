import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSL
import SimToolCore
import SimToolNetworkLogger
@testable import SimToolProxy
import XCTest

/// How the proxy reaches a backend whose addresses do not all answer, and
/// what an app and the log are told when none does.
final class ProxyUpstreamTests: XCTestCase {
    private var certificates: TestCertificates!
    private var backend: TestBackend!
    private var proxy: ProxyServer?
    private var sink: RecordSink!
    private let token = "test-token-0123456789"

    /// An address that takes no connection and never refuses one either: the
    /// TEST-NET-1 block (RFC 5737), which no host has, among the host's IPv6
    /// addresses (mapped: the kernel sends it over IPv4) — IPv6 lost on the
    /// way to the backend. Where this Mac has no route there it fails at
    /// once instead; the race handles both alike.
    private func silentAddress(port: Int) throws -> SocketAddress {
        try SocketAddress(ipAddress: "::ffff:192.0.2.1", port: port)
    }

    override func setUp() async throws {
        certificates = try await TestCertificates.make()
        backend = try TestBackend(certificates: certificates)
        sink = RecordSink()
    }

    override func tearDown() {
        proxy?.stop()
        backend?.stop()
        certificates?.remove()
    }

    private func startProxy(patterns: [String] = [testHost], _ configure: (inout ProxyConfiguration) -> Void) throws -> ProxyServer {
        var configuration = ProxyConfiguration(patterns: InterceptPatterns(patterns), token: token, authority: certificates.interception)
        configuration.additionalTrustRoots = [try certificates.backendRoot()]
        configure(&configuration)
        let sink = sink!
        let proxy = ProxyServer(configuration: configuration) { sink.append($0) }
        try proxy.start()
        self.proxy = proxy
        return proxy
    }

    private var target: String { "\(testHost):\(backend.port)" }

    private func failure(_ events: [NetworkLoggerEvent]) -> NetworkLoggerEvent? {
        events.first { $0.networkProtocol == "tunnel" && $0.error != nil }
    }

    func testADecryptedHostWhoseFirstAddressIsSilentIsReachedOnTheNext() throws {
        let port = backend.port
        let silent = try silentAddress(port: port)
        let proxy = try startProxy { configuration in
            configuration.resolver = { loop in TestResolver(loop: loop, v6: [silent], v4: [try! SocketAddress(ipAddress: "127.0.0.1", port: port)]) }
        }
        let started = Date()
        let client = TestClient()
        defer { client.close() }
        let (channel, status) = try client.connect(proxyPort: proxy.port, target: target, token: token)
        XCTAssertEqual(status, "HTTP/1.1 200 Connection Established")
        XCTAssertEqual(try waitFor(try client.startHTTP2(on: channel, roots: [try certificates.interceptionRoot()])), "h2")
        let frames = try client.request(grpcRequest("/test.Echo/Unary"), body: GRPCMessage(compressed: false, payload: [0x08, 0x01]).framed)
        XCTAssertEqual(frames.header("grpc-status"), "0")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)

        let call = try XCTUnwrap(sink.wait { $0.contains { $0.networkProtocol == .grpc } }.first { $0.networkProtocol == .grpc })
        XCTAssertNil(call.error)
        XCTAssertEqual(call.rawMetadata["address"], .string("127.0.0.1"))
    }

    func testATunnelledHostWhoseFirstAddressIsSilentIsReachedOnTheNext() throws {
        let port = backend.port
        let silent = try silentAddress(port: port)
        let proxy = try startProxy(patterns: ["other.example.test"]) { configuration in
            configuration.resolver = { loop in TestResolver(loop: loop, v6: [silent], v4: [try! SocketAddress(ipAddress: "127.0.0.1", port: port)]) }
        }
        let client = TestClient()
        let (channel, status) = try client.connect(proxyPort: proxy.port, target: target, token: token)
        XCTAssertEqual(status, "HTTP/1.1 200 Connection Established")
        XCTAssertEqual(try waitFor(try client.startHTTP2(on: channel, roots: [try certificates.backendRoot()])), "h2")
        XCTAssertEqual(try client.request(grpcRequest("/test.Echo/Unary"), body: GRPCMessage(compressed: false, payload: [0x08, 0x01]).framed).header("grpc-status"), "0")
        client.close()
        let tunnel = try XCTUnwrap(sink.wait { $0.contains { $0.networkProtocol == "tunnel" } }.first { $0.networkProtocol == "tunnel" })
        XCTAssertNil(tunnel.error)
        XCTAssertEqual(tunnel.rawMetadata["address"], .string("127.0.0.1"))
    }

    func testAHostNoAddressAnswersForIsAGatewayTimeoutInTheLog() throws {
        let proxy = try startProxy { configuration in
            configuration.connectTimeout = .milliseconds(500)
            // A DNS that never answers: nothing to connect to in time.
            configuration.resolver = { loop in TestResolver(loop: loop, v6: nil, v4: nil) }
        }
        let client = TestClient()
        defer { client.close() }
        let (_, status) = try client.connect(proxyPort: proxy.port, target: target, token: token)
        XCTAssertEqual(status, "HTTP/1.1 504 Gateway Timeout")
        let attempt = try XCTUnwrap(failure(sink.wait { self.failure($0) != nil }))
        XCTAssertEqual(attempt.request.host, testHost)
        XCTAssertTrue(attempt.error?.message.contains("No address of \(target) answered") == true, attempt.error?.message ?? "")
        XCTAssertEqual(attempt.rawMetadata["mode"], .string("mitm"))
    }

    func testABackendThatNeverFinishesTLSIsAFailedAttemptInTheLog() throws {
        // It takes the connection and reads, and says nothing back.
        let mute = try MuteBackend()
        defer { mute.stop() }
        let proxy = try startProxy { configuration in
            configuration.connectAddress = { _ in "127.0.0.1" }
            configuration.upstreamTLSTimeout = .milliseconds(500)
        }
        let client = TestClient()
        defer { client.close() }
        let (channel, status) = try client.connect(proxyPort: proxy.port, target: "\(testHost):\(mute.port)", token: token)
        XCTAssertEqual(status, "HTTP/1.1 200 Connection Established")
        // The app's handshake ends with its connection, not at its own deadline.
        XCTAssertThrowsError(try waitFor(try client.startHTTP2(on: channel, roots: [try certificates.interceptionRoot()]), seconds: 5))
        let attempt = try XCTUnwrap(failure(sink.wait { self.failure($0) != nil }))
        let message = attempt.error?.message ?? ""
        XCTAssertTrue(message.hasPrefix("TLS from \(testHost):\(mute.port) at 127.0.0.1:\(mute.port) did not finish"), message)
        XCTAssertEqual(attempt.rawMetadata["address"], .string("127.0.0.1"))
    }

    func testAnAppThatLeavesWhileTheBackendIsReachedLeavesAFailedAttempt() throws {
        let proxy = try startProxy { configuration in
            configuration.connectTimeout = .seconds(1)
            configuration.resolver = { loop in TestResolver(loop: loop, v6: nil, v4: nil) }
        }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let channel = try ClientBootstrap(group: group).connect(host: "127.0.0.1", port: Int(proxy.port)).wait()
        let credentials = Data("l-test:\(token)".utf8).base64EncodedString()
        var head = channel.allocator.buffer(capacity: 128)
        head.writeString("CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: Basic \(credentials)\r\n\r\n")
        try channel.writeAndFlush(head).wait()
        Thread.sleep(forTimeInterval: 0.3)
        try channel.close().wait()

        let attempt = try XCTUnwrap(failure(sink.wait { self.failure($0) != nil }))
        let message = attempt.error?.message ?? ""
        XCTAssertTrue(message.hasPrefix("The app closed the connection after"), message)
        XCTAssertTrue(message.contains("waiting for a connection to \(target)"), message)
        // The proxy's own attempt runs out after the app left: once in the log.
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertEqual(sink.events.filter { $0.error != nil }.count, 1)
    }

    func testEveryAddressTriedIsNamedWhenNoneTakesTheConnection() throws {
        // Nothing listens on port 1 of either: both refuse at once.
        let proxy = try startProxy { configuration in
            configuration.resolver = { loop in
                TestResolver(loop: loop, v6: [try! SocketAddress(ipAddress: "::1", port: 1)], v4: [try! SocketAddress(ipAddress: "127.0.0.1", port: 1)])
            }
        }
        let client = TestClient()
        defer { client.close() }
        let (_, status) = try client.connect(proxyPort: proxy.port, target: "\(testHost):1", token: token)
        XCTAssertEqual(status, "HTTP/1.1 502 Bad Gateway")
        let message = try XCTUnwrap(failure(sink.wait { self.failure($0) != nil })?.error?.message)
        XCTAssertTrue(message.contains("[::1]:1 — "), message)
        XCTAssertTrue(message.contains("127.0.0.1:1 — "), message)
    }

    func testAddressesAreWrittenAsTheyAreDialled() throws {
        XCTAssertEqual(ProxyFrontHandler.endpoint(try SocketAddress(ipAddress: "2001:db8::1", port: 443)), "[2001:db8::1]:443")
        XCTAssertEqual(ProxyFrontHandler.endpoint(try SocketAddress(ipAddress: "192.0.2.7", port: 8443)), "192.0.2.7:8443")
        XCTAssertTrue(ProxyFrontHandler.isTimeout(ChannelError.connectTimeout(.seconds(1))))
        XCTAssertFalse(ProxyFrontHandler.isTimeout(ChannelError.ioOnClosedChannel))
    }

    // What the kernel does to an IPv6 connect on some Macs — calls it done
    // on a socket with no peer — no test can make. An `EmbeddedChannel`
    // connects the same way: active at once, no remote address.

    func testAConnectThatReachedNoPeerFailsAndIsClosed() throws {
        let channel = EmbeddedChannel(handler: PeerCheck())
        XCTAssertThrowsError(try channel.connect(to: try SocketAddress(ipAddress: "2001:db8::1", port: 443)).wait()) { error in
            XCTAssertTrue(error is PeerCheck.NoPeer, "\(error)")
        }
        channel.embeddedEventLoop.run()
        XCTAssertFalse(channel.isActive)
    }

    func testAConnectThatReachedItsPeerGoesThroughAndTheCheckLeaves() throws {
        let channel = EmbeddedChannel(handler: PeerCheck())
        let address = try SocketAddress(ipAddress: "192.0.2.7", port: 443)
        channel.remoteAddress = address
        XCTAssertNoThrow(try channel.connect(to: address).wait())
        XCTAssertTrue(channel.isActive)
        XCTAssertThrowsError(try channel.pipeline.syncOperations.context(handlerType: PeerCheck.self))
        _ = try? channel.finish()
    }
}

/// A DNS for tests: the addresses it is given, IPv6 and IPv4 apart; nil —
/// that query is never answered (until the connection gives up on it).
final class TestResolver: Resolver, @unchecked Sendable {
    private let loop: EventLoop
    private let v6: [SocketAddress]?
    private let v4: [SocketAddress]?
    private var unanswered: [EventLoopPromise<[SocketAddress]>] = []

    init(loop: EventLoop, v6: [SocketAddress]?, v4: [SocketAddress]?) {
        self.loop = loop
        self.v6 = v6
        self.v4 = v4
    }

    func initiateAQuery(host: String, port: Int) -> EventLoopFuture<[SocketAddress]> { answer(v4) }
    func initiateAAAAQuery(host: String, port: Int) -> EventLoopFuture<[SocketAddress]> { answer(v6) }

    private func answer(_ addresses: [SocketAddress]?) -> EventLoopFuture<[SocketAddress]> {
        if let addresses { return loop.makeSucceededFuture(addresses) }
        let promise = loop.makePromise(of: [SocketAddress].self)
        unanswered.append(promise)
        return promise.futureResult
    }

    func cancelQueries() {
        let pending = unanswered
        unanswered = []
        for promise in pending { promise.fail(ChannelError.ioOnClosedChannel) }
    }
}

/// A backend that takes TCP connections, reads what comes and never
/// answers: TLS to it never finishes.
final class MuteBackend {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let channel: Channel
    var port: Int { channel.localAddress?.port ?? 0 }

    init() throws {
        channel = try ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0).wait()
    }

    func stop() {
        try? channel.close().wait()
        try? group.syncShutdownGracefully()
    }
}
