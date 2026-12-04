import Foundation
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

/// What the network, mock and log tools read from a call — pure, no server.
final class NetworkToolsTests: XCTestCase {
    private func project(withConfig: Bool = true) -> ProjectContext {
        let config = withConfig ? ProjectConfig(simulator: "iPhone 16 Pro", bundleId: "com.example.App", build: ProjectConfig.Build(scheme: "App")) : nil
        return ProjectContext(config: config, directory: FileManager.default.temporaryDirectory)
    }

    private func arguments(_ tool: MCPToolDefinition, _ given: [String: JSONValue] = [:]) throws -> MCPArguments {
        try MCPArguments(given, for: tool)
    }

    private let served = ServerTarget(url: URL(string: "http://127.0.0.1:3297"), explicit: false)
    private let unserved = ServerTarget(url: nil, explicit: false)

    func testNetworkEventsAreBriefUnlessToldOtherwise() throws {
        let tool = NetworkTools.networkEvents
        let brief = try NetworkTools.eventsRequest(arguments(tool, ["server": "http://127.0.0.1:3297"]), project: project(), target: served)
        XCTAssertTrue(brief.brief)
        XCTAssertEqual(brief.limit, 200)
        let whole = try NetworkTools.eventsRequest(arguments(tool, ["brief": false, "method": "GetProfile"]), project: project(), target: served)
        XCTAssertFalse(whole.brief)
        XCTAssertEqual(whole.method, "GetProfile")
    }

    func testTheAppsContainerIsReadForTheProjectsApp() throws {
        let tool = NetworkTools.networkEvents
        XCTAssertEqual(try NetworkTools.eventsRequest(arguments(tool), project: project(), target: unserved).app, "com.example.App")
        XCTAssertEqual(try NetworkTools.eventsRequest(arguments(tool, ["app": "com.example.Other"]), project: project(), target: unserved).app, "com.example.Other")
        XCTAssertNil(try NetworkTools.eventsRequest(arguments(tool), project: project(), target: served).app, "a server holds every app's events")
        XCTAssertNil(try NetworkTools.eventsRequest(arguments(tool), project: project(withConfig: false), target: unserved).app)
    }

    func testNetworkEventsTakesWhatTheCatalogPromises() {
        let names = NetworkTools.networkEvents.parameters.map(\.name)
        XCTAssertEqual(Set(names), ["device", "app", "protocol", "session", "since", "method", "limit", "brief", "server", "host", "port"])
        XCTAssertEqual(NetworkTools.networkEvents.parameters.first { $0.name == "brief" }?.defaultValue, .bool(true))
        XCTAssertEqual(NetworkTools.networkSnapshot.exposure, .extended)
    }

    func testAMockRuleIsBuiltFromTheCall() throws {
        let tool = NetworkTools.mockSet
        let request = try NetworkTools.setRequest(arguments(tool, [
            "method": "/example.v1.Foo/Get",
            "matchHeader": ["x-env=test"],
            "body": .object(["ok": .bool(true)]),
            "delay": 50,
            "times": 1,
        ]))
        XCTAssertEqual(request.draft.match.headerMatch, ["x-env": "test"])
        XCTAssertEqual(request.draft.response.bodyJSON, "{\"ok\":true}")
        XCTAssertEqual(request.draft.delayMs, 50)
        XCTAssertEqual(request.draft.match.times, 1)
        XCTAssertThrowsError(try NetworkTools.setRequest(arguments(tool, ["method": "/m"])), "neither a body nor an error")
        XCTAssertThrowsError(try arguments(tool, ["body": "{}"]), "the method is required")
    }

    func testTheMockToolsNeedAServer() {
        XCTAssertThrowsError(try ServerTarget.resolve(MCPArguments(tool: "mock_list"), project: project(), required: true))
    }

    func testLogsAreOfTheProjectsAppUnlessToldOtherwise() throws {
        let tool = LogTools.logsTail
        XCTAssertEqual(try LogTools.tailRequest(arguments(tool), project: project()).app, "com.example.App")
        XCTAssertNil(try LogTools.tailRequest(arguments(tool, ["app": ""]), project: project()).app, "empty is every process")
        XCTAssertEqual(try LogTools.tailRequest(arguments(tool, ["app": "com.example.Other"]), project: project()).app, "com.example.Other")
        let request = try LogTools.tailRequest(arguments(tool), project: project())
        XCTAssertEqual(request.lines, 200)
        XCTAssertEqual(request.seconds, 2)
    }

    func testStdoutNeedsAnAppEvenWithAProject() {
        XCTAssertThrowsError(try LogTools.tailRequest(MCPArguments(tool: "logs_tail", values: ["stdout": true, "app": ""]), project: project()))
        XCTAssertNoThrow(try LogTools.tailRequest(MCPArguments(tool: "logs_tail", values: ["stdout": true]), project: project()))
        XCTAssertThrowsError(try LogTools.tailRequest(MCPArguments(tool: "logs_tail", values: ["stdout": true]), project: project(withConfig: false)))
    }
}
