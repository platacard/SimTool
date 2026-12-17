import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore
import SimToolNetworkLogger

final class MockOperationsTests: XCTestCase {
    private func message(_ build: () throws -> MockSetRequest) -> String? {
        do { _ = try build(); return nil } catch { return (error as? SimToolError)?.message }
    }

    func testABodyBuildsASuccessDraft() throws {
        let draft = try MockSetRequest(method: "/example.v1.FooService/GetBar", matchHeader: ["x-env": "test"], body: "{\"ok\":true}", delay: 100).draft
        XCTAssertEqual(draft.match.method, "/example.v1.FooService/GetBar")
        XCTAssertEqual(draft.match.headerMatch, ["x-env": "test"])
        XCTAssertEqual(draft.delayMs, 100)
        XCTAssertEqual(draft.response.kind, .success)
        XCTAssertEqual(draft.response.bodyJSON, "{\"ok\":true}")
    }

    func testAnErrorBuildsAnErrorDraft() throws {
        let draft = try MockSetRequest(method: "/m", error: "unavailable", message: "down").draft
        XCTAssertEqual(draft.response.kind, .error)
        XCTAssertEqual(draft.response.grpcStatus, "unavailable")
        XCTAssertEqual(draft.response.message, "down")
        XCTAssertNil(draft.match.headerMatch, "no constraint is none, not an empty one")
        XCTAssertEqual(draft.match.skip, 0)
        XCTAssertEqual(draft.delayMs, 0)
    }

    func testOneOfBodyAndErrorIsRequired() {
        let oneOf = "Provide exactly one of `body`, `error`, `bodyBase64`, `passthrough` or `reset`."
        XCTAssertEqual(message { try MockSetRequest(method: "/m") }, oneOf)
        XCTAssertEqual(message { try MockSetRequest(method: "/m", body: "{}", error: "unavailable") }, oneOf)
        XCTAssertEqual(message { try MockSetRequest(method: "/m", passthrough: true, reset: true) }, oneOf)
    }

    // SimTool's proxy: hosts, HTTP answers, bytes, a held-back or cut-off answer.
    func testTheProxysAnswersBuildDrafts() throws {
        let http = try MockSetRequest(method: "/v1/profile", body: "{}", matchHost: "api.example.com", status: 503, headers: ["Retry-After": "5"]).draft
        XCTAssertEqual(http.match.host, "api.example.com")
        XCTAssertEqual(http.response.httpStatus, 503)
        XCTAssertEqual(http.response.headers, ["Retry-After": "5"])
        let bytes = try MockSetRequest(method: "*/GetAvatar", networkProtocol: "GRPC", bodyBase64: "CgVoZWxsbw==").draft
        XCTAssertEqual(bytes.response.bodyBase64, "CgVoZWxsbw==")
        XCTAssertEqual(bytes.match.networkProtocol, "grpc")
        XCTAssertEqual(try MockSetRequest(method: "*/GetFeed", delay: 3000, passthrough: true).draft.response.passthrough, true)
        XCTAssertEqual(try MockSetRequest(method: "*/GetBalance", times: 1, reset: true).draft.response.reset, true)
        let status = try MockSetRequest(method: "/v1/x", httpMethod: "post", status: 204).draft
        XCTAssertEqual(status.match.httpMethod, "POST")
        XCTAssertEqual(status.response.httpStatus, 204, "a status alone is an answer")
        XCTAssertEqual(message { try MockSetRequest(method: "*/X", bodyBase64: "not base64!") }, "`bodyBase64` is not base64.")
        XCTAssertEqual(message { try MockSetRequest(method: "*/X", body: "{}", networkProtocol: "ws") }, "`protocol` is grpc or http.")
    }

    // SimTool's proxy: a `passthrough` rule that changes the request's headers.
    func testARewriteGoesWithPassthrough() throws {
        let draft = try MockSetRequest(method: "*/GetFeatures", passthrough: true, requestHeaders: ["x-device-model": "iPhone 17 Pro"], removeRequestHeaders: ["x-debug"]).draft
        XCTAssertEqual(draft.response.passthrough, true)
        XCTAssertEqual(draft.response.requestHeaders, ["x-device-model": "iPhone 17 Pro"])
        XCTAssertEqual(draft.response.removeRequestHeaders, ["x-debug"])
        XCTAssertTrue(draft.response.needsProxy)
        let plain = try MockSetRequest(method: "*/GetFeed", passthrough: true).draft
        XCTAssertNil(plain.response.requestHeaders, "none given is none, not an empty one")
        XCTAssertNil(plain.response.removeRequestHeaders)

        XCTAssertEqual(message { try MockSetRequest(method: "*/X", body: "{}", passthrough: true, requestHeaders: ["x-a": "1"]) }?.contains("a rule that answers with body never sends it there"), true,
                       "said as a rewrite with an answer, not as two answers")
        XCTAssertEqual(message { try MockSetRequest(method: "*/X", error: "internal", requestHeaders: ["x-a": "1"]) }?.contains("answers with error"), true)
        XCTAssertEqual(message { try MockSetRequest(method: "*/X", bodyBase64: "AA==", removeRequestHeaders: ["x-a"]) }?.contains("answers with bodyBase64"), true)
        XCTAssertEqual(message { try MockSetRequest(method: "*/X", reset: true, requestHeaders: ["x-a": "1"]) }?.contains("answers with reset"), true)
        XCTAssertEqual(message { try MockSetRequest(method: "*/X", status: 200, requestHeaders: ["x-a": "1"]) }, "requestHeaders changes a request on its way to the backend: give passthrough: true with it")
        XCTAssertEqual(message { try MockSetRequest(method: "*/X", passthrough: true, requestHeaders: [":authority": "x"]) }?.hasPrefix("requestHeaders.:authority: a pseudo-header"), true)
        XCTAssertEqual(message { try MockSetRequest(method: "*/X", passthrough: true, removeRequestHeaders: ["Content-Length"]) }?.hasPrefix("removeRequestHeaders[0]: content-length frames the request"), true)
    }

    func testAnUnknownStatusIsRefused() {
        XCTAssertTrue(message { try MockSetRequest(method: "/m", error: "unavailble") }?.contains("Unknown gRPC status 'unavailble'") == true)
    }

    func testTheMatchBodyIsParsedAndMustBeJSON() throws {
        let draft = try MockSetRequest(method: "/m", matchBody: "{\"id\":1}", body: "{}", skip: 1, times: 2).draft
        XCTAssertNotNil(draft.match.bodyMatch)
        XCTAssertEqual(draft.match.skip, 1)
        XCTAssertEqual(draft.match.times, 2)
        XCTAssertTrue(message { try MockSetRequest(method: "/m", matchBody: "{nope", body: "{}") }?.hasPrefix("`matchBody` is not valid JSON") == true)
    }

    func testCountsAreNotNegative() {
        XCTAssertNotNil(message { try MockSetRequest(method: "/m", body: "{}", delay: -1) })
        XCTAssertNotNil(message { try MockSetRequest(method: "/m", body: "{}", skip: -1) })
        XCTAssertNotNil(message { try MockSetRequest(method: "/m", body: "{}", times: -1) })
        XCTAssertNotNil(message { try MockSetRequest(method: "", body: "{}") })
    }
}
