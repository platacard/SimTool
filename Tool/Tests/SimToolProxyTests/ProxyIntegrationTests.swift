import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOSSL
import SimToolCore
import SimToolNetworkLogger
@testable import SimToolProxy
import XCTest

/// The proxy end to end on this Mac: an app's connection through CONNECT to
/// a backend speaking gRPC and HTTP over HTTP/2 with TLS — decrypted with
/// SimTool's interception authority, passed on, logged.
final class ProxyIntegrationTests: XCTestCase {
    private var certificates: TestCertificates!
    private var backend: TestBackend!
    private var proxy: ProxyServer!
    private var sink: RecordSink!
    private let token = "test-token-0123456789"

    override func setUp() async throws {
        certificates = try await TestCertificates.make()
        backend = try TestBackend(certificates: certificates)
        sink = RecordSink()
        var configuration = ProxyConfiguration(patterns: InterceptPatterns([testHost]), token: token, authority: certificates.interception)
        configuration.additionalTrustRoots = [try certificates.backendRoot()]
        configuration.connectAddress = { _ in "127.0.0.1" }
        let sink = sink!
        proxy = ProxyServer(configuration: configuration) { sink.append($0) }
        try proxy.start()
    }

    override func tearDown() {
        proxy?.stop()
        backend?.stop()
        certificates?.remove()
    }

    private var target: String { "\(testHost):\(backend.port)" }

    private func decryptedClient() throws -> TestClient {
        let client = TestClient()
        let (channel, status) = try client.connect(proxyPort: proxy.port, target: target, token: token)
        XCTAssertEqual(status, "HTTP/1.1 200 Connection Established")
        XCTAssertEqual(try waitFor(try client.startHTTP2(on: channel, roots: [try certificates.interceptionRoot()])), "h2")
        return client
    }

    func testUnaryCallPassesAndIsLogged() throws {
        let client = try decryptedClient()
        defer { client.close() }
        let message: [UInt8] = [0x0A, 0x03] + Array("abc".utf8) + [0x10, 0x05]
        let frames = try client.request(grpcRequest("/test.Echo/Unary"), body: GRPCMessage(compressed: false, payload: message).framed)
        XCTAssertEqual(frames.dataBytes, GRPCMessage(compressed: false, payload: message).framed)
        XCTAssertEqual(frames.header("grpc-status"), "0")
        XCTAssertEqual(frames.header("x-trailer"), "yes")

        let events = sink.wait { $0.contains { $0.networkProtocol == .grpc } }
        let call = try XCTUnwrap(events.first { $0.networkProtocol == .grpc })
        XCTAssertEqual(call.request.path, "/test.Echo/Unary")
        XCTAssertEqual(call.request.grpcService, "test.Echo")
        XCTAssertEqual(call.request.grpcMethod, "Unary")
        XCTAssertEqual(call.request.grpcAuthority, testHost)
        XCTAssertEqual(call.request.metadata["authorization"], "<redacted>")
        XCTAssertEqual(call.request.messageByteCount, message.count)
        XCTAssertEqual(call.response?.grpcStatusCode, "0")
        XCTAssertEqual(call.response?.metadata["x-trailer"], "yes")
        XCTAssertEqual(call.response?.statusCode, 200)
        let preview = try XCTUnwrap(call.response?.bodyPreview)
        XCTAssertTrue(preview.contains("\"1\": \"abc\""), preview)
        XCTAssertTrue(preview.contains("\"2\": 5"), preview)
        XCTAssertEqual(call.rawMetadata["source"], .string("proxy"))
        XCTAssertEqual(call.rawMetadata["schema"], .string("none"))
        XCTAssertEqual(call.rawMetadata["responseBase64"], .string(Data(message).base64EncodedString()))
        guard case let .object(timing)? = call.rawMetadata["timing"] else { return XCTFail("no timing") }
        XCTAssertNotNil(timing["upstreamMs"])
        XCTAssertNotNil(timing["proxyMs"])
        XCTAssertNotNil(timing["connectMs"])
        XCTAssertNotNil(timing["upstreamTLSMs"])
        XCTAssertNotNil(timing["leafMs"])
        XCTAssertEqual(sink.all.first { $0.event.id == call.id }?.launchLabel, "l-test")
    }

    func testFailedCallCarriesItsStatus() throws {
        let client = try decryptedClient()
        defer { client.close() }
        let frames = try client.request(grpcRequest("/test.Echo/Fail"), body: GRPCMessage(compressed: false, payload: []).framed)
        XCTAssertEqual(frames.header("grpc-status"), "5")
        let call = try XCTUnwrap(sink.wait { $0.contains { $0.networkProtocol == .grpc } }.first { $0.networkProtocol == .grpc })
        XCTAssertEqual(call.response?.grpcStatusCode, "5")
        XCTAssertEqual(call.response?.grpcStatusMessage, "no such thing")
        XCTAssertNil(call.error)
    }

    func testServerStreamIsLoggedAsASession() throws {
        let client = try decryptedClient()
        defer { client.close() }
        let message: [UInt8] = [0x08, 0x01]
        let frames = try client.request(grpcRequest("/test.Echo/ServerStream"), body: GRPCMessage(compressed: false, payload: message).framed)
        XCTAssertEqual(frames.dataBytes, Array([[UInt8]](repeating: GRPCMessage(compressed: false, payload: message).framed, count: 3).joined()))

        let events = sink.wait { $0.contains { $0.stream?.kind == .disconnected } }.filter { $0.stream != nil }
        XCTAssertEqual(events.map(\.stream!.kind), [.connected, .message, .message, .message, .message, .disconnected])
        XCTAssertEqual(events.compactMap(\.stream?.direction), [.outgoing, .incoming, .incoming, .incoming])
        XCTAssertEqual(events.map(\.stream!.sequence), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(Set(events.map(\.stream!.sessionId)).count, 1)
        XCTAssertEqual(events.last?.stream?.code, 0)
        XCTAssertEqual(events.first?.request.metadata["content-type"], "application/grpc")
        XCTAssertEqual(events[2].stream?.payloadPreview, "{\n  \"1\": 1\n}")
    }

    func testHTTPRequestIsLoggedWithItsSecretsHidden() throws {
        let client = try decryptedClient()
        defer { client.close() }
        let frames = try client.request([":method": "GET", ":scheme": "https", ":path": "/v1/profile?token=abc&page=2", ":authority": testHost], body: nil)
        XCTAssertEqual(String(decoding: frames.dataBytes, as: UTF8.self), "{\"path\":\"/v1/profile?token=abc&page=2\",\"token\":\"secret-value\"}")
        let call = try XCTUnwrap(sink.wait { $0.contains { $0.networkProtocol == .http } }.first { $0.networkProtocol == .http })
        XCTAssertEqual(call.request.method, "GET")
        XCTAssertEqual(call.request.path, "/v1/profile")
        XCTAssertEqual(call.request.url, "https://\(testHost)/v1/profile?token=<redacted>&page=2")
        XCTAssertEqual(call.response?.statusCode, 200)
        let body = try XCTUnwrap(call.response?.bodyPreview)
        XCTAssertTrue(body.contains("\"token\": \"<redacted>\""), body)
        XCTAssertFalse(body.contains("secret-value"))
    }

    func testAPictureIsKeptWholeBesideTheStartTheLogHolds() throws {
        let client = try decryptedClient()
        defer { client.close() }
        let frames = try client.request([":method": "GET", ":scheme": "https", ":path": "/static/icon.webp", ":authority": testHost], body: nil)
        XCTAssertEqual(frames.dataBytes, testPicture)
        let call = try XCTUnwrap(sink.wait { $0.contains { $0.request.path == "/static/icon.webp" } }.first { $0.request.path == "/static/icon.webp" })
        XCTAssertEqual(call.response?.bodyPreviewEncoding, "base64")
        XCTAssertLessThan(Data(base64Encoded: call.response?.bodyPreview ?? "")?.count ?? .max, testPicture.count, "the log holds only the start")
        XCTAssertEqual(call.rawMetadata["images"], .array([.string("response")]))
        let kept = try XCTUnwrap(proxy.images.image(id: call.id, side: "response"))
        XCTAssertEqual(kept.mimeType, "image/webp")
        XCTAssertEqual(Array(kept.data), testPicture)
        XCTAssertNil(proxy.images.image(id: call.id, side: "request"), "a GET carried no picture")
    }

    func testAppThatDoesNotTrustTheAuthorityDegradesTheHost() throws {
        let refusing = TestClient()
        let (channel, status) = try refusing.connect(proxyPort: proxy.port, target: target, token: token)
        XCTAssertEqual(status, "HTTP/1.1 200 Connection Established")
        // The app trusts the backend's authority alone: SimTool's certificate is refused.
        XCTAssertThrowsError(try waitFor(try refusing.startHTTP2(on: channel, roots: [try certificates.backendRoot()])))
        refusing.close()

        let events = sink.wait { $0.contains { $0.networkProtocol == "tls" } }
        let failure = try XCTUnwrap(events.first { $0.networkProtocol == "tls" })
        XCTAssertTrue(failure.error?.message.contains("did not trust SimTool's interception authority") == true, failure.error?.message ?? "")
        XCTAssertEqual(proxy.policy.states().first { $0.host == testHost }?.mode, .degraded)

        // From now on the host goes through as it is: the backend's own certificate.
        let next = TestClient()
        let (tunnel, nextStatus) = try next.connect(proxyPort: proxy.port, target: target, token: token)
        XCTAssertEqual(nextStatus, "HTTP/1.1 200 Connection Established")
        XCTAssertEqual(try waitFor(try next.startHTTP2(on: tunnel, roots: [try certificates.backendRoot()])), "h2")
        let frames = try next.request(grpcRequest("/test.Echo/Unary"), body: GRPCMessage(compressed: false, payload: [0x08, 0x02]).framed)
        XCTAssertEqual(frames.header("grpc-status"), "0")
        next.close()
        let tunnelled = sink.wait { $0.contains { $0.networkProtocol == "tunnel" } }.first { $0.networkProtocol == "tunnel" }
        XCTAssertEqual(tunnelled?.rawMetadata["mode"], .string("degraded"))
        XCTAssertEqual(tunnelled?.request.host, testHost)

        XCTAssertEqual(proxy.policy.reset(testHost), [testHost])
        XCTAssertEqual(proxy.policy.states().first { $0.host == testHost }?.mode, .mitm)
    }

    func testHostNotInTheListGoesThroughAsItIs() throws {
        proxy.stop()
        sink = RecordSink()
        var configuration = ProxyConfiguration(patterns: InterceptPatterns(["other.example.test"]), token: token, authority: certificates.interception)
        configuration.connectAddress = { _ in "127.0.0.1" }
        let sink = sink!
        proxy = ProxyServer(configuration: configuration) { sink.append($0) }
        try proxy.start()

        let client = TestClient()
        let (channel, status) = try client.connect(proxyPort: proxy.port, target: target, token: token)
        XCTAssertEqual(status, "HTTP/1.1 200 Connection Established")
        XCTAssertEqual(try waitFor(try client.startHTTP2(on: channel, roots: [try certificates.backendRoot()])), "h2")
        _ = try client.request(grpcRequest("/test.Echo/Unary"), body: GRPCMessage(compressed: false, payload: [0x08, 0x02]).framed)
        client.close()
        let tunnel = sink.wait { $0.contains { $0.networkProtocol == "tunnel" } }.first { $0.networkProtocol == "tunnel" }
        XCTAssertEqual(tunnel?.rawMetadata["mode"], .string("blind"))
        XCTAssertGreaterThan(tunnel?.request.bodyByteCount ?? 0, 0)
        XCTAssertFalse(sink.events.contains { $0.networkProtocol == .grpc })
    }

    func testABackendThisMacDoesNotTrustIsPassedAsItIs() throws {
        // A proxy that does not trust the backend's authority: its TLS to the
        // backend fails, and the app's ClientHello goes to it as it came.
        proxy.stop()
        sink = RecordSink()
        var configuration = ProxyConfiguration(patterns: InterceptPatterns([testHost]), token: token, authority: certificates.interception)
        configuration.connectAddress = { _ in "127.0.0.1" }
        let sink = sink!
        proxy = ProxyServer(configuration: configuration) { sink.append($0) }
        try proxy.start()
        let client = TestClient()
        let (channel, _) = try client.connect(proxyPort: proxy.port, target: target, token: token)
        // The backend's own certificate, through the late switch to a tunnel.
        XCTAssertEqual(try waitFor(try client.startHTTP2(on: channel, roots: [try certificates.backendRoot()])), "h2")
        client.close()
        let tunnel = sink.wait { $0.contains { $0.networkProtocol == "tunnel" } }.first { $0.networkProtocol == "tunnel" }
        XCTAssertTrue(tunnel?.rawMetadata["note"].map { "\($0)" }?.contains("failed") == true, "\(String(describing: tunnel?.rawMetadata["note"]))")
    }

    func testWithoutTheTokenTheProxyAsksForIt() throws {
        let client = TestClient()
        let (_, status) = try client.connect(proxyPort: proxy.port, target: target, token: "wrong-token-0123456789")
        XCTAssertEqual(status, "HTTP/1.1 407 Proxy Authentication Required")
        client.close()
    }

    func testUnreachableBackendIsABadGateway() throws {
        let client = TestClient()
        let (_, status) = try client.connect(proxyPort: proxy.port, target: "\(testHost):1", token: token)
        XCTAssertEqual(status, "HTTP/1.1 502 Bad Gateway")
        client.close()
        let tunnel = sink.wait { $0.contains { $0.networkProtocol == "tunnel" } }.first { $0.networkProtocol == "tunnel" }
        XCTAssertNotNil(tunnel?.error)
    }
}
