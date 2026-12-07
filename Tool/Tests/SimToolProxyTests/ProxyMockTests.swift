import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOSSL
import SimToolCore
import SimToolNetworkLogger
@testable import SimToolProxy
import XCTest

/// The proxy with the project's schemas and mock rules: messages read
/// through their descriptors, sensitive parts hidden by the project's option
/// marks, and requests answered by rules from the moment they are posted.
final class ProxyMockTests: XCTestCase {
    private var certificates: TestCertificates!
    private var backend: TestBackend!
    private var proxy: ProxyServer!
    private var sink: RecordSink!
    private var rules: MockRuleRegistry!
    private let token = "test-token-0123456789"
    private let marks = ["simtool.test.v1.field_mark", "simtool.test.v1.message_mark", "simtool.test.v1.method_mark"]

    static func schemas() throws -> ProxySchemas {
        let pool = try DescriptorPool(descriptorSets: [try XCTUnwrap(Data(base64Encoded: Fixtures.descriptorSetBase64))])
        return ProxySchemas(pool: pool, sensitive: SensitiveOptions(extensionNames: ["simtool.test.v1.field_mark", "simtool.test.v1.message_mark", "simtool.test.v1.method_mark"], pool: pool), key: "test")
    }

    override func setUp() async throws {
        BackendCounter.shared.reset()
        certificates = try await TestCertificates.make()
        backend = try TestBackend(certificates: certificates)
        sink = RecordSink()
        rules = MockRuleRegistry()
        let bodies = ProxyBodies()
        bodies.schemas = try Self.schemas()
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

    private var login: [UInt8] { Array(Data(base64Encoded: Fixtures.sensitiveLoginBase64)!) }

    private func call(_ client: TestClient, _ path: String, _ message: [UInt8]) throws -> [HTTP2Frame.FramePayload] {
        try client.request(grpcRequest(path), body: GRPCMessage(compressed: false, payload: message).framed)
    }

    private func decodedProfile(_ frames: [HTTP2Frame.FramePayload]) throws -> ProtoJSONValue {
        var reader = GRPCMessageReader()
        let message = try XCTUnwrap(reader.append(frames.dataBytes).first)
        return try ProtoJSON.decode(Data(message.payload), messageType: "simtool.test.v1.Profile", pool: try Self.schemas().pool)
    }

    private func lastCall(_ path: String) throws -> NetworkLoggerEvent {
        try XCTUnwrap(sink.wait { $0.contains { $0.request.path == path && $0.stream == nil } }.last { $0.request.path == path && $0.stream == nil })
    }

    // MARK: - Schemas

    func testMessagesReadThroughTheirSchemaWithMarkedPartsHidden() throws {
        let client = try client()
        defer { client.close() }
        let frames = try call(client, "/simtool.test.v1.Auth/Lookup", login)
        XCTAssertEqual(frames.header("grpc-status"), "0")
        let event = try lastCall("/simtool.test.v1.Auth/Lookup")
        XCTAssertEqual(event.rawMetadata["schema"], .string("simtool.test.v1.Profile"))
        let request = try ProtoJSONValue.parse(try XCTUnwrap(event.request.bodyPreview))
        XCTAssertEqual(request["user"], .string("alice"))
        XCTAssertEqual(request["password"], .string("<redacted>"))
        XCTAssertEqual(request["tokens"], .string("<redacted>"), "named like a secret: hidden by its name")
        XCTAssertEqual(request["pin"], .string("1234"), "a mark the project did not name hides nothing")
        XCTAssertFalse(event.request.bodyPreview!.contains("hunter2"))
        let response = try ProtoJSONValue.parse(try XCTUnwrap(event.response?.bodyPreview))
        XCTAssertEqual(response["name"], .string("Alice"))
        XCTAssertEqual(response["card"], .string("<redacted>"), "a marked message is hidden wherever it is")
        XCTAssertEqual(response["cards"], .array([.string("<redacted>"), .string("<redacted>")]), "each element of a repeated one")
        XCTAssertEqual(response["login"], .string("<redacted>"), "a marked message-typed field is hidden whole")
        XCTAssertNil(event.rawMetadata["responseBase64"], "the bytes of a body the log hides parts of are not kept beside it")
    }

    func testAMarkedMethodKeepsNoBodies() throws {
        let client = try client()
        defer { client.close() }
        _ = try call(client, "/simtool.test.v1.Auth/SignIn", login)
        let event = try lastCall("/simtool.test.v1.Auth/SignIn")
        XCTAssertNil(event.request.bodyPreview)
        XCTAssertNil(event.response?.bodyPreview)
        XCTAssertNil(event.rawMetadata["responseBase64"])
        XCTAssertEqual(event.rawMetadata["redacted"], .string("method"))
        XCTAssertEqual(event.request.messageByteCount, login.count, "sizes stay")
    }

    func testAStreamingMethodIsASessionFromItsFirstMessage() throws {
        let client = try client()
        defer { client.close() }
        _ = try call(client, "/simtool.test.v1.Auth/Watch", [0x0A, 0x01, 0x61])
        let events = sink.wait { $0.contains { $0.stream?.kind == .disconnected } }.filter { $0.stream != nil }
        XCTAssertEqual(events.map(\.stream!.kind), [.connected, .message, .message, .disconnected], "one message each way, known to stream by its descriptor")
    }

    // MARK: - Mocks

    func testAUnaryCallAnsweredByARuleFromItsJSONBody() throws {
        let created = rules.add(MockRuleDraft(match: MockMatch(method: "*/Lookup"), response: MockResponse(kind: .success, bodyJSON: #"{"name":"Mocked","cards":[{"number":"9"}]}"#)))
        let client = try client()
        defer { client.close() }
        let frames = try call(client, "/simtool.test.v1.Auth/Lookup", login)
        XCTAssertEqual(frames.header("grpc-status"), "0")
        let profile = try decodedProfile(frames)
        XCTAssertEqual(profile["name"], .string("Mocked"))
        XCTAssertEqual(BackendCounter.shared.count("/simtool.test.v1.Auth/Lookup"), 0, "the backend is not called")
        let event = try lastCall("/simtool.test.v1.Auth/Lookup")
        XCTAssertTrue(event.mocked)
        XCTAssertEqual(event.mockRuleId, created.id)
        XCTAssertNotNil(event.response?.bodyPreview)
        XCTAssertEqual(proxy.mocks?.hits()[created.id], 1)
    }

    func testAnErrorRuleAnswersWithItsStatus() throws {
        rules.add(MockRuleDraft(match: MockMatch(method: "*/Lookup"), response: MockResponse(kind: .error, grpcStatus: "notFound", message: "no such user", trailers: ["x-reason": "test"])))
        let client = try client()
        defer { client.close() }
        let frames = try call(client, "/simtool.test.v1.Auth/Lookup", login)
        XCTAssertEqual(frames.header("grpc-status"), "5")
        XCTAssertEqual(frames.header("grpc-message"), "no such user", "gRPC percent-encodes outside 0x20–0x7E only")
        XCTAssertEqual(frames.header("x-reason"), "test")
        XCTAssertTrue(frames.dataBytes.isEmpty)
        let event = try lastCall("/simtool.test.v1.Auth/Lookup")
        XCTAssertEqual(event.response?.grpcStatusCode, "5")
        XCTAssertEqual(event.response?.grpcStatusMessage, "no such user")
    }

    func testMatchBodySeesTheRealValuesOfHiddenFields() throws {
        rules.add(MockRuleDraft(match: MockMatch(method: "*/Lookup", bodyMatch: .object(["password": .string("wrong")])), response: MockResponse(kind: .error, grpcStatus: "unauthenticated")))
        let right = rules.add(MockRuleDraft(match: MockMatch(method: "*/Lookup", bodyMatch: .object(["password": .string("hunter2")])), response: MockResponse(kind: .error, grpcStatus: "permissionDenied")))
        let client = try client()
        defer { client.close() }
        let frames = try call(client, "/simtool.test.v1.Auth/Lookup", login)
        XCTAssertEqual(frames.header("grpc-status"), "7")
        let event = try lastCall("/simtool.test.v1.Auth/Lookup")
        XCTAssertEqual(event.mockRuleId, right.id)
        XCTAssertFalse(event.request.bodyPreview?.contains("hunter2") ?? true)
    }

    func testBytesAResetAndAHeldBackAnswer() throws {
        let client = try client()
        defer { client.close() }
        let bytes: [UInt8] = [0x0A, 0x02, 0x68, 0x69]
        let base64 = rules.add(MockRuleDraft(match: MockMatch(method: "/test.Echo/Unary", times: 1), response: MockResponse(kind: .success, bodyBase64: Data(bytes).base64EncodedString())))
        var frames = try call(client, "/test.Echo/Unary", [0x08, 0x01])
        XCTAssertEqual(frames.dataBytes, GRPCMessage(compressed: false, payload: bytes).framed)
        // `times: 1`: the next one goes to the backend.
        frames = try call(client, "/test.Echo/Unary", [0x08, 0x01])
        XCTAssertEqual(frames.dataBytes, GRPCMessage(compressed: false, payload: [0x08, 0x01]).framed)
        XCTAssertEqual(proxy.mocks?.hits()[base64.id], 1)

        rules.add(MockRuleDraft(match: MockMatch(method: "/test.Echo/Fail"), response: MockResponse(kind: .success, reset: true)))
        frames = try call(client, "/test.Echo/Fail", [])
        guard case .rstStream? = frames.last else { return XCTFail("not reset: \(frames)") }

        rules.add(MockRuleDraft(match: MockMatch(method: "/test.Echo/ServerStream"), response: MockResponse(kind: .success, passthrough: true), delayMs: 400))
        let started = Date()
        frames = try call(client, "/test.Echo/ServerStream", [0x08, 0x03])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.4)
        XCTAssertEqual(frames.header("grpc-status"), "0", "the backend's own answer")
        XCTAssertEqual(BackendCounter.shared.count("/test.Echo/ServerStream"), 1)
    }

    func testAnHTTPRule() throws {
        rules.add(MockRuleDraft(match: MockMatch(method: "/v1/profile", host: testHost), response: MockResponse(kind: .success, bodyJSON: #"{"error":"maintenance"}"#, httpStatus: 503, headers: ["Retry-After": "5"])))
        let client = try client()
        defer { client.close() }
        let frames = try client.request([":method": "GET", ":scheme": "https", ":path": "/v1/profile?x=1", ":authority": testHost], body: nil)
        XCTAssertEqual(frames.header(":status"), "503")
        XCTAssertEqual(frames.header("retry-after"), "5")
        XCTAssertEqual(String(decoding: frames.dataBytes, as: UTF8.self), #"{"error":"maintenance"}"#)
        XCTAssertEqual(BackendCounter.shared.count("/v1/profile?x=1"), 0)
        let event = try XCTUnwrap(sink.wait { $0.contains { $0.networkProtocol == .http } }.first { $0.networkProtocol == .http })
        XCTAssertTrue(event.mocked)
        XCTAssertEqual(event.response?.statusCode, 503)
    }

    func testAddingARuleDoesNotStartAnotherRulesCountOver() throws {
        let first = rules.add(MockRuleDraft(match: MockMatch(method: "/test.Echo/Unary", times: 1), response: MockResponse(kind: .error, grpcStatus: "unavailable")))
        let client = try client()
        defer { client.close() }
        XCTAssertEqual(try call(client, "/test.Echo/Unary", [0x08, 0x01]).header("grpc-status"), "14")
        rules.add(MockRuleDraft(match: MockMatch(method: "/test.Echo/Other"), response: MockResponse(kind: .error, grpcStatus: "internal")))
        XCTAssertEqual(try call(client, "/test.Echo/Unary", [0x08, 0x01]).header("grpc-status"), "0", "`times` still spent")
        XCTAssertEqual(proxy.mocks?.hits()[first.id], 1)
    }

    /// What the viewer's "Copy as YAML mock" writes for a call without
    /// schemas (WebViewerLogicTests checks the text), read by the tests'
    /// parser, answers with the same bytes.
    func testACopiedRuleAnswersTheSame() throws {
        let yaml = """
        name: copied
        app: com.example.app
        mocks:
          - method: "*/Unary"
            bodyBase64: "CgVoZWxsbw=="
        steps:
          - wait: 0.1
        """
        let test = try TestDefinitionParser.parse(yaml)
        let draft = try XCTUnwrap(test.mocks.first?.draft)
        XCTAssertEqual(draft.response.bodyBase64, "CgVoZWxsbw==")
        rules.add(draft)
        let client = try client()
        defer { client.close() }
        let frames = try call(client, "/test.Echo/Unary", [0x08, 0x01])
        XCTAssertEqual(frames.dataBytes, GRPCMessage(compressed: false, payload: Array(Data(base64Encoded: "CgVoZWxsbw==")!)).framed)
    }

    // MARK: - Rules as they are posted

    func testARuleWhoseBodyDoesNotFitIsRefusedWithThePath() throws {
        let schemas = try Self.schemas()
        let bad = MockValidation.check(MockRuleDraft(match: MockMatch(method: "*/Lookup"), response: MockResponse(kind: .success, bodyJSON: #"{"cards":[{"numbr":"1"}]}"#)), schemas: schemas, schemaReason: nil, intercept: InterceptPatterns([testHost]))
        XCTAssertTrue(bad.error?.contains("body.cards[0].numbr") == true, bad.error ?? "taken")
        XCTAssertTrue(bad.error?.contains("/simtool.test.v1.Auth/Lookup") == true, bad.error ?? "")

        let good = MockValidation.check(MockRuleDraft(match: MockMatch(method: "*/Lookup", host: "other.example.org"), response: MockResponse(kind: .success, bodyJSON: #"{"name":"x"}"#)), schemas: schemas, schemaReason: nil, intercept: InterceptPatterns([testHost]))
        XCTAssertNil(good.error)
        XCTAssertEqual(good.warnings.count, 1, "a host the proxy does not decrypt")

        let noMethod = MockValidation.check(MockRuleDraft(match: MockMatch(method: "*/Nothing"), response: MockResponse(kind: .success, bodyJSON: "{}")), schemas: schemas, schemaReason: nil, intercept: InterceptPatterns([testHost]))
        XCTAssertNotNil(noMethod.error)

        let schemaless = MockValidation.check(MockRuleDraft(match: MockMatch(method: "*/Lookup"), response: MockResponse(kind: .success, bodyJSON: "{}")), schemas: nil, schemaReason: "buf is not installed", intercept: InterceptPatterns([testHost]))
        XCTAssertTrue(schemaless.error?.contains("no schema") == true && schemaless.error?.contains("buf is not installed") == true, schemaless.error ?? "")
        XCTAssertNil(MockValidation.check(MockRuleDraft(match: MockMatch(method: "*/Lookup"), response: MockResponse(kind: .error, grpcStatus: "internal")), schemas: nil, schemaReason: nil, intercept: InterceptPatterns([testHost])).error, "errors need no schema")
        XCTAssertNil(MockValidation.check(MockRuleDraft(match: MockMatch(method: "*/Lookup"), response: MockResponse(kind: .success, bodyBase64: "CgVoZWxsbw==")), schemas: nil, schemaReason: nil, intercept: InterceptPatterns([testHost])).error, "bytes need no schema")
    }

    // Only these wait for the schemas when posted as the server starts.
    func testTheRulesThatNeedTheSchemas() {
        func needs(_ response: MockResponse, _ match: MockMatch = MockMatch(method: "*/Lookup")) -> Bool {
            MockValidation.needsSchemas(MockRuleDraft(match: match, response: response))
        }
        XCTAssertTrue(needs(MockResponse(kind: .success, bodyJSON: "{}")))
        XCTAssertTrue(needs(MockResponse(kind: .success, stream: [MockStreamStep(message: "{}"), MockStreamStep(hold: true)])))
        XCTAssertTrue(needs(MockResponse(kind: .error, grpcStatus: "internal"), MockMatch(method: "*/Lookup", bodyMatch: .object([:]))), "matchBody")
        XCTAssertFalse(needs(MockResponse(kind: .error, grpcStatus: "internal")))
        XCTAssertFalse(needs(MockResponse(kind: .success, bodyBase64: "CgVoZWxsbw==")))
        XCTAssertFalse(needs(MockResponse(kind: .success, stream: [MockStreamStep(bodyBase64: "AA=="), MockStreamStep(hold: true)])))
        XCTAssertFalse(needs(MockResponse(kind: .success, bodyJSON: "{}", httpStatus: 200), MockMatch(method: "/v1/profile")), "HTTP")
    }

    func testARuleReadAsGRPCForAnHTTPPathSaysSo() throws {
        func warnings(_ method: String, _ response: MockResponse, protocol name: String? = nil, schemas: ProxySchemas? = nil) -> [String] {
            MockValidation.check(MockRuleDraft(match: MockMatch(method: method, networkProtocol: name), response: response, delayMs: 1500),
                                 schemas: schemas, schemaReason: nil, intercept: InterceptPatterns([testHost])).warnings
        }
        let held = MockResponse(kind: .success, passthrough: true)
        XCTAssertEqual(warnings("/delay/0", held).count, 1)
        XCTAssertTrue(warnings("/delay/0", held).first?.contains("protocol: http") == true)
        XCTAssertEqual(warnings("/h1/*", MockResponse(kind: .success, reset: true)).count, 1)
        XCTAssertEqual(warnings("/delay/0", held, protocol: "http"), [], "said")
        XCTAssertEqual(warnings("/delay/0", held, protocol: "grpc"), [], "meant")
        XCTAssertEqual(warnings("*/GetFeed", held), [])
        XCTAssertEqual(warnings("/pkg.v1.Feed/Get", held), [])
        XCTAssertEqual(warnings("/v1/x", MockResponse(kind: .error, grpcStatus: "internal")), [], "an error is gRPC's")
        let schemas = try Self.schemas()
        XCTAssertEqual(warnings("*/Lookup", held, schemas: schemas), [])
        XCTAssertTrue(warnings("/pkg.v1.Feed/Get", held, schemas: schemas).first?.contains("no gRPC method in the schemas") == true)
    }

    func testRuleProtocols() {
        XCTAssertEqual(MockEngine.protocolName(of: MockRule(id: "a", match: MockMatch(method: "*/Get"), response: MockResponse(kind: .success))), "grpc")
        XCTAssertEqual(MockEngine.protocolName(of: MockRule(id: "b", match: MockMatch(method: "/v1/x"), response: MockResponse(kind: .success, httpStatus: 200))), "http")
        XCTAssertEqual(MockEngine.protocolName(of: MockRule(id: "c", match: MockMatch(method: "/v1/x", httpMethod: "POST"), response: MockResponse(kind: .success))), "http")
        XCTAssertTrue(MockEngine.glob("*/GetSettings", "/pkg.Svc/GetSettings"))
        XCTAssertFalse(MockEngine.glob("*/GetSettings", "/pkg.Svc/GetSettingsV2"))
        XCTAssertTrue(MockEngine.glob("/pkg.*/Get*", "/pkg.Svc/GetSettings"))
        XCTAssertTrue(MockEngine.glob("*.example.com", "api.example.com"))
        XCTAssertFalse(MockEngine.glob("ab*b", "ab"))
    }
}

/// The schema store: a set built by the project's command, kept by its key.
final class SchemaStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-schemas-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try XCTUnwrap(Data(base64Encoded: Fixtures.descriptorSetBase64)).write(to: root.appendingPathComponent("set.binpb"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func store(generate: String, key: String? = "echo v1") -> SchemaStore {
        SchemaStore(configuration: .init(generate: generate, cacheKey: key), sensitiveOptions: ["simtool.test.v1.field_mark", "simtool.missing.mark"],
                    projectRoot: root, cacheDirectory: root.appendingPathComponent(".simtool/cache/protobuf"), log: { _ in })
    }

    private var builds: Int {
        ((try? String(contentsOf: root.appendingPathComponent("builds.txt"), encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    func testTheSameKeyDoesNotBuildAgain() async throws {
        let generate = "echo built >> builds.txt && cp set.binpb {output}"
        let first = store(generate: generate)
        await first.load(forcingBuild: false)
        XCTAssertEqual(first.status.state, "ready")
        XCTAssertEqual(first.status.key, "v1")
        XCTAssertGreaterThan(first.status.methods, 0)
        XCTAssertNotNil(first.schemas)
        XCTAssertTrue(first.status.warnings.contains { $0.contains("simtool.missing.mark") }, "an option mark the schemas do not declare is said")
        await store(generate: generate).load(forcingBuild: false)
        XCTAssertEqual(builds, 1, "a second server with the same key takes the cached set")
        await store(generate: generate, key: "echo v2").load(forcingBuild: false)
        XCTAssertEqual(builds, 2, "a new key builds")
        _ = await store(generate: generate).refresh()
        XCTAssertEqual(builds, 3, "refresh builds whatever the key")
    }

    func testAFailedBuildKeepsTheLastSet() async throws {
        await store(generate: "cp set.binpb {output}").load(forcingBuild: false)
        let failing = store(generate: "echo nope >&2; exit 3", key: "echo v2")
        await failing.load(forcingBuild: false)
        XCTAssertEqual(failing.status.state, "stale")
        XCTAssertEqual(failing.status.key, "v1")
        XCTAssertTrue(failing.status.reason?.contains("exited 3") == true, failing.status.reason ?? "")
        XCTAssertNotNil(failing.schemas)
    }

    func testWithoutAnySetTheProxyHasNoSchemas() async throws {
        let failing = store(generate: "exit 1")
        await failing.load(forcingBuild: false)
        XCTAssertEqual(failing.status.state, "failed")
        XCTAssertNil(failing.schemas)
        let outcome = MockValidation.check(MockRuleDraft(match: MockMatch(method: "*/Lookup"), response: MockResponse(kind: .success, bodyJSON: "{}")),
                                           schemas: failing.schemas, schemaReason: failing.status.reason, intercept: InterceptPatterns([testHost]))
        XCTAssertTrue(outcome.error?.contains("no schema") == true, outcome.error ?? "")
    }

    // A rule posted as the server starts waits for the first set, not refused.
    func testTheFirstSetCanBeWaitedFor() throws {
        let slow = store(generate: "sleep 1 && cp set.binpb {output}")
        slow.start()
        defer { slow.stop() }
        XCTAssertEqual(slow.status.state, "building", "building from the first moment")
        let started = Date()
        slow.waitWhileBuilding(upTo: 0.1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.9, "the wait is bounded")
        slow.waitWhileBuilding(upTo: 30)
        XCTAssertEqual(slow.status.state, "ready")
        XCTAssertNotNil(slow.schemas)
    }

    func testReadyMadeSetsLoadWithoutACommand() async throws {
        let store = SchemaStore(configuration: .init(descriptorSets: [root.appendingPathComponent("set.binpb").path]), sensitiveOptions: [],
                                projectRoot: root, cacheDirectory: root.appendingPathComponent("cache"), log: { _ in })
        await store.load(forcingBuild: false)
        XCTAssertEqual(store.status.state, "ready")
        XCTAssertNotNil(store.schemas?.method("/simtool.test.v1.Auth/Lookup"))
    }
}
