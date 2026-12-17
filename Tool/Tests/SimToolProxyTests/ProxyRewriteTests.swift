import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import SimToolCore
import SimToolNetworkLogger
@testable import SimToolProxy
import XCTest

/// `passthrough` rules that change the request's headers on its way to the
/// backend, over HTTP/2: gRPC unary calls and streams, and HTTP. HTTP/1.1 is
/// in ProxyWebSocketTests, beside its backend.
final class ProxyRewriteTests: XCTestCase {
    private var certificates: TestCertificates!
    private var backend: TestBackend!
    private var proxy: ProxyServer!
    private var sink: RecordSink!
    private var rules: MockRuleRegistry!
    private let token = "test-token-0123456789"

    override func setUp() async throws {
        BackendCounter.shared.reset()
        certificates = try await TestCertificates.make()
        backend = try TestBackend(certificates: certificates)
        sink = RecordSink()
        rules = MockRuleRegistry()
        let bodies = ProxyBodies()
        bodies.schemas = try ProxyMockTests.schemas()
        var configuration = ProxyConfiguration(patterns: InterceptPatterns([testHost]), token: token, authority: certificates.interception, bodies: bodies)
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

    private func client() throws -> TestClient {
        let client = TestClient()
        let (channel, _) = try client.connect(proxyPort: proxy.port, target: "\(testHost):\(backend.port)", token: token)
        XCTAssertEqual(try waitFor(try client.startHTTP2(on: channel, roots: [try certificates.interceptionRoot()])), "h2")
        return client
    }

    /// A gRPC call as the app sends it: its device model and a debug flag.
    private func appHeaders(_ path: String) -> HPACKHeaders {
        var headers = grpcRequest(path)
        headers.add(name: "x-device-model", value: "iPhone Duo")
        headers.add(name: "x-debug", value: "1")
        return headers
    }

    private func call(_ client: TestClient, _ path: String, _ message: [UInt8] = [0x0A, 0x01, 0x61]) throws -> [HTTP2Frame.FramePayload] {
        try client.request(appHeaders(path), body: GRPCMessage(compressed: false, payload: message).framed)
    }

    private func start(_ client: TestClient, _ path: String) -> Task<[HTTP2Frame.FramePayload], Error> {
        let headers = appHeaders(path)
        return Task.detached { try client.request(headers, body: GRPCMessage(compressed: false, payload: [0x0A, 0x01, 0x61]).framed) }
    }

    /// The values of `name` as the backend got them, on its latest request to `path`.
    private func backendSaw(_ name: String, at path: String) -> [String] {
        BackendCounter.shared.headers(path)?[name] ?? []
    }

    /// The calls to `path` the log has, once `count` are in.
    private func calls(_ path: String, count: Int = 1) -> [NetworkLoggerEvent] {
        sink.wait { $0.filter { $0.request.path == path && $0.stream == nil }.count >= count }.filter { $0.request.path == path && $0.stream == nil }
    }

    private func rewritten(_ event: NetworkLoggerEvent?) -> [String: NetworkLoggerJSONValue]? {
        guard case let .object(object)? = event?.rawMetadata["rewrittenHeaders"] else { return nil }
        return object
    }

    private func change(_ from: String?, _ to: String?) -> NetworkLoggerJSONValue {
        .object(["from": from.map { .string($0) } ?? .null, "to": to.map { .string($0) } ?? .null])
    }

    private func messages(_ frames: [HTTP2Frame.FramePayload]) -> [[UInt8]] {
        var reader = GRPCMessageReader()
        return reader.append(frames.dataBytes).map(\.payload)
    }

    private var deviceRule: MockResponse {
        MockResponse(kind: .success, passthrough: true, requestHeaders: ["X-Device-Model": "iPhone 17 Pro"], removeRequestHeaders: ["X-Debug"])
    }

    // MARK: - gRPC, unary

    /// The issue's first criterion: the backend gets the rule's header, the
    /// app the backend's real answer, and the log both values.
    func testAUnaryCallGoesToTheBackendWithTheRulesHeaders() throws {
        let rule = rules.add(MockRuleDraft(match: MockMatch(method: "*/Unary"), response: deviceRule))
        let client = try client()
        defer { client.close() }
        let frames = try call(client, "/test.Echo/Unary", [0x08, 0x2A])
        XCTAssertEqual(frames.header("grpc-status"), "0")
        XCTAssertEqual(messages(frames), [[0x08, 0x2A]], "the backend's own answer")
        XCTAssertEqual(frames.header("x-trailer"), "yes")

        let sent = try XCTUnwrap(BackendCounter.shared.headers("/test.Echo/Unary"))
        XCTAssertEqual(sent["x-device-model"], ["iPhone 17 Pro"], "replaced, not added beside the app's")
        XCTAssertTrue(sent.contains { $0.name == "x-device-model" }, "lowercase on HTTP/2")
        XCTAssertFalse(sent.contains { $0.name == "X-Device-Model" })
        XCTAssertEqual(sent["x-debug"], [], "dropped")
        XCTAssertEqual(sent["authorization"], ["Bearer abc"], "the rest as the app sent it")
        XCTAssertEqual(sent[":path"], ["/test.Echo/Unary"])

        let event = try XCTUnwrap(calls("/test.Echo/Unary").last)
        XCTAssertEqual(event.request.metadata["x-device-model"], "iPhone 17 Pro", "the request as it went on")
        XCTAssertNil(event.request.metadata["x-debug"])
        XCTAssertEqual(event.request.metadata["authorization"], "<redacted>")
        XCTAssertEqual(rewritten(event), ["x-device-model": change("iPhone Duo", "iPhone 17 Pro"), "x-debug": change("1", nil)])
        XCTAssertTrue(event.mocked)
        XCTAssertEqual(event.mockRuleId, rule.id)
        XCTAssertEqual(event.response?.grpcStatusCode, "0")
        XCTAssertEqual(proxy.mocks?.hits()[rule.id], 1)
    }

    /// `method: "*"`: every call, the later ones too; a request no rule
    /// matches goes on as the app sent it; once the rule goes, so does the
    /// change — on the same connection, with no relaunch.
    func testEveryMatchingCallIsRewrittenUntilTheRuleGoes() throws {
        let rule = rules.add(MockRuleDraft(match: MockMatch(method: "*"), response: MockResponse(kind: .success, passthrough: true, requestHeaders: ["x-device-model": "iPhone 17 Pro"])))
        let client = try client()
        defer { client.close() }
        XCTAssertEqual(try call(client, "/test.Echo/Unary").header("grpc-status"), "0")
        XCTAssertEqual(backendSaw("x-device-model", at: "/test.Echo/Unary"), ["iPhone 17 Pro"])
        XCTAssertEqual(try call(client, "/test.Echo/Fail").header("grpc-status"), "5", "the backend's own status")
        XCTAssertEqual(backendSaw("x-device-model", at: "/test.Echo/Fail"), ["iPhone 17 Pro"])
        _ = try call(client, "/test.Echo/Unary")
        XCTAssertEqual(backendSaw("x-device-model", at: "/test.Echo/Unary"), ["iPhone 17 Pro"], "a later call too")
        XCTAssertEqual(proxy.mocks?.hits()[rule.id], 3)

        // An HTTP request: a rule without `protocol` is a gRPC one.
        _ = try client.request([":method": "GET", ":scheme": "https", ":path": "/v1/profile", ":authority": testHost, "x-device-model": "iPhone Duo"], body: nil)
        XCTAssertEqual(backendSaw("x-device-model", at: "/v1/profile"), ["iPhone Duo"])
        let http = try XCTUnwrap(sink.wait { $0.contains { $0.networkProtocol == .http } }.first { $0.networkProtocol == .http })
        XCTAssertNil(rewritten(http))
        XCTAssertFalse(http.mocked)

        XCTAssertTrue(rules.remove(id: rule.id))
        proxy.endStreams(ofRule: rule.id)
        _ = try call(client, "/test.Echo/Unary")
        XCTAssertEqual(backendSaw("x-device-model", at: "/test.Echo/Unary"), ["iPhone Duo"], "the rule gone: as the app sent it")
        XCTAssertEqual(backendSaw("x-debug", at: "/test.Echo/Unary"), ["1"])
        let last = try XCTUnwrap(calls("/test.Echo/Unary", count: 3).last)
        XCTAssertNil(rewritten(last))
        XCTAssertFalse(last.mocked)
        XCTAssertEqual(last.request.metadata["x-device-model"], "iPhone Duo")
    }

    /// The rule matches what the app sent — a header it changes included —
    /// and `times` and `delay` hold as for any rule.
    func testMatchingSeesTheRequestAsTheAppSentIt() throws {
        rules.add(MockRuleDraft(
            match: MockMatch(method: "/test.Echo/Unary", headerMatch: ["x-device-model": "iPhone Duo"], times: 1),
            response: deviceRule,
            delayMs: 300
        ))
        rules.add(MockRuleDraft(match: MockMatch(method: "/test.Echo/Unary", headerMatch: ["x-device-model": "iPhone 17 Pro"]), response: MockResponse(kind: .error, grpcStatus: "internal")))
        let client = try client()
        defer { client.close() }
        let started = Date()
        XCTAssertEqual(try call(client, "/test.Echo/Unary").header("grpc-status"), "0", "not seen by the second rule as rewritten")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.3, "the answer held back")
        XCTAssertEqual(backendSaw("x-device-model", at: "/test.Echo/Unary"), ["iPhone 17 Pro"])
        // `times: 1` spent: as the app sent it.
        XCTAssertEqual(try call(client, "/test.Echo/Unary").header("grpc-status"), "0")
        XCTAssertEqual(backendSaw("x-device-model", at: "/test.Echo/Unary"), ["iPhone Duo"])
        XCTAssertEqual(BackendCounter.shared.count("/test.Echo/Unary"), 2)
    }

    /// A rule that sets a header to the value the app sent changes nothing,
    /// and the log says nothing was rewritten.
    func testTheSameValueIsNoChange() throws {
        rules.add(MockRuleDraft(match: MockMatch(method: "*/Unary"), response: MockResponse(kind: .success, passthrough: true, requestHeaders: ["x-device-model": "iPhone Duo"], removeRequestHeaders: ["x-absent"])))
        let client = try client()
        defer { client.close() }
        _ = try call(client, "/test.Echo/Unary")
        XCTAssertEqual(backendSaw("x-device-model", at: "/test.Echo/Unary"), ["iPhone Duo"])
        XCTAssertNil(rewritten(calls("/test.Echo/Unary").last))
    }

    // MARK: - gRPC, streams

    /// A stream takes the rule as it opens: its headers go once, and the
    /// session's start says them as they went on.
    func testAStreamOpenedUnderTheRuleGoesOnWithItsHeaders() throws {
        rules.add(MockRuleDraft(match: MockMatch(method: "*/ServerStream"), response: deviceRule))
        let client = try client()
        defer { client.close() }
        let frames = try call(client, "/test.Echo/ServerStream", [0x08, 0x03])
        XCTAssertEqual(messages(frames).count, 3, "the backend's own stream")
        XCTAssertEqual(frames.header("grpc-status"), "0")
        XCTAssertEqual(backendSaw("x-device-model", at: "/test.Echo/ServerStream"), ["iPhone 17 Pro"])
        XCTAssertEqual(backendSaw("x-debug", at: "/test.Echo/ServerStream"), [])
        let events = sink.wait { $0.contains { $0.stream?.kind == .disconnected } }.filter { $0.stream != nil }
        XCTAssertEqual(events.map(\.stream!.kind), [.connected, .message, .message, .message, .message, .disconnected])
        let connected = try XCTUnwrap(events.first)
        XCTAssertEqual(connected.request.metadata["x-device-model"], "iPhone 17 Pro")
        XCTAssertNil(connected.request.metadata["x-debug"])
        XCTAssertEqual(rewritten(connected), ["x-device-model": change("iPhone Duo", "iPhone 17 Pro"), "x-debug": change("1", nil)])
    }

    /// A stream known from its descriptor starts the session with its first
    /// message: a rule that matches on the body decides before it is said.
    func testAStreamDecidedOnItsBodySaysTheRewriteFromItsStart() throws {
        rules.add(MockRuleDraft(match: MockMatch(method: "*/Watch", bodyMatch: .object(["name": .string("a")])), response: deviceRule))
        let client = try client()
        defer { client.close() }
        XCTAssertEqual(try call(client, "/simtool.test.v1.Auth/Watch").header("grpc-status"), "0")
        XCTAssertEqual(backendSaw("x-device-model", at: "/simtool.test.v1.Auth/Watch"), ["iPhone 17 Pro"])
        let events = sink.wait { $0.contains { $0.stream?.kind == .disconnected } }.filter { $0.stream != nil }
        let connected = try XCTUnwrap(events.first { $0.stream?.kind == .connected })
        XCTAssertEqual(connected.request.metadata["x-device-model"], "iPhone 17 Pro")
        XCTAssertNotNil(rewritten(connected))
    }

    /// A stream the rule lets through is the backend's: when the rule goes it
    /// lives on to its own end, never cut with the rule.
    func testRemovingTheRuleLeavesTheStreamsItRewroteOpen() async throws {
        let rule = rules.add(MockRuleDraft(match: MockMatch(method: "*/Chat"), response: deviceRule))
        let client = try client()
        defer { client.close() }
        let call = start(client, "/simtool.test.v1.Auth/Chat")
        var open: OpenStream?
        for _ in 0..<100 where open == nil {
            open = proxy.openStreams.first { $0.path == "/simtool.test.v1.Auth/Chat" }
            if open == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertNotNil(open)
        XCTAssertNil(open?.mockRuleId, "the backend answers it, not the rule")
        XCTAssertTrue(rules.remove(id: rule.id))
        proxy.endStreams(ofRule: rule.id)
        let frames = try await call.value
        XCTAssertEqual(frames.header("grpc-status"), "0", "ended by the backend")
        XCTAssertEqual(messages(frames).count, 2)
        XCTAssertEqual(backendSaw("x-device-model", at: "/simtool.test.v1.Auth/Chat"), ["iPhone 17 Pro"])
    }

    // MARK: - HTTP over HTTP/2

    func testAnHTTP2RequestGoesOnWithTheRulesHeadersAndItsSecretsStayHidden() throws {
        rules.add(MockRuleDraft(
            match: MockMatch(method: "/v1/*", networkProtocol: "http"),
            response: MockResponse(kind: .success, passthrough: true, requestHeaders: ["Authorization": "Bearer other", "X-Device-Model": "iPhone 17 Pro"])
        ))
        let client = try client()
        defer { client.close() }
        let frames = try client.request([":method": "GET", ":scheme": "https", ":path": "/v1/profile", ":authority": testHost, "authorization": "Bearer mine"], body: nil)
        XCTAssertEqual(frames.header(":status"), "200")
        XCTAssertEqual(String(decoding: frames.dataBytes, as: UTF8.self), #"{"path":"/v1/profile","token":"secret-value"}"#, "the backend's own answer")
        XCTAssertEqual(backendSaw("authorization", at: "/v1/profile"), ["Bearer other"])
        XCTAssertEqual(backendSaw("x-device-model", at: "/v1/profile"), ["iPhone 17 Pro"], "added")
        let event = try XCTUnwrap(sink.wait { $0.contains { $0.networkProtocol == .http } }.first { $0.networkProtocol == .http })
        XCTAssertEqual(event.request.headers["x-device-model"], "iPhone 17 Pro")
        XCTAssertEqual(event.request.headers["authorization"], "<redacted>")
        XCTAssertEqual(rewritten(event), [
            "authorization": change("<redacted>", "<redacted>"),
            "x-device-model": change(nil, "iPhone 17 Pro"),
        ], "a secret's values hidden as its header is")
        let logged = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        XCTAssertFalse(logged.contains("Bearer other") || logged.contains("Bearer mine"))
    }

    // MARK: - Rules as they are posted

    func testRewritesThatCannotGoOnAreRefusedWithThePath() throws {
        func refusal(_ response: MockResponse, protocol name: String? = nil) -> String? {
            MockValidation.check(MockRuleDraft(match: MockMatch(method: "*/Unary", networkProtocol: name), response: response),
                                 schemas: nil, schemaReason: nil, intercept: InterceptPatterns([testHost])).error
        }
        func rewrite(_ sets: [String: String]? = nil, remove: [String]? = nil) -> MockResponse {
            MockResponse(kind: .success, passthrough: true, requestHeaders: sets, removeRequestHeaders: remove)
        }
        for name in ["grpc", "http"] {
            XCTAssertEqual(refusal(rewrite([":authority": "other.example.test"]), protocol: name)?.hasPrefix("requestHeaders.:authority: a pseudo-header"), true, name)
            XCTAssertEqual(refusal(rewrite(remove: ["x-a", ":path"]), protocol: name)?.hasPrefix("removeRequestHeaders[1]: a pseudo-header"), true, name)
            for framing in ["content-length", "TE", "transfer-encoding"] {
                XCTAssertEqual(refusal(rewrite([framing: "1"]), protocol: name)?.hasPrefix("requestHeaders.\(framing): \(framing.lowercased()) frames the request"), true, framing)
            }
            XCTAssertEqual(refusal(rewrite(["": "x"]), protocol: name), "requestHeaders: an empty name")
            XCTAssertEqual(refusal(rewrite(remove: [""]), protocol: name), "removeRequestHeaders[0]: an empty name")
            XCTAssertEqual(refusal(rewrite(["Host": "other"]), protocol: name)?.hasPrefix("requestHeaders.Host: host is the request's authority"), true)
            XCTAssertEqual(refusal(rewrite(["connection": "close"]), protocol: name)?.hasPrefix("requestHeaders.connection: connection belongs to one connection"), true)
            XCTAssertEqual(refusal(rewrite(["x device": "1"]), protocol: name)?.hasPrefix("requestHeaders.x device: not a header name"), true)
            XCTAssertEqual(refusal(rewrite(["x-a": "one\r\nx-b: two"]), protocol: name)?.hasPrefix("requestHeaders.x-a: the value holds a line break"), true)
            XCTAssertEqual(refusal(rewrite(["X-A": "1", "x-a": "2"]), protocol: name)?.contains("named twice"), true)
            XCTAssertEqual(refusal(rewrite(["x-a": "1"], remove: ["X-A"]), protocol: name)?.hasPrefix("removeRequestHeaders[0]: X-A is set in requestHeaders too"), true)

            // Requests that never reach the backend.
            for (answer, response) in [
                ("body", MockResponse(kind: .success, bodyJSON: "{}", requestHeaders: ["x-a": "1"])),
                ("error", MockResponse(kind: .error, grpcStatus: "internal", requestHeaders: ["x-a": "1"])),
                ("bodyBase64", MockResponse(kind: .success, bodyBase64: "AA==", removeRequestHeaders: ["x-a"])),
                ("reset", MockResponse(kind: .success, reset: true, requestHeaders: ["x-a": "1"])),
                ("body", MockResponse(kind: .success, bodyJSON: "{}", passthrough: true, requestHeaders: ["x-a": "1"])),
            ] {
                let error = refusal(response, protocol: name)
                XCTAssertEqual(error?.contains("a rule that answers with \(answer) never sends it there"), true, error ?? "taken: \(answer)")
            }
            XCTAssertEqual(refusal(MockResponse(kind: .success, requestHeaders: ["x-a": "1"]), protocol: name),
                           "requestHeaders changes a request on its way to the backend: give passthrough: true with it")

            XCTAssertNil(refusal(rewrite(["x-device-model": "iPhone 17 Pro"], remove: ["x-debug"]), protocol: name))
            XCTAssertNil(refusal(MockResponse(kind: .success, bodyJSON: nil, passthrough: true, requestHeaders: [:], removeRequestHeaders: [])), "empty: nothing to rewrite")
        }
    }

    /// `method: "*"` with no protocol fires for every gRPC call: said, not
    /// warned as a rule that never fires.
    func testAnyMethodIsSaidToMeanGRPCCalls() throws {
        let warnings = MockValidation.check(MockRuleDraft(match: MockMatch(method: "*"), response: MockResponse(kind: .success, passthrough: true, requestHeaders: ["x-a": "1"])),
                                            schemas: nil, schemaReason: nil, intercept: InterceptPatterns([testHost])).warnings
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings.first?.contains("matches every gRPC call and no HTTP one") == true, warnings.first ?? "")
        XCTAssertFalse(warnings.first?.contains("never fires") == true)
    }
}
