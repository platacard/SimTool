import Foundation
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

/// The tools this module declares: their names, their schemas, and how a
/// declared tool replaces a bridged one.
final class MCPToolCatalogTests: XCTestCase {
    private let project = ProjectContext(directory: FileManager.default.temporaryDirectory)

    /// The tools `simtool mcp` served before they were declared in this
    /// module — each is still served, declared or bridged.
    func testEveryHandMadeToolOfTheFirstServerIsDeclared() {
        let names = Set(MCPToolRegistry.declared.map(\.name))
        for name in ["project_status", "screenshot", "server_start", "server_stop", "logs_follow"] {
            XCTAssertTrue(names.contains(name), name)
        }
        XCTAssertEqual(names.count, MCPToolRegistry.declared.count, "names are unique")
    }

    func testEveryDeclaredSchemaIsStrict() throws {
        for definition in MCPToolRegistry.declared {
            let tool = definition.tool(project: project, waitBudget: 45)
            let schema = try XCTUnwrap(tool.inputSchema.objectValue, definition.name)
            XCTAssertEqual(schema["type"], .string("object"), definition.name)
            XCTAssertEqual(schema["additionalProperties"], .bool(false), definition.name)
            let properties = schema["properties"]?.objectValue ?? [:]
            for required in schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
                XCTAssertNotNil(properties[required], "\(definition.name) requires \(required)")
            }
            XCTAssertFalse(tool.description.isEmpty, definition.name)
            XCTAssertFalse(tool.description.contains("--"), "no command-line options in \(definition.name): \(tool.description)")
            XCTAssertFalse(tool.description.contains("simtool "), "no command line in \(definition.name): \(tool.description)")
        }
    }

    func testALongRunningToolOffersWaitSeconds() throws {
        let start = try XCTUnwrap(MCPToolRegistry.declared.first { $0.name == "server_start" })
        let properties = start.tool(project: project, waitBudget: 30).inputSchema.objectValue?["properties"]?.objectValue ?? [:]
        XCTAssertNotNil(properties["waitSeconds"])
        XCTAssertTrue(properties["waitSeconds"]?.objectValue?["description"]?.stringValue?.contains("default 30") == true)
        let status = try XCTUnwrap(MCPToolRegistry.declared.first { $0.name == "project_status" })
        XCTAssertNil(status.tool(project: project, waitBudget: 30).inputSchema.objectValue?["properties"]?.objectValue?["waitSeconds"])
    }

    func testADeclaredToolShadowsABridgedOneOfTheSameName() throws {
        let bridged = MCPToolDefinition(name: "project_status", title: "bridged", summary: "From the bridge.", annotations: .reads, run: { _, _ in .text("bridged") })
        let other = MCPToolDefinition(name: "legacy_only", title: "legacy", summary: "Only the bridge has it.", annotations: .reads, run: { _, _ in .text("x") })
        let extended = MCPToolDefinition(name: "legacy_extended", title: "legacy", summary: "Extended.", annotations: .reads, exposure: .extended, run: { _, _ in .text("x") })
        let definitions = MCPToolRegistry.definitions(legacy: [bridged, other, extended], allTools: false)
        XCTAssertEqual(definitions.filter { $0.name == "project_status" }.map(\.title), ["The project SimTool serves"])
        XCTAssertTrue(definitions.contains { $0.name == "legacy_only" })
        XCTAssertFalse(definitions.contains { $0.name == "legacy_extended" }, "extended tools wait for --all-tools")
        XCTAssertTrue(MCPToolRegistry.definitions(legacy: [extended], allTools: true).contains { $0.name == "legacy_extended" })
    }

    func testTheProjectDecoratesASchema() throws {
        let definition = MCPToolDefinition(
            name: "decorated",
            title: "Decorated",
            summary: "Summary.",
            annotations: .reads,
            parameters: [
                .device,
                MCPParameter(name: "profile", kind: .string, help: "A profile.", projectChoices: { $0.config?.profiles.map(\.name) }),
            ],
            projectNotes: { _ in ["A note about the project."] },
            run: { _, _ in .text("ok") }
        )
        let config = ProjectConfig(simulator: "iPhone 16 Pro", bundleId: "com.example.App", build: ProjectConfig.Build(scheme: "App"))
        let described = definition.tool(project: ProjectContext(config: config, directory: project.directory), waitBudget: 45)
        let properties = described.inputSchema.objectValue?["properties"]?.objectValue ?? [:]
        XCTAssertTrue(properties["device"]?.objectValue?["description"]?.stringValue?.contains("This project's: iPhone 16 Pro.") == true)
        XCTAssertNil(properties["profile"]?.objectValue?["enum"], "no profiles, no enum")
        XCTAssertTrue(described.description.hasSuffix("A note about the project."))
    }
}
