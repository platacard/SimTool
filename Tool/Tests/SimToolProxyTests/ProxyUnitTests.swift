import Foundation
import SimToolCore
import SimToolNetworkLogger
@testable import SimToolProxy
import XCTest

/// A ClientHello as an app sends it, in one TLS record or in several.
func clientHello(serverName: String?, protocols: [String], recordSize: Int = 16_384) -> [UInt8] {
    func u16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
    var extensions: [UInt8] = []
    if let serverName {
        let name = Array(serverName.utf8)
        let entry = [UInt8(0)] + u16(name.count) + name
        let list = u16(entry.count) + entry
        extensions += u16(0x0000) + u16(list.count) + list
    }
    if !protocols.isEmpty {
        let entries = protocols.flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) }
        let list = u16(entries.count) + entries
        extensions += u16(0x0010) + u16(list.count) + list
    }
    // supported_versions, as TLS 1.3 clients send it: skipped by the reader.
    extensions += u16(0x002B) + u16(3) + [2, 0x03, 0x04]
    var body: [UInt8] = [0x03, 0x03] + [UInt8](repeating: 7, count: 32)
    body += [32] + [UInt8](repeating: 1, count: 32)
    body += u16(4) + [0x13, 0x01, 0x13, 0x02]
    body += [1, 0]
    body += u16(extensions.count) + extensions
    let handshake = [UInt8(1), UInt8(body.count >> 16), UInt8(body.count >> 8 & 0xFF), UInt8(body.count & 0xFF)] + body
    var records: [UInt8] = []
    var offset = 0
    while offset < handshake.count {
        let chunk = handshake[offset..<min(handshake.count, offset + recordSize)]
        records += [0x16, 0x03, 0x01] + u16(chunk.count) + chunk
        offset += chunk.count
    }
    return records
}

final class ClientHelloTests: XCTestCase {
    func testReadsTheNameAndTheProtocols() {
        let bytes = clientHello(serverName: "API.Example.com", protocols: ["h2", "http/1.1"])
        XCTAssertEqual(ClientHello.parse(bytes), .hello(ClientHello(serverName: "api.example.com", applicationProtocols: ["h2", "http/1.1"])))
    }

    func testAHelloInSeveralRecordsIsPutTogether() {
        let bytes = clientHello(serverName: "api.example.com", protocols: ["h2"], recordSize: 20)
        XCTAssertGreaterThan(bytes.filter { $0 == 0x16 }.count, 3)
        XCTAssertEqual(ClientHello.parse(bytes), .hello(ClientHello(serverName: "api.example.com", applicationProtocols: ["h2"])))
    }

    func testAPartialHelloWaitsForTheRest() {
        let bytes = clientHello(serverName: "api.example.com", protocols: ["h2"], recordSize: 40)
        for cut in [1, 4, 5, 30, 45, bytes.count - 1] {
            XCTAssertEqual(ClientHello.parse(Array(bytes.prefix(cut))), .needMore, "cut at \(cut)")
        }
    }

    func testWithoutNameOrProtocols() {
        XCTAssertEqual(ClientHello.parse(clientHello(serverName: nil, protocols: [])), .hello(ClientHello(serverName: nil, applicationProtocols: [])))
    }

    func testOtherProtocolsAreNotTLS() {
        XCTAssertEqual(ClientHello.parse(Array("GET / HTTP/1.1\r\n".utf8)), .notTLS)
        XCTAssertEqual(ClientHello.parse(Array("PRI * HTTP/2.0\r\n".utf8)), .notTLS)
        XCTAssertEqual(ClientHello.parse([]), .needMore)
    }

    func testBrokenHandshakesAreMalformedNotACrash() {
        XCTAssertEqual(ClientHello.parse([0x16, 0x03, 0x01, 0x00, 0x04, 0x02, 0x00, 0x00, 0x00]), .malformed)
        var truncatedExtensions = clientHello(serverName: "a.example.com", protocols: ["h2"])
        truncatedExtensions[truncatedExtensions.count - 9] = 0xFF
        _ = ClientHello.parse(truncatedExtensions)
        for _ in 0..<2_000 {
            let random = [UInt8(0x16), 0x03, 0x01, 0x00, UInt8.random(in: 1...60)] + (0..<Int.random(in: 0...80)).map { _ in UInt8.random(in: 0...255) }
            _ = ClientHello.parse(random)
        }
    }
}

final class InterceptPolicyTests: XCTestCase {
    func testPatterns() {
        let patterns = InterceptPatterns(["api.example.com", "*.example.net", "10.1.2.3"])
        XCTAssertTrue(patterns.matches("api.example.com"))
        XCTAssertTrue(patterns.matches("API.EXAMPLE.COM"))
        XCTAssertFalse(patterns.matches("www.api.example.com"))
        XCTAssertTrue(patterns.matches("chat.example.net"))
        XCTAssertTrue(patterns.matches("a.b.example.net"))
        XCTAssertFalse(patterns.matches("example.net"))
        XCTAssertFalse(patterns.matches("badexample.net"))
        XCTAssertTrue(patterns.matches("10.1.2.3"))
        XCTAssertFalse(patterns.matches("analytics.example.org"))
    }

    func testModesAndDegradation() {
        let policy = InterceptPolicy(patterns: InterceptPatterns(["api.example.com"]))
        XCTAssertEqual(policy.mode(for: "api.example.com"), .mitm)
        XCTAssertEqual(policy.mode(for: "cdn.example.org"), .blind)
        XCTAssertTrue(policy.degrade("api.example.com", reason: "pinned"))
        XCTAssertFalse(policy.degrade("api.example.com", reason: "again"))
        XCTAssertEqual(policy.mode(for: "api.example.com"), .degraded)
        XCTAssertFalse(policy.isIntercepted("api.example.com"))
        let states = policy.states()
        XCTAssertEqual(states.first { $0.host == "api.example.com" }?.reason, "pinned")
        XCTAssertEqual(states.first { $0.host == "api.example.com" }?.connections, 2)
        XCTAssertEqual(states.first { $0.host == "cdn.example.org" }?.mode, .blind)
        XCTAssertEqual(policy.reset(nil), ["api.example.com"])
        XCTAssertEqual(policy.mode(for: "api.example.com"), .mitm)
    }

    func testConfigEntries() {
        XCTAssertNil(ProjectNetworkConfig.problem(with: "api.example.com"))
        XCTAssertNil(ProjectNetworkConfig.problem(with: "*.example.com"))
        XCTAssertNil(ProjectNetworkConfig.problem(with: "10.0.0.1"))
        XCTAssertNotNil(ProjectNetworkConfig.problem(with: "https://api.example.com"))
        XCTAssertNotNil(ProjectNetworkConfig.problem(with: "api.example.com:443"))
        XCTAssertNotNil(ProjectNetworkConfig.problem(with: "api.*.com"))
        XCTAssertNotNil(ProjectNetworkConfig.problem(with: "localhost"))
        XCTAssertNotNil(ProjectNetworkConfig.problem(with: ""))
    }

    func testConnectRequests() {
        let token = "secret-token-0123456789"
        let credentials = Data("l-abc:\(token)".utf8).base64EncodedString()
        XCTAssertEqual(
            ConnectRequest.parse("CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\nProxy-Authorization: Basic \(credentials)\r\n\r\n", token: token),
            .connect(.init(host: "api.example.com", port: 443, user: "l-abc"))
        )
        XCTAssertEqual(ConnectRequest.parse("CONNECT api.example.com:443 HTTP/1.1\r\n\r\n", token: token), .unauthorized)
        let wrong = Data("l-abc:nope".utf8).base64EncodedString()
        XCTAssertEqual(ConnectRequest.parse("CONNECT api.example.com:443 HTTP/1.1\r\nProxy-Authorization: Basic \(wrong)\r\n\r\n", token: token), .unauthorized)
        guard case .refuse(403, _, _) = ConnectRequest.parse("CONNECT 127.0.0.1:3200 HTTP/1.1\r\nProxy-Authorization: Basic \(credentials)\r\n\r\n", token: token) else {
            return XCTFail("loopback reached")
        }
        guard case .refuse(405, _, _) = ConnectRequest.parse("GET http://api.example.com/ HTTP/1.1\r\n\r\n", token: token) else {
            return XCTFail("not CONNECT")
        }
        XCTAssertEqual(
            ConnectRequest.parse("CONNECT [2001:db8::1]:443 HTTP/1.1\r\nProxy-Authorization: Basic \(credentials)\r\n\r\n", token: token),
            .connect(.init(host: "2001:db8::1", port: 443, user: "l-abc"))
        )
    }
}

final class InterceptionAuthorityTests: XCTestCase {
    func testConstraintsFromTheList() {
        XCTAssertEqual(
            InterceptionAuthority.constraints(for: ["api.example.com", "*.example.com", "*.chat.example.net", "10.0.0.7"]),
            ["DNS:chat.example.net", "DNS:example.com", "IP:10.0.0.7/255.255.255.255"]
        )
        let constraints = InterceptionAuthority.constraints(for: ["*.example.com"])
        XCTAssertTrue(InterceptionAuthority.constraints(constraints, cover: "api.example.com"))
        XCTAssertTrue(InterceptionAuthority.constraints(constraints, cover: "*.example.com"))
        XCTAssertFalse(InterceptionAuthority.constraints(constraints, cover: "example.org"))
        XCTAssertFalse(InterceptionAuthority.constraints(constraints, cover: "badexample.com"))
    }

    func testTheAuthorityIsKeptWhileItCoversTheListAndIssuesForItsHostsOnly() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-ca-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try await InterceptionAuthority.loadOrCreate(patterns: ["*.example.com"], label: "test", home: home)
        XCTAssertEqual(first.constraints, ["DNS:example.com"])
        let key = try FileManager.default.attributesOfItem(atPath: first.keyURL.path)
        XCTAssertEqual((key[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let text = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/openssl"), arguments: ["x509", "-noout", "-text", "-in", first.certificateURL.path], timeoutSeconds: 30).stdoutString
        XCTAssertTrue(text.contains("Permitted"), text)
        XCTAssertTrue(text.contains("DNS:example.com"), text)

        // A narrower list is still covered: the same authority.
        let same = try await InterceptionAuthority.loadOrCreate(patterns: ["api.example.com"], label: "test", home: home)
        XCTAssertEqual(same, first)
        // A host outside it: a new one, and the old one stays until pruned.
        let second = try await InterceptionAuthority.loadOrCreate(patterns: ["api.example.com", "chat.example.net"], label: "test", home: home)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(InterceptionAuthority.current(home: home), second)
        XCTAssertEqual(InterceptionAuthority.all(home: home).count, 2)
        XCTAssertEqual(InterceptionAuthority.prune(home: home), [first])
        XCTAssertEqual(InterceptionAuthority.all(home: home), [second])

        do {
            _ = try await second.leaf(for: "evil.example.org")
            XCTFail("issued for a host it does not cover")
        } catch {}
    }

    func testALeafIsReusedUntilItNearsItsEnd() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-ca-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let authority = try await InterceptionAuthority.loadOrCreate(patterns: ["api.example.com"], label: "test", home: home)
        let files = try await authority.leaf(for: "api.example.com")
        let issued = try Data(contentsOf: files.certificate)
        let again = try await authority.leaf(for: "api.example.com")
        XCTAssertEqual(try Data(contentsOf: again.certificate), issued)
        let key = try FileManager.default.attributesOfItem(atPath: files.key.path)
        XCTAssertEqual((key[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // A certificate with 10 days left is issued again.
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-leaf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let request = work.appendingPathComponent("r.csr")
        let openssl = URL(fileURLWithPath: "/usr/bin/openssl")
        _ = try await ProcessRunner.run(executable: openssl, arguments: ["req", "-new", "-key", files.key.path, "-subj", "/CN=api.example.com", "-out", request.path], timeoutSeconds: 30)
        _ = try await ProcessRunner.run(executable: openssl, arguments: ["x509", "-req", "-in", request.path, "-CA", authority.certificateURL.path, "-CAkey", authority.keyURL.path, "-set_serial", "7", "-days", "10", "-out", files.certificate.path], timeoutSeconds: 30)
        let short = try Data(contentsOf: files.certificate)
        let renewed = try await authority.leaf(for: "api.example.com")
        let renewedData = try Data(contentsOf: renewed.certificate)
        XCTAssertNotEqual(renewedData, short)
        let isValid = await InterceptionAuthority.isValid(renewed.certificate, forAtLeast: 300 * 24 * 3600)
        XCTAssertTrue(isValid)
    }
}

final class GRPCFramingTests: XCTestCase {
    func testMessagesAcrossAndWithinChunks() {
        let first = GRPCMessage(compressed: false, payload: [1, 2, 3])
        let second = GRPCMessage(compressed: true, payload: Array(repeating: 9, count: 300))
        let wire = first.framed + second.framed + GRPCMessage(compressed: false, payload: []).framed
        var reader = GRPCMessageReader()
        var seen: [GRPCMessage] = []
        for chunk in stride(from: 0, to: wire.count, by: 7).map({ Array(wire[$0..<min(wire.count, $0 + 7)]) }) {
            seen += reader.append(chunk)
        }
        XCTAssertEqual(seen, [first, second, GRPCMessage(compressed: false, payload: [])])
        XCTAssertEqual(reader.pending, 0)
        var whole = GRPCMessageReader()
        XCTAssertEqual(whole.append(wire).count, 3)
    }

    func testAnOversizedMessageIsCountedNotKept() {
        var reader = GRPCMessageReader(limit: 10)
        let big = GRPCMessage(compressed: false, payload: Array(repeating: 1, count: 50)).framed
        let small = GRPCMessage(compressed: false, payload: [5]).framed
        var seen: [GRPCMessage] = []
        seen += reader.append(Array(big.prefix(20)))
        seen += reader.append(Array(big.dropFirst(20)) + small)
        XCTAssertEqual(seen, [GRPCMessage(compressed: false, payload: [5])])
        XCTAssertEqual(reader.oversized, 1)
    }

    func testStatusNamesAndMessages() {
        XCTAssertEqual(GRPCStatus.code(named: "unavailable"), 14)
        XCTAssertEqual(GRPCStatus.code(named: "DEADLINE_EXCEEDED"), 4)
        XCTAssertEqual(GRPCStatus.code(named: "5"), 5)
        XCTAssertNil(GRPCStatus.code(named: "nope"))
        XCTAssertEqual(GRPCStatus.decodeMessage("no%20such%20thing"), "no such thing")
        XCTAssertEqual(GRPCStatus.decodeMessage(GRPCStatus.encodeMessage("100% ünïcode")), "100% ünïcode")
    }

    func testGzipAndDeflateUnpack() throws {
        let text = String(repeating: "hello proxy ", count: 200)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-c"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data(text.utf8))
        try input.fileHandleForWriting.close()
        let gzipped = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(BodyDecompression.decompress(Array(gzipped), encoding: "gzip").map { String(decoding: $0, as: UTF8.self) }, text)
        XCTAssertNil(BodyDecompression.decompress([1, 2, 3], encoding: "gzip"))
        XCTAssertNil(BodyDecompression.decompress(Array(gzipped), encoding: "br"))
        let raw = try (Data(text.utf8) as NSData).compressed(using: .zlib) as Data
        XCTAssertEqual(BodyDecompression.decompress(Array(raw), encoding: "deflate").map { String(decoding: $0, as: UTF8.self) }, text)
    }
}

final class ExchangeRecorderTests: XCTestCase {
    private func recorder() -> ExchangeRecorder {
        ExchangeRecorder(bodies: ProxyBodies(previewBytes: 64)) { _ in }
    }

    func testAgRPCCallMapsOntoTheLoggersModel() {
        var request = BodyCapture()
        request.appendMessage(GRPCMessage(compressed: false, payload: [0x0A, 0x02, 0x68, 0x69]))
        var response = BodyCapture()
        response.appendMessage(GRPCMessage(compressed: false, payload: [0x08, 0x2A]))
        let start = Date()
        let facts = ExchangeFacts(
            id: "x", connection: ConnectionFacts(host: "api.example.com", port: 443, launchLabel: "l-1", httpVersion: "2"),
            timing: ConnectionTiming(connectMs: 5, upstreamTLSMs: 20, clientTLSMs: 3, leafMs: nil),
            startedAt: start, endedAt: start.addingTimeInterval(0.1), upstreamStart: start.addingTimeInterval(0.01), upstreamEnd: start.addingTimeInterval(0.09),
            requestHeaders: [(":method", "POST"), (":path", "/pkg.v1.Svc/Get"), (":authority", "api.example.com"), ("content-type", "application/grpc+proto"), ("x-api-key", "k")],
            responseHeaders: [(":status", "200"), ("content-type", "application/grpc")],
            trailers: [("grpc-status", "3"), ("grpc-message", "bad%20id")],
            request: request, response: response
        )
        let event = recorder().event(for: facts)
        XCTAssertEqual(event.networkProtocol, .grpc)
        XCTAssertEqual(event.request.grpcService, "pkg.v1.Svc")
        XCTAssertEqual(event.request.grpcMethod, "Get")
        XCTAssertEqual(event.request.url, "https://api.example.com/pkg.v1.Svc/Get")
        XCTAssertEqual(event.request.metadata["x-api-key"], "<redacted>")
        XCTAssertNil(event.request.metadata[":path"])
        XCTAssertEqual(event.request.messageByteCount, 4)
        XCTAssertEqual(event.request.bodyPreview, "{\n  \"1\": \"hi\"\n}")
        XCTAssertEqual(event.response?.grpcStatusCode, "3")
        XCTAssertEqual(event.response?.grpcStatusMessage, "bad id")
        XCTAssertEqual(event.response?.metadata["grpc-status"], "3")
        XCTAssertEqual(event.response?.bodyPreview, "{\n  \"1\": 42\n}")
        XCTAssertEqual(event.durationMilliseconds, 100, accuracy: 1)
        guard case let .object(timing)? = event.rawMetadata["timing"] else { return XCTFail() }
        XCTAssertEqual(timing["upstreamMs"], .number(80))
        XCTAssertEqual(timing["proxyMs"], .number(20))
        XCTAssertEqual(timing["connectMs"], .number(5))
        XCTAssertEqual(timing["measuredOn"], .string("mac"))
    }

    /// `rawMetadata.responseBase64` tells no more than the log: a body with a
    /// secret hidden in it, or one not kept at all, keeps no bytes.
    func testAResponseKeepsItsBytesOnlyWhenTheLogHidesNothingOfIt() {
        func event(_ body: [UInt8], grpc: Bool = false, bodies: ProxyBodies = ProxyBodies()) -> NetworkLoggerEvent {
            var response = BodyCapture()
            if grpc { response.appendMessage(GRPCMessage(compressed: false, payload: body)) } else { response.append(body) }
            let start = Date()
            let facts = ExchangeFacts(
                id: "b", connection: ConnectionFacts(host: "api.example.com", port: 443, launchLabel: nil, httpVersion: "2"),
                timing: nil, startedAt: start, endedAt: start, upstreamStart: nil, upstreamEnd: nil,
                requestHeaders: [(":method", "POST"), (":path", grpc ? "/pkg.v1.Svc/Get" : "/login"), (":authority", "api.example.com")] + (grpc ? [("content-type", "application/grpc")] : []),
                responseHeaders: [(":status", "200"), ("content-type", grpc ? "application/grpc" : "application/json")],
                trailers: grpc ? [("grpc-status", "0")] : nil,
                request: BodyCapture(), response: response
            )
            return ExchangeRecorder(bodies: bodies) { _ in }.event(for: facts)
        }
        let secret = event(Array(#"{"access_token":"LEAK","name":"n"}"#.utf8))
        XCTAssertEqual(try ProtoJSONValue.parse(secret.response?.bodyPreview ?? "")["access_token"], .string("<redacted>"))
        XCTAssertNil(secret.rawMetadata["responseBase64"])
        XCTAssertFalse(String(describing: secret.rawMetadata).contains("LEAK"))
        let plain = Array(#"{"name":"n"}"#.utf8)
        XCTAssertEqual(event(plain).rawMetadata["responseBase64"], .string(Data(plain).base64EncodedString()))
        let open = Array(#"{"access_token":"T"}"#.utf8)
        XCTAssertEqual(event(open, bodies: ProxyBodies(redactBodies: false)).rawMetadata["responseBase64"], .string(Data(open).base64EncodedString()),
                       "bodies left as they are keep their bytes")
        let message: [UInt8] = [0x0A, 0x02, 0x68, 0x69]
        XCTAssertEqual(event(message, grpc: true).rawMetadata["responseBase64"], .string(Data(message).base64EncodedString()))
        let required = event(message, grpc: true, bodies: ProxyBodies(requireSchema: true))
        XCTAssertNil(required.response?.bodyPreview)
        XCTAssertNil(required.rawMetadata["responseBase64"], "without schemas a body is not kept: nor are its bytes")
    }

    func testATLSFailureSaysNoBuildPath() {
        struct Failure: Error, CustomStringConvertible {
            var description: String { "[sslError([Error: 268435581 error:1000007d:SSL routines:OPENSSL_internal:CERTIFICATE_VERIFY_FAILED at /private/tmp/build/checkouts/swift-nio-ssl/Sources/CNIOBoringSSL/ssl/handshake.cc:393])]" }
        }
        XCTAssertEqual(TLSFailure.describe(Failure()), "[sslError([Error: 268435581 error:1000007d:SSL routines:OPENSSL_internal:CERTIFICATE_VERIFY_FAILED])]")
    }

    func testBinaryThatIsNoMessageIsBase64AndLongTextIsClipped() {
        let bodies = ProxyBodies(previewBytes: 64)
        var capture = BodyCapture()
        capture.appendMessage(GRPCMessage(compressed: false, payload: [0xFF, 0xFF, 0xFF]))
        XCTAssertEqual(bodies.renderGRPC(path: "/a/b", isRequest: true, capture: capture, encoding: nil), RenderedBody(text: "////", encoding: "base64", schema: "none", safeToKeep: true))
        var http = BodyCapture()
        http.append(Array(String(repeating: "x", count: 500).utf8))
        let text = bodies.renderHTTP(capture: http, headers: [("content-type", "text/plain")]).text ?? ""
        XCTAssertTrue(text.hasSuffix("…"))
        XCTAssertLessThanOrEqual(text.utf8.count, 64 + 4)
    }
}
