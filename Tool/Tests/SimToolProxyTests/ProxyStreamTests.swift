import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOSSL
import SimToolCore
import SimToolNetworkLogger
@testable import SimToolProxy
import XCTest

/// gRPC streams through the proxy: a live one written into between the
/// backend's messages, ended or cut; and streams a rule answers step by step.
final class ProxyStreamTests: XCTestCase {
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

    /// Starts a call and answers its frames once it ends.
    private func start(_ client: TestClient, _ path: String, _ message: [UInt8] = [0x0A, 0x01, 0x61]) -> Task<[HTTP2Frame.FramePayload], Error> {
        Task.detached { try client.request(grpcRequest(path), body: GRPCMessage(compressed: false, payload: message).framed) }
    }

    private func openSession(_ path: String) async throws -> String {
        for _ in 0..<100 {
            if let open = proxy.openStreams.first(where: { $0.path == path }) { return open.session }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestTimeout()
    }

    private func messages(_ frames: [HTTP2Frame.FramePayload]) -> [[UInt8]] {
        var reader = GRPCMessageReader()
        return reader.append(frames.dataBytes).map(\.payload)
    }

    func testAMessagePutIntoALiveStreamWaitsForTheBackendsMessageToEnd() async throws {
        let client = try client()
        defer { client.close() }
        let call = start(client, "/simtool.test.v1.Auth/Chat")
        let session = try await openSession("/simtool.test.v1.Auth/Chat")
        // The backend is in the middle of its first message now.
        try await Task.sleep(for: .milliseconds(150))
        let injected: [UInt8] = [0x0A, 0x08] + Array("injected".utf8)
        try await proxy.inject(session: session, json: nil, bytes: Data(injected))
        let frames = try await call.value
        XCTAssertEqual(messages(frames), [[0x0A, 0x05] + Array("first".utf8), injected, [0x0A, 0x06] + Array("second".utf8)], "whole messages, in order")
        XCTAssertEqual(frames.header("grpc-status"), "0")

        let events = sink.wait { $0.contains { $0.stream?.kind == .disconnected } }.filter { $0.stream?.sessionId == session }
        let inbound = events.filter { $0.stream?.direction == .incoming }
        XCTAssertEqual(inbound.count, 3)
        XCTAssertEqual(inbound[1].stream?.metadata["simtool"], "injected")
        XCTAssertEqual(try ProtoJSONValue.parse(try XCTUnwrap(inbound[1].stream?.payloadPreview))["name"], .string("injected"))
    }

    func testAMessageAsJSONThroughTheSchema() async throws {
        let client = try client()
        defer { client.close() }
        let call = start(client, "/simtool.test.v1.Auth/Chat")
        let session = try await openSession("/simtool.test.v1.Auth/Chat")
        try await proxy.inject(session: session, json: #"{"name":"from JSON"}"#, bytes: nil)
        let frames = try await call.value
        XCTAssertTrue(messages(frames).contains([0x0A, 0x09] + Array("from JSON".utf8)))
        do {
            try await proxy.inject(session: session, json: "{}", bytes: nil)
            XCTFail("the stream had ended")
        } catch {}
    }

    func testEndingALiveStreamWithItsTrailers() async throws {
        let client = try client()
        defer { client.close() }
        let call = start(client, "/simtool.test.v1.Auth/Chat")
        let session = try await openSession("/simtool.test.v1.Auth/Chat")
        try await proxy.endStream(session: session, status: "notFound", message: "gone away", trailers: ["x-why": "test"])
        let frames = try await call.value
        XCTAssertEqual(frames.header("grpc-status"), "5")
        XCTAssertEqual(frames.header("grpc-message"), "gone away")
        XCTAssertEqual(frames.header("x-why"), "test")
        let end = sink.wait { $0.contains { $0.stream?.kind == .disconnected } }.last { $0.stream?.kind == .disconnected }
        XCTAssertEqual(end?.stream?.code, 5)
        XCTAssertEqual(end?.stream?.metadata["simtool"], "ended")
        XCTAssertTrue(proxy.openStreams.isEmpty)
    }

    func testCuttingALiveStreamOff() async throws {
        let client = try client()
        defer { client.close() }
        let call = start(client, "/simtool.test.v1.Auth/Chat")
        let session = try await openSession("/simtool.test.v1.Auth/Chat")
        try await proxy.cutStream(session: session)
        let frames = try await call.value
        guard case .rstStream? = frames.last else { return XCTFail("not cut: \(frames)") }
        let event = sink.wait { $0.contains { $0.stream?.kind == .error } }.last { $0.stream?.kind == .error }
        XCTAssertEqual(event?.stream?.metadata["simtool"], "reset")
    }

    func testARuleAnswersAStreamStepByStep() async throws {
        rules.add(MockRuleDraft(match: MockMatch(method: "*/Watch"), response: MockResponse(kind: .success, stream: [
            MockStreamStep(message: #"{"name":"one"}"#, delayMs: 100),
            MockStreamStep(bodyBase64: Data([0x0A, 0x03] + Array("two".utf8)).base64EncodedString()),
            MockStreamStep(end: MockStreamEnd(grpcStatus: "ok", trailers: ["x-mock": "yes"])),
        ])))
        let client = try client()
        defer { client.close() }
        let frames = try await start(client, "/simtool.test.v1.Auth/Watch").value
        XCTAssertEqual(messages(frames), [[0x0A, 0x03] + Array("one".utf8), [0x0A, 0x03] + Array("two".utf8)])
        XCTAssertEqual(frames.header("grpc-status"), "0")
        XCTAssertEqual(frames.header("x-mock"), "yes")
        XCTAssertEqual(BackendCounter.shared.count("/simtool.test.v1.Auth/Watch"), 0)
        let events = sink.wait { $0.contains { $0.stream?.kind == .disconnected } }.filter { $0.stream != nil }
        XCTAssertEqual(events.map(\.stream!.kind), [.connected, .message, .message, .message, .disconnected])
        XCTAssertTrue(events.allSatisfy(\.mocked))
        XCTAssertEqual(events.filter { $0.stream?.direction == .incoming }.map { $0.stream?.metadata["simtool"] }, ["mock", "mock"])
    }

    func testAHeldStreamIsWrittenIntoAndEndedThroughTheAPI() async throws {
        let rule = rules.add(MockRuleDraft(match: MockMatch(method: "*/Watch"), response: MockResponse(kind: .success, stream: [
            MockStreamStep(message: #"{"name":"hello"}"#, hold: true),
        ])))
        let client = try client()
        defer { client.close() }
        let call = start(client, "/simtool.test.v1.Auth/Watch")
        let session = try await openSession("/simtool.test.v1.Auth/Watch")
        XCTAssertEqual(proxy.openStreams.first?.mockRuleId, rule.id)
        try await proxy.inject(session: session, json: #"{"name":"later"}"#, bytes: nil)
        try await Task.sleep(for: .milliseconds(100))
        // The rule goes: the stream it held ends with it.
        proxy.endStreams(ofRule: rule.id)
        let frames = try await call.value
        XCTAssertEqual(messages(frames).count, 2)
        XCTAssertEqual(frames.header("grpc-status"), "14")
    }

    func testStreamStepsAreCheckedAsTheRuleIsPosted() throws {
        let schemas = try ProxyMockTests.schemas()
        let bad = MockValidation.check(MockRuleDraft(match: MockMatch(method: "*/Watch"), response: MockResponse(kind: .success, stream: [
            MockStreamStep(message: #"{"name":"ok"}"#), MockStreamStep(message: #"{"nmae":"x"}"#),
        ])), schemas: schemas, schemaReason: nil, intercept: InterceptPatterns([testHost]))
        XCTAssertTrue(bad.error?.contains("stream[1].message.nmae") == true, bad.error ?? "taken")
        let badStatus = MockValidation.check(MockRuleDraft(match: MockMatch(method: "*/Watch"), response: MockResponse(kind: .success, stream: [
            MockStreamStep(end: MockStreamEnd(grpcStatus: "exploded")),
        ])), schemas: nil, schemaReason: nil, intercept: InterceptPatterns([testHost]))
        XCTAssertNotNil(badStatus.error)
    }
}
