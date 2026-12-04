import Foundation
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

/// What a call may pass, and the words it fails in — the same for every tool.
final class MCPArgumentsTests: XCTestCase {
    private let tool = MCPToolDefinition(
        name: "example",
        title: "Example",
        summary: "An example.",
        annotations: .acts,
        longRunning: true,
        parameters: [
            .string("name", "A name.", required: true),
            .integer("count", "A count.", default: 2),
            .number("seconds", "Seconds."),
            .flag("force", "Force it."),
            .choice("mode", "A mode.", ["fast", "slow"]),
            .strings("tags", "Tags."),
            .keyValues("env", "Environment."),
            .json("body", "A body."),
            .numbers("point", "A point."),
        ],
        run: { _, _ in .text("ok") }
    )

    private func arguments(_ given: [String: JSONValue]) throws -> MCPArguments {
        try MCPArguments(given, for: tool)
    }

    func testAnArgumentTheToolDoesNotTakeSaysWhatItDoesTake() {
        XCTAssertThrowsError(try arguments(["name": "a", "bogus": 1])) { error in
            let message = (error as? SimToolError)?.message ?? ""
            XCTAssertTrue(message.contains("example has no parameter `bogus`"), message)
            XCTAssertTrue(message.contains("name, count, seconds"), message)
            XCTAssertTrue(message.contains("waitSeconds"), "a long-running tool takes it: \(message)")
        }
    }

    func testARequiredParameterMustBeGiven() {
        XCTAssertThrowsError(try arguments([:])) { error in
            XCTAssertEqual((error as? SimToolError)?.message, "`name` is required.")
        }
        XCTAssertThrowsError(try arguments(["name": .null]), "null counts as absent")
    }

    func testKebabCaseIsReadAsCamelCaseAndNullAsAbsent() throws {
        let parsed = try arguments(["name": "a", "wait-seconds": 5, "seconds": .null])
        XCTAssertEqual(parsed.double("waitSeconds"), 5)
        XCTAssertFalse(parsed.isGiven("seconds"))
    }

    func testNumbersAndTheirTextAreInterchangeable() throws {
        let parsed = try arguments(["name": 3, "count": "4", "seconds": "1.5"])
        XCTAssertEqual(parsed.string("name"), "3", "3.0 prints as 3")
        XCTAssertEqual(try parsed.int("count"), 4)
        XCTAssertEqual(parsed.double("seconds"), 1.5)
        XCTAssertThrowsError(try arguments(["name": "a", "count": 1.5]))
        XCTAssertThrowsError(try arguments(["name": "a", "count": "many"]))
        XCTAssertThrowsError(try arguments(["name": "a", "seconds": "soon"]))
    }

    func testDefaultsAnswerWhenNothingWasGivenButAreNotGiven() throws {
        let parsed = try arguments(["name": "a"])
        XCTAssertEqual(try parsed.int("count"), 2)
        XCTAssertFalse(parsed.isGiven("count"))
        XCTAssertNil(parsed.double("seconds"))
        XCTAssertNil(parsed.bool("force"))
    }

    func testABooleanIsTrueOrFalse() throws {
        XCTAssertEqual(try arguments(["name": "a", "force": true]).bool("force"), true)
        XCTAssertEqual(try arguments(["name": "a", "force": "false"]).bool("force"), false)
        XCTAssertThrowsError(try arguments(["name": "a", "force": "yes"]))
    }

    func testAChoiceIsOneOfTheChoices() throws {
        XCTAssertEqual(try arguments(["name": "a", "mode": "fast"]).string("mode"), "fast")
        XCTAssertThrowsError(try arguments(["name": "a", "mode": "medium"])) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("fast, slow"))
        }
    }

    func testListsTakeOneValueOrAnArray() throws {
        XCTAssertEqual(try arguments(["name": "a", "tags": "x"]).strings("tags"), ["x"])
        XCTAssertEqual(try arguments(["name": "a", "tags": ["x", 2]]).strings("tags"), ["x", "2"])
        XCTAssertEqual(try arguments(["name": "a", "point": [1, "2.5"]]).numbers("point"), [1, 2.5])
        XCTAssertThrowsError(try arguments(["name": "a", "name2": 1]))
        XCTAssertThrowsError(try arguments(["name": ["a", "b"]]), "one value, not a list")
    }

    func testKeyValuesComeAsAnObjectOrAsEntries() throws {
        XCTAssertEqual(try arguments(["name": "a", "env": ["COUNT": 3, "MODE": "demo"]]).keyValues("env"), ["COUNT": "3", "MODE": "demo"])
        XCTAssertEqual(try arguments(["name": "a", "env": ["A=1", "B=x=y"]]).keyValues("env"), ["A": "1", "B": "x=y"])
        XCTAssertThrowsError(try arguments(["name": "a", "env": ["nokey"]]))
    }

    func testAJSONBodyIsTextWhateverItCameAs() throws {
        XCTAssertEqual(try arguments(["name": "a", "body": ["name": "Ana"]]).jsonText("body"), #"{"name":"Ana"}"#)
        XCTAssertEqual(try arguments(["name": "a", "body": "[1]"]).jsonText("body"), "[1]")
        XCTAssertNil(try arguments(["name": "a"]).jsonText("body"))
    }
}
