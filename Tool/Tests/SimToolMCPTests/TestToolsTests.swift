import Foundation
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

final class TestToolsTests: XCTestCase {
    private func arguments(_ tool: MCPToolDefinition, _ given: [String: JSONValue]) throws -> MCPArguments {
        try MCPArguments(given, for: tool)
    }

    private let project = ProjectContext(directory: URL(fileURLWithPath: "/work/project", isDirectory: true))

    func testARunHasItsOldDefaults() throws {
        let request = try TestTools.runRequest(try arguments(TestTools.testRun, ["test": "tests/a.yml"]), project: project)
        XCTAssertEqual(request, TestRunParameters(test: "tests/a.yml", title: nil, noSession: false, evidence: .failure, repeatCount: 1, variables: [], stopServer: false, appPath: nil, noInstall: false, server: nil))
    }

    func testARunReadsEveryParameter() throws {
        let request = try TestTools.runRequest(try arguments(TestTools.testRun, [
            "test": "a.yml", "title": "T", "noSession": true, "evidence": "full", "repeat": "3", "var": .object(["ACCOUNT": "+34"]),
            "stopServer": true, "appPath": "Build/App.app", "noInstall": true, "server": "http://127.0.0.1:3300", "waitSeconds": 10,
        ]), project: project)
        XCTAssertEqual(request.title, "T")
        XCTAssertTrue(request.noSession)
        XCTAssertEqual(request.evidence, .full)
        XCTAssertEqual(request.repeatCount, 3, "\"3\" is a whole number")
        XCTAssertEqual(request.variables, ["ACCOUNT=+34"])
        XCTAssertTrue(request.stopServer)
        XCTAssertEqual(request.appPath, project.directory.appendingPathComponent("Build/App.app").path, "relative to the project")
        XCTAssertTrue(request.noInstall)
        XCTAssertEqual(request.server, "http://127.0.0.1:3300")
    }

    func testAMistakenCallIsRefusedOnTheWayIn() {
        XCTAssertThrowsError(try arguments(TestTools.testRun, [:]), "`test` is required")
        XCTAssertThrowsError(try arguments(TestTools.testRun, ["test": "a.yml", "evidence": "lots"]))
        XCTAssertThrowsError(try arguments(TestTools.testRun, ["test": "a.yml", "repeat": 1.5]))
        XCTAssertThrowsError(try arguments(TestTools.testRun, ["test": "a.yml", "bogus": 1]))
        XCTAssertThrowsError(try arguments(TestTools.testRun, ["test": "a.yml", "noBuild": true]), "SimTool builds nothing: `noInstall` is what there is")
    }

    func testTheSchemaOffersTheProjectsTestsAndTheRightDefaults() throws {
        let project = ProjectContext(directory: FileManager.default.temporaryDirectory, tests: [".simtool/tests/login.yml", ".simtool/tests/flows/checkout.yaml"])
        let described = TestTools.testRun.tool(project: project, waitBudget: 45)
        let schema = try XCTUnwrap(described.inputSchema.objectValue)
        let properties = try XCTUnwrap(schema["properties"]?.objectValue)
        XCTAssertEqual(schema["required"], .array(["test"]))
        XCTAssertTrue(properties["test"]?.objectValue?["description"]?.stringValue?.contains(".simtool/tests/login.yml") == true)
        XCTAssertEqual(properties["evidence"]?.objectValue?["default"], .string("failure"))
        XCTAssertEqual(properties["evidence"]?.objectValue?["enum"], .array(["none", "failure", "full"]))
        XCTAssertEqual(properties["repeat"]?.objectValue?["default"], .number(1))
        XCTAssertNotNil(properties["waitSeconds"])
        XCTAssertEqual(Set(properties.keys), ["test", "title", "noSession", "evidence", "repeat", "config", "var", "stopServer", "appPath", "noInstall", "server", "waitSeconds"])
        // The verdict scale is spelled without exit codes or command lines.
        XCTAssertTrue(described.description.contains("satisfied") && described.description.contains("inconclusive"))
        XCTAssertFalse(described.description.contains("--"), described.description)
        XCTAssertFalse(described.description.contains("simtool "), described.description)
        XCTAssertFalse(described.description.contains("(exit"), "no exit codes in the verdict scale: \(described.description)")
    }

    func testListTakesAConfigAndAServer() throws {
        let properties = try XCTUnwrap(TestTools.testList.tool(project: ProjectContext(directory: FileManager.default.temporaryDirectory), waitBudget: 45).inputSchema.objectValue?["properties"]?.objectValue)
        XCTAssertEqual(Set(properties.keys), ["config", "server"])
        XCTAssertEqual(TestTools.all.map(\.name), ["test_run", "test_list"])
        XCTAssertTrue(TestTools.testRun.longRunning)
        XCTAssertFalse(TestTools.testList.longRunning)
    }

    func testAPreflightFailureAnswersAsAPayloadNotAnError() async throws {
        // `test_run` of a file that is not there: a verdict, and `isError` stays false.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TestToolsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let context = MCPToolContext(operation: OperationContext(project: ProjectContext(directory: directory), caller: "test_run"))
        let output = try await TestTools.testRun.run(try arguments(TestTools.testRun, ["test": "missing.yml"]), context)
        let result = try output.callResult()
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.structured?["verdict"], .string("inconclusive"))
    }
}
