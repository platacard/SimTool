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

    func testAProxyRuleIsBuiltFromTheCall() throws {
        let tool = NetworkTools.mockSet
        let http = try NetworkTools.setRequest(arguments(tool, [
            "method": "/v1/profile",
            "matchHost": "api.example.com",
            "httpMethod": "post",
            "status": 503,
            "headers": .object(["Retry-After": "5"]),
        ]))
        XCTAssertEqual(http.draft.match.host, "api.example.com")
        XCTAssertEqual(http.draft.match.httpMethod, "POST")
        XCTAssertEqual(http.draft.response.httpStatus, 503)
        XCTAssertEqual(http.draft.response.headers, ["Retry-After": "5"])
        XCTAssertEqual(try NetworkTools.setRequest(arguments(tool, ["method": "*/GetFeed", "passthrough": true, "delay": 3000])).draft.response.passthrough, true)
        XCTAssertThrowsError(try NetworkTools.setRequest(arguments(tool, ["method": "*/X", "passthrough": true, "reset": true])), "one answer only")
        let rewrite = try NetworkTools.setRequest(arguments(tool, [
            "method": "*/GetFeatures", "passthrough": true,
            "requestHeaders": ["x-device-model=iPhone 17 Pro"], "removeRequestHeaders": "x-debug",
        ])).draft.response
        XCTAssertEqual(rewrite.requestHeaders, ["x-device-model": "iPhone 17 Pro"], "KEY=VALUE entries, as `headers`")
        XCTAssertEqual(rewrite.removeRequestHeaders, ["x-debug"], "one name reads as a list of one")
        XCTAssertEqual(try NetworkTools.setRequest(arguments(tool, ["method": "*/X", "passthrough": true, "requestHeaders": .object(["X-A": "1"])])).draft.response.requestHeaders, ["X-A": "1"])
        XCTAssertThrowsError(try NetworkTools.setRequest(arguments(tool, ["method": "*/X", "passthrough": true, "requestHeaders": .object([":path": "/x"])])), "a pseudo-header")
        let failing = try NetworkTools.setRequest(arguments(tool, ["method": "/pkg.v1.Svc/Get", "error": "unavailable", "trailers": ["retry-after-ms=500"]]))
        XCTAssertEqual(failing.draft.response.trailers, ["retry-after-ms": "500"], "an error's trailers, as the HTTP API and a test's mocks: take them")
        XCTAssertNil(try NetworkTools.setRequest(arguments(tool, ["method": "/m", "error": "unavailable"])).draft.response.trailers)
    }

    func testAStreamActionIsReadFromTheCall() throws {
        let tool = NetworkTools.networkStream
        XCTAssertEqual(try NetworkTools.streamRequest(arguments(tool)).action, .list, "list by default, no session needed")
        let inject = try NetworkTools.streamRequest(arguments(tool, ["action": "inject", "session": "s-1", "message": .object(["id": "1"])]))
        XCTAssertEqual(inject.message, "{\"id\":\"1\"}")
        let end = try NetworkTools.streamRequest(arguments(tool, ["action": "end", "session": "s-1", "status": "unavailable", "trailers": ["k=v"]]))
        XCTAssertEqual(end.trailers, ["k": "v"])
        XCTAssertEqual(try NetworkTools.streamRequest(arguments(tool, ["action": "close", "session": "s-1"])).code, 1000)
        XCTAssertThrowsError(try NetworkTools.streamRequest(arguments(tool, ["action": "reset"])), "a session is needed")
        XCTAssertThrowsError(try NetworkTools.streamRequest(arguments(tool, ["action": "inject", "session": "s-1"])), "a message is needed")
        XCTAssertThrowsError(try NetworkTools.streamRequest(arguments(tool, ["action": "send", "session": "s-1", "text": "a", "bodyBase64": "YQ=="])), "one form of message")
        XCTAssertThrowsError(try NetworkTools.streamRequest(arguments(tool, ["action": "publish", "session": "s-1", "message": "{}"])), "a channel is needed")
        XCTAssertThrowsError(try arguments(tool, ["action": "explode"]), "an action the tool does not list")
        XCTAssertEqual(try NetworkTools.streamRequest(arguments(tool, ["action": "inject", "session": "s-1", "bodyBase64": ""])).bodyBase64, "", "an empty message")
        XCTAssertEqual(try NetworkTools.streamRequest(arguments(tool, ["action": "send", "session": "s-1", "bodyBase64": ""])).bodyBase64, "", "an empty binary frame")
        let filled = try NetworkTools.streamRequest(arguments(tool, ["action": "inject", "session": "s-1", "message": .object([:]), "bodyBase64": ""]))
        XCTAssertNil(filled.bodyBase64, "an empty field beside the message is a client filling every field")
    }

    func testAProxyActionIsReadFromTheCall() throws {
        let tool = NetworkTools.proxy
        XCTAssertEqual(try NetworkTools.proxyRequest(arguments(tool)).action, .status)
        let reset = try NetworkTools.proxyRequest(arguments(tool, ["action": "reset", "hostName": "api.example.com"]))
        XCTAssertEqual(reset.host, "api.example.com")
        XCTAssertFalse(ProxyAction.authority.needsServer, "the authorities are this Mac's files")
        XCTAssertThrowsError(try NetworkTools.proxyRequest(arguments(tool, ["action": "authority", "hostName": "api.example.com"])))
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
