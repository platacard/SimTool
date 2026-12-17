import XCTest
@testable import SimToolNetworkLogger

final class MockModelsTests: XCTestCase {
    func testMockRuleRoundTripsThroughJSON() throws {
        let rule = MockRule(
            id: "r1",
            match: MockMatch(method: "/example.v1.FooService/GetBar", headerMatch: ["x-env": "test"], bodyMatch: .object(["id": .string("42")]), skip: 1, times: 2),
            response: MockResponse(kind: .success, bodyJSON: "{\"ok\":true}"),
            delayMs: 150
        )
        let data = try NetworkLoggerJSON.data(rule)
        let decoded = try NetworkLoggerJSON.decoder.decode(MockRule.self, from: data)
        XCTAssertEqual(decoded, rule)
    }

    func testErrorResponseRoundTrips() throws {
        let response = MockResponse(kind: .error, grpcStatus: "unavailable", message: "down", trailers: ["retry": "no"])
        let data = try NetworkLoggerJSON.data(response)
        XCTAssertEqual(try NetworkLoggerJSON.decoder.decode(MockResponse.self, from: data), response)
    }

    /// A `passthrough` rule's request rewrite: SimTool's proxy's alone, so an
    /// app's own engine is never handed it; a rule written before it reads as
    /// it did.
    func testARequestRewriteRoundTripsAndNeedsTheProxy() throws {
        let response = MockResponse(kind: .success, passthrough: true, requestHeaders: ["x-device-model": "iPhone 17 Pro"], removeRequestHeaders: ["x-debug"])
        let data = try NetworkLoggerJSON.data(response)
        XCTAssertEqual(try NetworkLoggerJSON.decoder.decode(MockResponse.self, from: data), response)
        XCTAssertTrue(response.needsProxy)
        XCTAssertTrue(response.rewritesRequest)
        XCTAssertTrue(MockResponse(kind: .success, removeRequestHeaders: ["x-debug"]).needsProxy)
        XCTAssertFalse(MockResponse(kind: .success, passthrough: true, requestHeaders: [:], removeRequestHeaders: []).rewritesRequest)

        let old = try NetworkLoggerJSON.decoder.decode(MockResponse.self, from: Data(#"{"kind":"success","bodyJSON":"{}"}"#.utf8))
        XCTAssertNil(old.requestHeaders)
        XCTAssertNil(old.removeRequestHeaders)
        XCTAssertFalse(old.needsProxy)
        XCTAssertFalse(String(decoding: try NetworkLoggerJSON.data(old), as: UTF8.self).contains("requestHeaders"), "left out when not given")
    }

    func testListPayloadCarriesGenerationAndUnchangedFlag() throws {
        let payload = MockRuleListPayload(generation: 7, rules: [], unchanged: true)
        let data = try NetworkLoggerJSON.data(payload)
        XCTAssertEqual(try NetworkLoggerJSON.decoder.decode(MockRuleListPayload.self, from: data), payload)
    }
}
