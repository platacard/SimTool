import Foundation
import XCTest
@testable import SimToolCLI
import SimToolNetworkLogger

final class MockCommandTests: XCTestCase {
    func testSetBuildsSuccessDraft() throws {
        let set = try Mock.Set.parse(["--method", "/example.v1.FooService/GetBar", "--body", "{\"ok\":true}", "--delay", "100", "--match-header", "x-env=test"])
        let draft = try set.makeDraft()
        XCTAssertEqual(draft.match.method, "/example.v1.FooService/GetBar")
        XCTAssertEqual(draft.match.headerMatch, ["x-env": "test"])
        XCTAssertEqual(draft.delayMs, 100)
        XCTAssertEqual(draft.response.kind, .success)
        XCTAssertEqual(draft.response.bodyJSON, "{\"ok\":true}")
    }

    func testSetBuildsErrorDraft() throws {
        let set = try Mock.Set.parse(["--method", "/m", "--error", "unavailable", "--message", "down"])
        let draft = try set.makeDraft()
        XCTAssertEqual(draft.response.kind, .error)
        XCTAssertEqual(draft.response.grpcStatus, "unavailable")
        XCTAssertEqual(draft.response.message, "down")
    }

    // SimTool's proxy: hosts, HTTP answers, bytes, a held-back or cut-off answer.
    func testSetBuildsProxyDrafts() throws {
        let http = try Mock.Set.parse(["--method", "/v1/profile", "--match-host", "api.example.com", "--status", "503", "--header", "Retry-After=5", "--body", "{}", "--server", "http://127.0.0.1:3200"]).makeDraft()
        XCTAssertEqual(http.match.host, "api.example.com")
        XCTAssertEqual(http.response.httpStatus, 503)
        XCTAssertEqual(http.response.headers, ["Retry-After": "5"])
        let bytes = try Mock.Set.parse(["--method", "*/GetAvatar", "--body-base64", "CgVoZWxsbw==", "--protocol", "grpc"]).makeDraft()
        XCTAssertEqual(bytes.response.bodyBase64, "CgVoZWxsbw==")
        XCTAssertEqual(bytes.match.networkProtocol, "grpc")
        XCTAssertEqual(try Mock.Set.parse(["--method", "*/GetFeed", "--passthrough", "--delay", "3000"]).makeDraft().response.passthrough, true)
        XCTAssertEqual(try Mock.Set.parse(["--method", "*/GetBalance", "--reset", "--times", "1"]).makeDraft().response.reset, true)
        XCTAssertEqual(try Mock.Set.parse(["--method", "/v1/x", "--http-method", "post", "--status", "204"]).makeDraft().match.httpMethod, "POST")
        XCTAssertThrowsError(try Mock.Set.parse(["--method", "*/X", "--passthrough", "--reset"]).makeDraft())
        XCTAssertThrowsError(try Mock.Set.parse(["--method", "*/X", "--body-base64", "not base64!"]).makeDraft())
    }

    func testSetRejectsMissingBodyAndError() {
        let set = try? Mock.Set.parse(["--method", "/m"])
        XCTAssertThrowsError(try set?.makeDraft())
    }

    func testSetRejectsUnknownErrorStatus() throws {
        let set = try Mock.Set.parse(["--method", "/m", "--error", "unavailble"])
        XCTAssertThrowsError(try set.makeDraft())
    }

    func testSetAcceptsValidErrorStatus() throws {
        let set = try Mock.Set.parse(["--method", "/m", "--error", "unavailable"])
        let draft = try set.makeDraft()
        XCTAssertEqual(draft.response.kind, .error)
        XCTAssertEqual(draft.response.grpcStatus, "unavailable")
    }
}
