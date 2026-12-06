import Foundation
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

final class ProjectToolsTests: XCTestCase {
    private func arguments(_ given: [String: JSONValue]) throws -> MCPArguments {
        try MCPArguments(given, for: ProjectTools.projectInit)
    }

    func testInitNeverInstallsASkillUnlessTheCallSaysSo() throws {
        let request = try ProjectTools.initRequest(try arguments([:]))
        XCTAssertEqual(request, ProjectInitRequest(force: false, skill: .none, skillAgent: .claude))
        XCTAssertEqual(try ProjectTools.initRequest(try arguments(["skill": "local", "skillAgent": "both", "force": true])), ProjectInitRequest(force: true, skill: .local, skillAgent: .both))
        // `global` writes outside the project: only ever as passed.
        XCTAssertEqual(try ProjectTools.initRequest(try arguments(["skill": "global"])).skill, .global)
    }

    func testInitRefusesAnUnknownScopeOrAgent() {
        XCTAssertThrowsError(try arguments(["skill": "everywhere"]))
        XCTAssertThrowsError(try arguments(["skillAgent": "cursor"]))
        XCTAssertThrowsError(try arguments(["bogus": true]))
    }

    func testInitIsDeclaredInTheDefaultSetWithItsParameters() throws {
        XCTAssertEqual(ProjectTools.all.map(\.name), ["project_status", "project_init"])
        XCTAssertEqual(ProjectTools.projectInit.exposure, .core)
        XCTAssertFalse(ProjectTools.projectInit.longRunning)
        let described = ProjectTools.projectInit.tool(project: ProjectContext(directory: FileManager.default.temporaryDirectory), waitBudget: 45)
        let properties = try XCTUnwrap(described.inputSchema.objectValue?["properties"]?.objectValue)
        XCTAssertEqual(Set(properties.keys), ["force", "skill", "skillAgent"])
        XCTAssertEqual(properties["skill"]?.objectValue?["default"], .string("none"))
        XCTAssertEqual(properties["skill"]?.objectValue?["enum"], .array(["local", "global", "none"]))
        XCTAssertEqual(properties["skillAgent"]?.objectValue?["default"], .string("claude"))
        XCTAssertFalse(described.description.contains("--"), described.description)
        XCTAssertFalse(described.description.contains("simtool "), described.description)
    }
}
