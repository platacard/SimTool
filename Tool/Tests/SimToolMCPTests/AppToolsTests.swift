import Foundation
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

/// The app tools' calls read into requests, and their schemas for a project —
/// pure: no simulator, no xcodebuild.
final class AppToolsTests: XCTestCase {
    private static let yaml = """
    simulator: iPhone 16 Pro
    bundleId: com.example.MyApp
    build:
      workspace: App.xcworkspace
      scheme: App
    """

    private func makeProject(extra: String = "", server: Bool = false) throws -> ProjectContext {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AppToolsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".simtool"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("App.xcworkspace"), withIntermediateDirectories: true)
        try (Self.yaml + "\n" + extra).write(to: root.appendingPathComponent(".simtool/config.yml"), atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let config = try ProjectConfigLoader.load(startDirectory: root)
        var project = ProjectContext(config: config, directory: URL(fileURLWithPath: config.projectRoot))
        if server {
            project.server = SessionInfo(
                sessionId: "s1",
                pid: 1,
                device: SimulatorDevice(udid: "AAAA", name: "iPhone", runtime: "", state: "Booted", isAvailable: true),
                url: "http://127.0.0.1:3297",
                api: "http://127.0.0.1:3297/api/v1",
                startedAt: Date(),
                projectRoot: config.projectRoot
            )
        }
        return project
    }

    private func arguments(_ tool: MCPToolDefinition, _ given: [String: JSONValue]) throws -> MCPArguments {
        try MCPArguments(given, for: tool)
    }

    private struct Schema {
        var object: [String: JSONValue]
        var description: String
        var properties: [String: JSONValue] { object["properties"]?.objectValue ?? [:] }
        var required: [String] { object["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        func enumeration(_ name: String) -> JSONValue? { properties[name]?.objectValue?["enum"] }
        func text(_ name: String) -> String { properties[name]?.objectValue?["description"]?.stringValue ?? "" }
    }

    private func schema(_ tool: MCPToolDefinition, project: ProjectContext) throws -> Schema {
        let described = tool.tool(project: project, waitBudget: 45)
        return Schema(object: try XCTUnwrap(described.inputSchema.objectValue), description: described.description)
    }

    // MARK: - Launch

    func testAProfileExpandsIntoArgumentsEnvironmentAndADeeplink() throws {
        let project = try makeProject(extra: """
        profiles:
          greet:
            arguments: ["-Greeting", "${GREETING}"]
            env: { MODE: "demo" }
            deeplink: "example://home"
        """)
        let tool = AppTools.appLaunch
        let request = try AppTools.launchRequest(try arguments(tool, [
            "profile": "greet",
            "vars": .object(["GREETING": "Hola"]),
            "launchArguments": .array(["-Extra"]),
            "waitSeconds": 5,
        ]), project: project, environment: [:])
        XCTAssertEqual(Array(request.effectiveArguments.suffix(3)), ["-Greeting", "Hola", "-Extra"], "the profile's arguments go first")
        XCTAssertTrue(request.effectiveEnvironment.contains("MODE=demo"), "\(request.effectiveEnvironment)")
        XCTAssertEqual(request.deeplinkAfterLaunch, "example://home")
        XCTAssertEqual(request.profile?.profile, "greet")

        // The server's environment supplies what `vars` does not.
        let fromEnvironment = try AppTools.launchRequest(try arguments(tool, ["profile": "greet"]), project: project, environment: ["GREETING": "Hi"])
        XCTAssertTrue(fromEnvironment.effectiveArguments.contains("Hi"))

        XCTAssertThrowsError(try AppTools.launchRequest(try arguments(tool, ["profile": "greet"]), project: project, environment: [:]), "an unresolved ${VAR} fails")
        XCTAssertThrowsError(try AppTools.launchRequest(try arguments(tool, ["profile": "nope"]), project: project, environment: [:])) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("greet"), "names the profiles there are")
        }
    }

    func testAnEmptyProfileIsNoProfile() throws {
        let project = try makeProject()
        let request = try AppTools.launchRequest(try arguments(AppTools.appLaunch, ["profile": ""]), project: project, environment: [:])
        XCTAssertNil(request.profile)
    }

    func testALaunchReportsToTheProjectsRunningServerUnlessToldOtherwise() throws {
        let alone = try makeProject()
        XCTAssertNil(try AppTools.launchRequest(try arguments(AppTools.appLaunch, [:]), project: alone).loggerServer, "no server, no loggers")

        let served = try makeProject(server: true)
        XCTAssertEqual(try AppTools.launchRequest(try arguments(AppTools.appLaunch, [:]), project: served).loggerServer, "http://127.0.0.1:3297")
        XCTAssertEqual(try AppTools.launchRequest(try arguments(AppTools.appLaunch, ["server": ""]), project: served).loggerServer, "", "\"\" launches without them")
        XCTAssertEqual(try AppTools.launchRequest(try arguments(AppTools.appLaunch, ["server": "http://127.0.0.1:3400"]), project: served).loggerServer, "http://127.0.0.1:3400")
    }

    func testALaunchTakesItsOwnEnvironmentArgumentsAndDevice() throws {
        let project = try makeProject()
        let request = try AppTools.launchRequest(try arguments(AppTools.appLaunch, [
            "device": "iPhone 17", "env": .object(["A": "1"]), "launchArguments": .array(["-X", "1"]), "scheme": "Other", "force": true, "buildSetting": .array(["FOO=1"]),
        ]), project: project)
        XCTAssertEqual(request.device, "iPhone 17")
        XCTAssertEqual(request.environment, ["A=1"], "an object is read as KEY=VALUE entries")
        XCTAssertEqual(request.launchArguments, ["-X", "1"])
        XCTAssertEqual(request.build.scheme, "Other")
        XCTAssertTrue(request.build.force)
        XCTAssertEqual(request.build.buildSettings, ["FOO=1"])
    }

    func testABuildRequestReadsTheSharedParameters() throws {
        let project = try makeProject()
        let request = try AppTools.buildRequest(try arguments(AppTools.appBuild, [
            "workspace": "A.xcworkspace", "configuration": "Release", "derivedDataPath": "dd", "builder": "xcode-mcp", "buildTimeout": "45m",
        ]), project: project)
        XCTAssertEqual(request.workspace, "A.xcworkspace")
        XCTAssertEqual(request.configuration, "Release")
        XCTAssertEqual(request.derivedDataPath, "dd")
        XCTAssertEqual(request.builder, .xcodeMCP)
        XCTAssertEqual(request.buildTimeout, "45m")
        XCTAssertFalse(request.force)
        XCTAssertNil(try AppTools.buildRequest(try arguments(AppTools.appBuild, [:]), project: project).builder)
        XCTAssertThrowsError(try arguments(AppTools.appBuild, ["builder": "make"]), "an unknown builder is refused on the way in")
    }

    func testMistakesComeBackAsErrorsThatSayWhatIsTaken() throws {
        XCTAssertThrowsError(try arguments(AppTools.appBuild, ["bogus": 1])) { error in
            let message = (error as? SimToolError)?.message ?? ""
            XCTAssertTrue(message.contains("no parameter `bogus`") && message.contains("scheme"), message)
        }
        // `builder` and `force` are not an `app_test`'s.
        XCTAssertThrowsError(try arguments(AppTools.appTest, ["builder": "xcodebuild"]))
        XCTAssertThrowsError(try arguments(AppTools.appTest, ["force": true]))
        XCTAssertThrowsError(try arguments(AppTools.appCachePrune, ["olderThan": 1.5]))
        XCTAssertThrowsError(try arguments(AppTools.appInstall, [:]), "`path` is required")
        XCTAssertThrowsError(try arguments(AppTools.deeplinkOpen, [:]), "`name` is required")
    }

    // MARK: - Schemas

    func testTheProjectsProfilesDeeplinksAndDeviceAreOffered() throws {
        let project = try makeProject(extra: """
        profiles:
          greet:
            arguments: ["-Greeting", "${GREETING}"]
          plain:
            arguments: []
        deeplinks:
          - name: settings
            url: "app-settings:"
        """)
        let launch = try schema(AppTools.appLaunch, project: project)
        XCTAssertEqual(launch.enumeration("profile"), .array(["greet", "plain"]))
        XCTAssertTrue(launch.text("profile").contains("greet"), launch.text("profile"))
        XCTAssertTrue(launch.text("device").contains("iPhone 16 Pro"))
        XCTAssertTrue(launch.text("server").contains("not running"), launch.text("server"))
        XCTAssertTrue(launch.description.contains("server_start first"), launch.description)

        let open = try schema(AppTools.deeplinkOpen, project: project)
        XCTAssertEqual(open.enumeration("name"), .array(["settings"]))
        XCTAssertTrue(open.required.contains("name"), "a name is always needed: there is nobody to ask")
        XCTAssertTrue(open.text("name").contains("app-settings:"), open.text("name"))

        let info = try schema(AppTools.appInfo, project: project)
        XCTAssertTrue(info.text("app").contains("com.example.MyApp"), info.text("app"))
    }

    func testWithoutProfilesThereIsNoEnumAndTheHelpSaysSo() throws {
        let project = try makeProject()
        let launch = try schema(AppTools.appLaunch, project: project)
        XCTAssertNil(launch.enumeration("profile"))
        XCTAssertTrue(launch.text("profile").contains("this project defines none"))
        let open = try schema(AppTools.deeplinkOpen, project: project)
        XCTAssertTrue(open.text("name").contains("no `deeplinks:`"), open.text("name"))
    }

    func testARunningServerIsNamedInTheLaunchsDescription() throws {
        let served = try makeProject(server: true)
        let launch = try schema(AppTools.appLaunch, project: served)
        XCTAssertTrue(launch.description.contains("arms the app's SimTool network and state loggers"), launch.description)
        XCTAssertTrue(launch.description.contains("http://127.0.0.1:3297"), launch.description)
        XCTAssertTrue(launch.text("server").contains("http://127.0.0.1:3297"), launch.text("server"))
    }

    func testTheCatalogOfTheAppTools() throws {
        let project = try makeProject()
        // The default set: what an agent builds and launches with.
        XCTAssertEqual(AppTools.all.filter { $0.exposure == .core }.map(\.name), ["app_build", "app_launch", "deeplink_open"])
        XCTAssertEqual(AppTools.all.filter { $0.exposure == .extended }.map(\.name), ["app_test", "app_install", "app_info", "app_cache_prune"])
        // The ones that take minutes offer `waitSeconds`.
        XCTAssertEqual(Set(AppTools.all.filter(\.longRunning).map(\.name)), ["app_build", "app_launch", "app_test", "app_install"])
        let launch = try schema(AppTools.appLaunch, project: project)
        XCTAssertEqual(
            Set(launch.properties.keys),
            ["device", "env", "server", "launchArguments", "workspace", "project", "scheme", "configuration", "derivedDataPath", "buildSetting", "builder", "buildTimeout", "force", "profile", "vars", "waitSeconds"]
        )
        let build = try schema(AppTools.appBuild, project: project)
        XCTAssertEqual(Set(build.properties.keys), Set(launch.properties.keys).subtracting(["env", "server", "launchArguments", "profile", "vars"]))
        let test = try schema(AppTools.appTest, project: project)
        XCTAssertEqual(Set(test.properties.keys), ["device", "workspace", "project", "scheme", "configuration", "derivedDataPath", "buildSetting", "buildTimeout", "waitSeconds"])
        XCTAssertEqual(Set(try schema(AppTools.appCachePrune, project: project).properties.keys), ["olderThan", "all", "delete"])
        XCTAssertEqual(try schema(AppTools.appInstall, project: project).required, ["path"])
    }

    func testNoToolDescriptionNamesACommandLine() throws {
        let project = try makeProject()
        for tool in AppTools.all {
            let described = try schema(tool, project: project)
            XCTAssertFalse(described.description.contains("--"), "\(tool.name): \(described.description)")
            XCTAssertFalse(described.description.contains("simtool "), "\(tool.name): \(described.description)")
            for (name, _) in described.properties {
                XCTAssertFalse(described.text(name).contains(" --"), "\(tool.name).\(name): \(described.text(name))")
                XCTAssertFalse(described.text(name).contains("simtool "), "\(tool.name).\(name): \(described.text(name))")
            }
        }
    }

    // MARK: - A call's own config

    func testACallsConfigReplacesTheProjectsAndMustLoad() throws {
        let other = try makeProject(extra: "deeplinks:\n  - name: elsewhere\n    url: \"example://x\"")
        let base = OperationContext(project: ProjectContext(directory: FileManager.default.temporaryDirectory), caller: "deeplink_open")
        XCTAssertEqual(try AppTools.withConfig(nil, base).project.directory, base.project.directory)
        XCTAssertEqual(try AppTools.withConfig("", base).project.directory, base.project.directory)

        let replaced = try AppTools.withConfig(other.config?.sourcePath, base)
        XCTAssertEqual(replaced.project.config?.deeplinks.map(\.name), ["elsewhere"])
        XCTAssertEqual(replaced.caller, "deeplink_open", "only the project changes")

        XCTAssertThrowsError(try AppTools.withConfig("/no/such/config.yml", base), "an explicit config that is not there is not silently dropped")
    }
}
