import Foundation
import XCTest
@testable import SimToolCLI
import SimToolCore
import SimToolMCP
import SimToolNetworkLogger
import SimToolOperations

/// The legacy bridge turns the command tree into tools and a call into the
/// argv a person would type — these pin both against the real tree, until the
/// declared tools replace them.
final class MCPLegacyBridgeTests: XCTestCase {
    private static let tree = try! CommandIntrospection.tree()

    // MARK: - Schemas

    func testEveryCuratedCommandIsInTheTree() {
        for spec in MCPCommandToolSpec.curated {
            XCTAssertNotNil(CommandIntrospection.command(at: spec.path, in: Self.tree), spec.path.joined(separator: " "))
        }
        let names = MCPCommandToolSpec.curated.map(\.name)
        XCTAssertEqual(Set(names).count, names.count, "tool names are unique")
    }

    func testSchemasCarryTheOptionsTypesAndRequiredFields() throws {
        let project = Self.noProject()
        let swipe = try schema(of: ["input", "swipe"], project: project)
        XCTAssertEqual(Set(swipe.required), ["startX", "startY", "endX", "endY"])
        XCTAssertEqual(swipe.type("startX"), "number")
        XCTAssertEqual(swipe.type("device"), "string")
        XCTAssertNil(swipe.properties["json"], "--json is how a call reads the answer, not a parameter")
        XCTAssertEqual(swipe.object["additionalProperties"], .bool(false))
        XCTAssertFalse(swipe.description.isEmpty)

        let type = try schema(of: ["input", "type"], project: project)
        XCTAssertEqual(type.required, ["text"])

        let paste = try schema(of: ["input", "paste"], project: project)
        XCTAssertNil(paste.properties["stdin"], "standard input is the client's channel")

        let tree = try schema(of: ["ax", "tree"], project: project)
        XCTAssertEqual(tree.properties["flat"]?.objectValue?["default"], .bool(true))
        XCTAssertNil(tree.properties["raw"])

        let mock = try schema(of: ["mock", "set"], project: project)
        XCTAssertEqual(mock.type("times"), "integer")
        XCTAssertEqual(mock.type("matchHeader"), "array", "a repeating option is a list")

        let test = try schema(of: ["test", "run"], project: project)
        XCTAssertEqual(test.properties["evidence"]?.objectValue?["enum"], .array(["none", "failure", "full"].map { .string($0) }))
        XCTAssertNotNil(test.properties[MCPToolDefinition.waitParameter], "a run that may take minutes offers waitSeconds")
        XCTAssertNil(try schema(of: ["input", "tap"], project: project).properties[MCPToolDefinition.waitParameter])

        let launch = try schema(of: ["app", "launch"], project: project)
        XCTAssertEqual(launch.type("launchArguments"), "array", "what follows -- is a list")
        XCTAssertNotNil(launch.properties["profile"])
    }

    func testTheProjectsProfilesDeeplinksAndTestsAreOffered() throws {
        let (project, root) = try Self.project(yaml: Self.yaml + """

        profiles:
          greet:
            arguments: ["-Greeting", "${GREETING}"]
          plain:
            arguments: []
        deeplinks:
          - name: settings
            url: "app-settings:"
        """)
        defer { try? FileManager.default.removeItem(at: root) }

        let launch = try schema(of: ["app", "launch"], project: project)
        XCTAssertEqual(launch.properties["profile"]?.objectValue?["enum"], .array([.string("greet"), .string("plain")]))
        XCTAssertTrue(launch.properties["device"]?.objectValue?["description"]?.stringValue?.contains("iPhone 16 Pro") == true)

        let open = try schema(of: ["open"], project: project)
        XCTAssertEqual(open.properties["name"]?.objectValue?["enum"], .array([.string("settings")]))
        XCTAssertTrue(open.required.contains("name"), "without a name the CLI would ask a person")

        let logs = try schema(of: ["logs", "tail"], project: project)
        XCTAssertTrue(logs.properties["app"]?.objectValue?["description"]?.stringValue?.contains("com.example.MyApp") == true)
    }

    func testAllCommandsStillLeavesOutWhatServesOrAsks() {
        let all = MCPCommandToolSpec.specs(in: Self.tree, allCommands: true)
        XCTAssertGreaterThan(all.count, MCPCommandToolSpec.curated.count)
        for spec in all {
            XCTAssertFalse(MCPCommandToolSpec.neverOffered.contains(spec.path), spec.name)
            XCTAssertFalse(MCPCommandToolSpec.neverOffered.contains([spec.path[0]]), spec.name)
        }
        XCTAssertEqual(Set(all.map(\.name)).count, all.count, "tool names are unique")
        XCTAssertEqual(MCPCommandToolSpec.specs(in: Self.tree, allCommands: false).map(\.name), MCPCommandToolSpec.curated.map(\.name))
    }

    // MARK: - Calls

    func testACallBecomesTheCLIsArgv() throws {
        let project = Self.noProject()
        let tap = try tool(["input", "tap"]).invocation(["x": .number(10), "y": .number(20.5)], project: project).arguments
        XCTAssertEqual(Array(tap.prefix(2)), ["input", "tap"])
        XCTAssertTrue(tap.contains("--x=10"), "\(tap)")
        XCTAssertTrue(tap.contains("--y=20.5"), "\(tap)")
        XCTAssertEqual(tap.last, "--json")

        // A positional goes after --, so a value that starts with a dash is still text.
        let type = try tool(["input", "type"]).invocation(["text": .string("-dash")], project: project).arguments
        XCTAssertEqual(type, ["input", "type", "--json", "--", "-dash"])

        // An option's value rides in --name=value for the same reason.
        let mock = try tool(["mock", "set"]).invocation([
            "server": .string("http://127.0.0.1:3201"),
            "method": .string("*/Get"),
            "body": .object(["name": .string("Ana")]),
            "matchHeader": .array([.string("a: 1"), .string("b: 2")]),
        ], project: project).arguments
        XCTAssertTrue(mock.contains(#"--body={"name":"Ana"}"#), "a JSON body may come as JSON: \(mock)")
        XCTAssertTrue(mock.contains("--match-header=a: 1") && mock.contains("--match-header=b: 2"), "\(mock)")
        XCTAssertTrue(mock.contains("--method=*/Get"), "\(mock)")

        // Launch arguments follow --; KEY=VALUE options may come as an object.
        let launch = try tool(["app", "launch"]).invocation([
            "launchArguments": .array([.string("-Flag"), .string("YES")]),
            "env": .object(["COUNT": .number(3)]),
            "force": .bool(true),
        ], project: project).arguments
        XCTAssertEqual(Array(launch.suffix(3)), ["--", "-Flag", "YES"])
        XCTAssertTrue(launch.contains("--env=COUNT=3"), "\(launch)")
        XCTAssertTrue(launch.contains("--force"), "\(launch)")
        XCTAssertTrue(launch.contains("--json"))
        XCTAssertFalse(launch.contains("--force=true"))

        // A flag left false is left out; a null is as good as absent.
        let quiet = try tool(["app", "launch"]).invocation(["force": .bool(false), "scheme": .null], project: project).arguments
        XCTAssertEqual(quiet, ["app", "launch", "--json"])
    }

    func testMistakesComeBackAsErrorsThatSayWhatIsTaken() throws {
        let project = Self.noProject()
        let tap = try tool(["input", "tap"])
        XCTAssertThrowsError(try tap.invocation(["bogus": .number(1)], project: project)) { error in
            let message = (error as? SimToolError)?.message ?? ""
            XCTAssertTrue(message.contains("no parameter `bogus`"), message)
            XCTAssertTrue(message.contains("x"), message)
        }
        XCTAssertThrowsError(try tap.invocation(["x": .string("left")], project: project))
        XCTAssertThrowsError(try tool(["mock", "set"]).invocation(["method": .string("a"), "times": .number(1.5)], project: project))
        XCTAssertThrowsError(try tool(["input", "type"]).invocation(["text": .array([.string("a")])], project: project), "one value, not a list")
        // kebab-case is read as its camelCase.
        let swipe = try tool(["input", "swipe"]).invocation(["start-x": .number(1), "startY": .number(2), "endX": .number(3), "endY": .number(4)], project: project)
        XCTAssertTrue(swipe.arguments.contains("--start-x=1"), "\(swipe.arguments)")
    }

    func testAProfileExpandsIntoArgumentsEnvironmentAndADeeplink() throws {
        let (project, root) = try Self.project(yaml: Self.yaml + """

        profiles:
          greet:
            arguments: ["-Greeting", "${GREETING}"]
            env: { MODE: "demo" }
            deeplink: "example://home"
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let launch = try tool(["app", "launch"])

        let call = try launch.invocation([
            "profile": .string("greet"),
            "vars": .object(["GREETING": .string("Hola")]),
            "launchArguments": .array([.string("-Extra")]),
            "waitSeconds": .number(5),
        ], project: project, environment: [:])
        XCTAssertEqual(Array(call.arguments.suffix(4)), ["--", "-Greeting", "Hola", "-Extra"], "the profile's arguments go first")
        XCTAssertTrue(call.arguments.contains("--env=MODE=demo"), "\(call.arguments)")
        XCTAssertFalse(call.arguments.contains { $0.contains("waitSeconds") || $0.contains("wait-seconds") })
        XCTAssertEqual(call.deeplinkAfterLaunch, "example://home")

        // The server's environment supplies what `vars` does not.
        let fromEnvironment = try launch.invocation(["profile": .string("greet")], project: project, environment: ["GREETING": "Hi"])
        XCTAssertTrue(fromEnvironment.arguments.contains("Hi"))

        XCTAssertThrowsError(try launch.invocation(["profile": .string("greet")], project: project, environment: [:]), "an unresolved ${VAR} fails")
        XCTAssertThrowsError(try launch.invocation(["profile": .string("nope")], project: project, environment: [:])) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("greet"), "names the profiles there are")
        }
    }

    func testTheProjectsServerAndAppAreFilledIn() throws {
        let (project, root) = try Self.project(yaml: Self.yaml)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(try tool(["mock", "list"]).invocation([:], project: project)) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("server_start"))
        }
        // Without a server, network events read the app's own container.
        let events = try tool(["network", "events"]).invocation([:], project: project).arguments
        XCTAssertTrue(events.contains("--app=com.example.MyApp"), "\(events)")

        var served = project
        served.server = SessionInfo(
            sessionId: "s1",
            pid: 1,
            device: SimulatorDevice(udid: "AAAA", name: "iPhone", runtime: "", state: "Booted", isAvailable: true),
            url: "http://127.0.0.1:3297",
            api: "http://127.0.0.1:3297/api",
            startedAt: Date(),
            projectRoot: root.path
        )
        let list = try tool(["mock", "list"]).invocation([:], project: served).arguments
        XCTAssertTrue(list.contains("--server=http://127.0.0.1:3297"), "\(list)")
        let elsewhere = try tool(["mock", "list"]).invocation(["port": .number(3400)], project: served).arguments
        XCTAssertFalse(elsewhere.contains { $0.hasPrefix("--server=") }, "a server named in the call wins: \(elsewhere)")

        let logs = try tool(["logs", "tail"]).invocation([:], project: project).arguments
        XCTAssertTrue(logs.contains("--app=com.example.MyApp"), "\(logs)")
        let everything = try tool(["logs", "tail"]).invocation(["app": .string("")], project: project).arguments
        XCTAssertFalse(everything.contains { $0.hasPrefix("--app") }, "\"\" is every process: \(everything)")
    }

    func testAConfigNamedWithConfigIsPassedOn() throws {
        let (loaded, root) = try Self.project(yaml: Self.yaml)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = loaded
        project.explicitConfigPath = loaded.config?.sourcePath
        let tap = try tool(["input", "tap"]).invocation(["id": .string("ok")], project: project).arguments
        XCTAssertTrue(tap.contains("--device=iPhone 16 Pro"), "\(tap)")
        let test = try tool(["test", "run"]).invocation(["test": .string("a.yml")], project: project).arguments
        XCTAssertTrue(test.contains("--config=\(loaded.config!.sourcePath)"), "\(test)")
    }

    // MARK: - Answers

    func testAnAnswerIsTheCommandsJSON() throws {
        let ok = try Self.answer(stdout: #"{"tapped":true}"#, stderr: ["Tapping"], status: 0, verdicts: false)
        XCTAssertFalse(ok.isError)
        XCTAssertEqual(ok.structured?["tapped"], .bool(true))
        XCTAssertTrue(ok.content.contains(.text("Tapping")), "stderr goes along as notes")

        let list = try Self.answer(stdout: #"[1,2]"#, status: 0, verdicts: false)
        XCTAssertEqual(list.structured?["result"], .array([.number(1), .number(2)]), "structured content is an object")

        // A test that failed its criteria answered the question; that is not a failed call.
        let unsatisfied = try Self.answer(stdout: #"{"verdict":"unsatisfied"}"#, status: 1, verdicts: true)
        XCTAssertFalse(unsatisfied.isError)
        XCTAssertEqual(unsatisfied.structured?["verdict"], .string("unsatisfied"))

        let failed = try Self.answer(stdout: #"{"error":"x"}"#, status: 1, verdicts: false)
        XCTAssertTrue(failed.isError)

        XCTAssertThrowsError(try Self.answer(stdout: "", stderr: ["Error: Missing expected argument '--start-x'"], status: 64, verdicts: false)) { error in
            let text = (error as? SimToolError)?.message ?? ""
            XCTAssertTrue(text.contains("--start-x"), text)
            XCTAssertTrue(text.contains("status 64"), text)
        }
    }

    func testACommandRunsAsAProcessAndCanBeStopped() async throws {
        let lines = Lines()
        let quick = try await LegacyCommand.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo working >&2; printf '{\"a\":1}'"],
            directory: nil
        ) { lines.append($0) }
        XCTAssertEqual(quick.status, 0)
        XCTAssertEqual(String(decoding: quick.stdout, as: UTF8.self), #"{"a":1}"#)
        XCTAssertEqual(quick.stderrLines, ["working"])
        XCTAssertEqual(lines.all, ["working"], "stderr is how it is going")

        // Cancelling the task stops the process.
        let task = Task {
            try await LegacyCommand.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 30"], directory: nil) { _ in }
        }
        try await Task.sleep(for: .milliseconds(300))
        let started = Date()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("a cancelled run does not answer")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        }
    }

    // MARK: - What agents stumbled on

    func testNetworkEventsAreBriefUnlessToldOtherwise() throws {
        let project = Self.noProject()
        let brief = try tool(["network", "events"]).invocation(["server": .string("http://127.0.0.1:3297")], project: project).arguments
        XCTAssertTrue(brief.contains("--brief"), "\(brief)")
        let whole = try tool(["network", "events"]).invocation([
            "server": .string("http://127.0.0.1:3297"),
            "brief": .bool(false),
            "method": .string("GetProfile"),
        ], project: project).arguments
        XCTAssertFalse(whole.contains("--brief"), "\(whole)")
        XCTAssertTrue(whole.contains("--method=GetProfile"), "\(whole)")
    }

    func testTheBriefListAndTheMethodFilter() throws {
        let payload = NetworkLoggerEventsPayload(events: [
            NetworkLoggerEvent(
                id: "1", timestamp: "2026-01-01T00:00:01.000Z", appBundleID: "com.example.MyApp", networkProtocol: "grpc",
                durationMilliseconds: 12.6,
                request: NetworkLoggerRequest(path: "/example.v1.Profile/GetProfile", bodyPreview: String(repeating: "x", count: 2000)),
                response: NetworkLoggerResponse(grpcStatusCode: "0")
            ),
            NetworkLoggerEvent(
                id: "2", timestamp: "2026-01-01T00:00:02.000Z", networkProtocol: "grpc", durationMilliseconds: 3,
                request: NetworkLoggerRequest(path: "/example.v1.Profile/CheckDetails"),
                response: NetworkLoggerResponse(grpcStatusCode: "14", grpcStatusMessage: "mocked"),
                mocked: true, mockRuleId: "mock-1"
            ),
            NetworkLoggerEvent(
                id: "3", timestamp: "2026-01-01T00:00:03.000Z", networkProtocol: "http", durationMilliseconds: 40,
                request: NetworkLoggerRequest(method: "GET", url: "https://api.example.com/profile/details"),
                response: NetworkLoggerResponse(statusCode: 200)
            ),
        ])
        let details = Network.Events.filter(payload, method: "details", limit: 10)
        XCTAssertEqual(details.events.map(\.id), ["2", "3"])
        XCTAssertEqual(details.eventCount, 2)
        XCTAssertEqual(Network.Events.filter(payload, method: "PROFILE", limit: 1).events.map(\.id), ["3"], "the latest that match")

        let brief = Network.Events.brief(payload)
        XCTAssertEqual(brief.events.map(\.request), [
            "/example.v1.Profile/GetProfile",
            "/example.v1.Profile/CheckDetails",
            "GET https://api.example.com/profile/details",
        ])
        XCTAssertEqual(brief.events.map(\.status), ["0", "14 mocked", "200"])
        XCTAssertEqual(brief.events[0].durationMilliseconds, 13)
        XCTAssertEqual(brief.events.map(\.mocked), [false, true, false])
        XCTAssertEqual(brief.events[1].mockRuleId, "mock-1")
        let encoded = String(decoding: try JSONEncoder().encode(brief), as: UTF8.self)
        XCTAssertFalse(encoded.contains("xxxx"), "no bodies: \(encoded)")
    }

    func testALaunchWithAServerArmsTheAppsLoggers() throws {
        typealias Launch = AppCommand.Launch
        let server = "http://127.0.0.1:3297"
        XCTAssertEqual(try Launch.launchEnvironment(given: ["A": "1"], server: nil, physicalDevice: false, config: nil), ["A": "1"])
        XCTAssertEqual(try Launch.launchEnvironment(given: [:], server: "", physicalDevice: false, config: nil), [:])
        XCTAssertEqual(try Launch.launchEnvironment(given: [:], server: server, physicalDevice: false, config: nil), [
            "SIMTOOL_NETWORK_LOGGER": "1", "SIMTOOL_STATE_LOGGER": "1", "SIMTOOL_SERVER_URL": server,
        ])
        // A simulator posts to loopback, where a server open to the network
        // answers plain HTTP; a physical device only reaches it as named.
        let door = "https://192.168.1.20:3297"
        XCTAssertEqual(try Launch.launchEnvironment(given: [:], server: door, physicalDevice: false, config: nil)["SIMTOOL_SERVER_URL"], server)
        XCTAssertEqual(try Launch.launchEnvironment(given: [:], server: door, physicalDevice: true, config: nil)["SIMTOOL_SERVER_URL"], door)
        XCTAssertEqual(
            try Launch.launchEnvironment(given: ["SIMTOOL_STATE_LOGGER": "0"], server: server, physicalDevice: false, config: nil)["SIMTOOL_STATE_LOGGER"], "0",
            "an --env entry wins"
        )
        let (project, root) = try Self.project(yaml: Self.yaml + "\nstateLogger: false\n")
        defer { try? FileManager.default.removeItem(at: root) }
        let quiet = try Launch.launchEnvironment(given: [:], server: server, physicalDevice: false, config: project.config)
        XCTAssertNil(quiet["SIMTOOL_STATE_LOGGER"], "the config's stateLogger: false holds: \(quiet)")
        XCTAssertEqual(quiet["SIMTOOL_NETWORK_LOGGER"], "1")
        XCTAssertThrowsError(try Launch.launchEnvironment(given: [:], server: "3297", physicalDevice: false, config: nil))
    }

    func testALaunchReportsToTheProjectsRunningServer() throws {
        let (project, root) = try Self.project(yaml: Self.yaml)
        defer { try? FileManager.default.removeItem(at: root) }
        let alone = try tool(["app", "launch"]).invocation([:], project: project).arguments
        XCTAssertFalse(alone.contains { $0.hasPrefix("--server") }, "no server, no loggers: \(alone)")
        XCTAssertTrue(try schema(of: ["app", "launch"], project: project).description.contains("server_start first"))

        let served = Self.served(project, root: root)
        let armed = try tool(["app", "launch"]).invocation([:], project: served).arguments
        XCTAssertTrue(armed.contains("--server=http://127.0.0.1:3297"), "\(armed)")
        let bare = try tool(["app", "launch"]).invocation(["server": .string("")], project: served).arguments
        XCTAssertTrue(bare.contains("--server="), "\"\" launches without them: \(bare)")
        XCTAssertTrue(try schema(of: ["app", "launch"], project: served).description.contains("arms the app's SimTool network and state loggers"))
    }

    func testTapAndWaitWaitsForWhatTheTapBrought() async throws {
        let screen = try FakeScreen()
        defer { screen.remove() }
        let provider = SimToolMCPServer(
            definitions: MCPToolRegistry.definitions(legacy: MCPLegacyBridge.definitions(tree: Self.tree, waitBudget: 5), allTools: false),
            explicitConfig: nil,
            directory: screen.directory,
            waitBudget: 5,
            executable: screen.executable
        )
        let title = #"{"label":"Save","type":"StaticText","frame":[10,10,50,20]}"#
        let button = #"{"label":"Save","type":"Button","frame":[10,500,80,44]}"#

        // "Save" is on the screen the tap leaves; the wait is for the one it brings.
        try screen.show("[\(title)]", afterTap: "[\(title),\(button)]")
        let brought = await provider.call("tap_and_wait", arguments: ["label": .string("Next"), "waitText": .string("Save"), "timeout": .number(3)], context: MCPCallContext())
        XCTAssertFalse(brought.isError, "\(brought.content)")
        XCTAssertEqual(brought.structured?["node"]?.objectValue?["type"]?.stringValue, "Button")

        // A tap that changes nothing does not pass for one that did.
        try screen.show("[\(title)]", afterTap: nil)
        let unchanged = await provider.call("tap_and_wait", arguments: ["label": .string("Next"), "waitText": .string("Save"), "timeout": .number(1)], context: MCPCallContext())
        XCTAssertTrue(unchanged.isError)
        XCTAssertTrue(unchanged.structured?["message"]?.stringValue?.contains("before the tap") == true, "\(unchanged.content)")

        // A formatted number's no-break spaces read as typed ones.
        try screen.show("[]", afterTap: #"[{"label":"+1 415 555 0100","type":"StaticText","frame":[40,360,142,20]}]"#)
        let number = await provider.call("tap_and_wait", arguments: ["label": .string("Next"), "waitLabel": .string("+1 415 555 0100"), "timeout": .number(3)], context: MCPCallContext())
        XCTAssertFalse(number.isError, "\(number.content)")
    }

    // MARK: - Fixtures

    /// A stand-in for the simtool binary: `ax tree` prints the screen, `input
    /// tap` moves it on to what the tap shows.
    private struct FakeScreen {
        let directory: URL
        var executable: URL { directory.appendingPathComponent("simtool") }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("MCPFakeScreen-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = """
            #!/bin/sh
            here=$(cd "$(dirname "$0")" && pwd)
            case "$1" in
              ax) cat "$here/screen.json" ;;
              input) if [ -f "$here/next.json" ]; then cp "$here/next.json" "$here/screen.json"; fi; printf '{"ok":true}' ;;
            esac
            """
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }

        func show(_ nodes: String, afterTap next: String?) throws {
            try #"{"nodes":\#(nodes)}"#.write(to: directory.appendingPathComponent("screen.json"), atomically: true, encoding: .utf8)
            let nextFile = directory.appendingPathComponent("next.json")
            try? FileManager.default.removeItem(at: nextFile)
            if let next { try #"{"nodes":\#(next)}"#.write(to: nextFile, atomically: true, encoding: .utf8) }
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private static func served(_ project: ProjectContext, root: URL) -> ProjectContext {
        var served = project
        served.server = SessionInfo(
            sessionId: "s1",
            pid: 1,
            device: SimulatorDevice(udid: "AAAA", name: "iPhone", runtime: "", state: "Booted", isAvailable: true),
            url: "http://127.0.0.1:3297",
            api: "http://127.0.0.1:3297/api",
            startedAt: Date(),
            projectRoot: root.path
        )
        return served
    }

    private static let yaml = """
    simulator: iPhone 16 Pro
    bundleId: com.example.MyApp
    build:
      workspace: App.xcworkspace
      scheme: App
    """

    private struct Schema {
        var object: [String: JSONValue]
        var description: String
        var properties: [String: JSONValue] { object["properties"]?.objectValue ?? [:] }
        var required: [String] { object["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        func type(_ name: String) -> String? { properties[name]?.objectValue?["type"]?.stringValue }
    }

    private func tool(_ path: [String]) throws -> MCPCommandTool {
        let spec = try XCTUnwrap(MCPCommandToolSpec.curated.first { $0.path == path })
        let command = try XCTUnwrap(CommandIntrospection.command(at: path, in: Self.tree))
        return MCPCommandTool(spec: spec, command: command)
    }

    private func schema(of path: [String], project: ProjectContext) throws -> Schema {
        let tool = try tool(path).definition(exposure: .core).tool(project: project, waitBudget: 45)
        return Schema(object: try XCTUnwrap(tool.inputSchema.objectValue), description: tool.description)
    }

    private static func noProject() -> ProjectContext {
        ProjectContext(config: nil, configError: nil, explicitConfigPath: nil, directory: FileManager.default.temporaryDirectory, server: nil, tests: [])
    }

    private static func project(yaml: String) throws -> (ProjectContext, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MCPToolsTests-\(UUID().uuidString)")
        let simtool = root.appendingPathComponent(".simtool")
        try FileManager.default.createDirectory(at: simtool, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("App.xcworkspace"), withIntermediateDirectories: true)
        try yaml.write(to: simtool.appendingPathComponent("config.yml"), atomically: true, encoding: .utf8)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        let project = ProjectContext(config: config, configError: nil, explicitConfigPath: nil, directory: URL(fileURLWithPath: config.projectRoot), server: nil, tests: [])
        return (project, root)
    }

    /// What a finished command's output answers with.
    private static func answer(stdout: String, stderr: [String] = [], status: Int32, verdicts: Bool) throws -> MCPCallResult {
        let finished = LegacyCommandOutput(arguments: ["input", "tap", "--json"], stdout: Data(stdout.utf8), stderrLines: stderr, status: status)
        return try MCPCommandTool.output(of: finished, verdicts: verdicts).callResult()
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}
