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
        XCTAssertEqual(message { try MockSetRequest(method: "/m") }, "Provide exactly one of `body` or `error`.")
        XCTAssertEqual(message { try MockSetRequest(method: "/m", body: "{}", error: "unavailable") }, "Provide exactly one of `body` or `error`.")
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
