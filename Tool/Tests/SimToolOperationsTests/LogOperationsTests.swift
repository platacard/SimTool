import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

final class LogOperationsTests: XCTestCase {
    func testDefaultsAreTwoHundredLinesAndTwoSeconds() throws {
        let request = try LogTailRequest()
        XCTAssertEqual(request.lines, 200)
        XCTAssertEqual(request.seconds, 2)
        XCTAssertFalse(request.captureStdout)
    }

    func testStdoutNeedsAnApp() {
        for app in [nil, ""] as [String?] {
            XCTAssertThrowsError(try LogTailRequest(app: app, captureStdout: true)) { error in
                XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("`app`"))
            }
        }
        XCTAssertNoThrow(try LogTailRequest(app: "com.example.App", captureStdout: true))
    }

    func testAnEmptyAppMeansEveryProcess() throws {
        XCTAssertNil(try LogTailRequest(app: "").app)
    }

    func testTheAnswersEncodeAsTheirPayloads() throws {
        let lines = try JSON.compactEncoder.encode(LogTailAnswer.lines(LogTailPayload(lines: ["a"])))
        XCTAssertEqual(String(decoding: lines, as: UTF8.self), "{\"lines\":[\"a\"]}")
    }
}
