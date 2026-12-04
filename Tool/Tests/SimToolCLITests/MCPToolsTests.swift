import Foundation
import XCTest
@testable import SimToolCLI
import SimToolCore

/// `simtool mcp` turns the command tree into tools and a call into the argv
/// a person would type — these pin both against the real tree.
final class MCPToolsTests: XCTestCase {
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
        XCTAssertNotNil(test.properties[MCPCommandTool.waitParameter], "a run that may take minutes offers waitSeconds")
        XCTAssertNil(try schema(of: ["input", "tap"], project: project).properties[MCPCommandTool.waitParameter])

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

    func testAnAnswerIsTheCommandsJSON() {
        let ok = MCPCommandTool.result(of: Self.finishedJob(stdout: #"{"tapped":true}"#, stderr: ["Tapping"], status: 0), verdicts: false)
        XCTAssertFalse(ok.isError)
        XCTAssertEqual(ok.structured?["tapped"], .bool(true))
        XCTAssertTrue(ok.content.contains(.text("Tapping")), "stderr goes along as notes")

        let list = MCPCommandTool.result(of: Self.finishedJob(stdout: #"[1,2]"#, status: 0), verdicts: false)
        XCTAssertEqual(list.structured?["result"], .array([.number(1), .number(2)]), "structured content is an object")

        // A test that failed its criteria answered the question; that is not a failed call.
        let unsatisfied = MCPCommandTool.result(of: Self.finishedJob(stdout: #"{"verdict":"unsatisfied"}"#, status: 1), verdicts: true)
        XCTAssertFalse(unsatisfied.isError)
        XCTAssertEqual(unsatisfied.structured?["verdict"], .string("unsatisfied"))

        let failed = MCPCommandTool.result(of: Self.finishedJob(stdout: #"{"error":"x"}"#, status: 1), verdicts: false)
        XCTAssertTrue(failed.isError)

        let usage = MCPCommandTool.result(of: Self.finishedJob(stdout: "", stderr: ["Error: Missing expected argument '--start-x'"], status: 64), verdicts: false)
        XCTAssertTrue(usage.isError)
        guard case .text(let text) = usage.content.first else { return XCTFail("text") }
        XCTAssertTrue(text.contains("--start-x"), text)
        XCTAssertTrue(text.contains("status 64"), text)
    }

    func testAJobRunsTheCommandAndCanBeStopped() async throws {
        let runner = MCPJobRunner(executable: URL(fileURLWithPath: "/bin/sh"))
        let quick = try runner.start(tool: "t", arguments: ["-c", "echo working >&2; printf '{\"a\":1}'"], directory: nil)
        let lines = Lines()
        let finished = await runner.wait(for: quick, upTo: 5) { lines.append($0) }
        XCTAssertTrue(finished)
        XCTAssertEqual(quick.exitStatus, 0)
        XCTAssertEqual(String(decoding: quick.stdout, as: UTF8.self), #"{"a":1}"#)
        XCTAssertEqual(quick.stderrLines, ["working"])

        let slow = try runner.start(tool: "t", arguments: ["-c", "sleep 30"], directory: nil)
        let early = await runner.wait(for: slow, upTo: 0.3) { _ in }
        XCTAssertFalse(early, "past its wait a call answers with the job")
        XCTAssertEqual(runner.job(slow.id)?.id, slow.id)
        runner.terminateAll()
        let stopped = await runner.wait(for: slow, upTo: 5) { _ in }
        XCTAssertTrue(stopped)
        XCTAssertNotEqual(slow.exitStatus, 0)

        let unlisted = try runner.start(tool: "t", arguments: ["-c", "true"], directory: nil, listed: false)
        XCTAssertNil(runner.job(unlisted.id), "a step of a tool made here is not a job to wait for")
    }

    // MARK: - Fixtures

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

    private func schema(of path: [String], project: MCPProject) throws -> Schema {
        let tool = try tool(path).tool(project: project, waitBudget: 45)
        return Schema(object: try XCTUnwrap(tool.inputSchema.objectValue), description: tool.description)
    }

    private static func noProject() -> MCPProject {
        MCPProject(config: nil, configError: nil, explicitConfigPath: nil, directory: FileManager.default.temporaryDirectory, server: nil, tests: [])
    }

    private static func project(yaml: String) throws -> (MCPProject, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MCPToolsTests-\(UUID().uuidString)")
        let simtool = root.appendingPathComponent(".simtool")
        try FileManager.default.createDirectory(at: simtool, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("App.xcworkspace"), withIntermediateDirectories: true)
        try yaml.write(to: simtool.appendingPathComponent("config.yml"), atomically: true, encoding: .utf8)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        let project = MCPProject(config: config, configError: nil, explicitConfigPath: nil, directory: URL(fileURLWithPath: config.projectRoot), server: nil, tests: [])
        return (project, root)
    }

    private static func finishedJob(stdout: String, stderr: [String] = [], status: Int32) -> MCPJob {
        let job = MCPJob(id: "job-1", tool: "t", arguments: ["input", "tap", "--json"], process: Process())
        job.appendOutput(Data(stdout.utf8))
        job.appendOutput(Data())
        job.appendError(Data(stderr.map { $0 + "\n" }.joined().utf8))
        job.appendError(Data())
        job.exited(status)
        return job
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
}
