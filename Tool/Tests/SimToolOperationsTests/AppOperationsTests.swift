import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

/// The launch's logic that needs no simulator: the loggers it arms, the profile
/// it starts from, what the call adds on top.
final class AppOperationsTests: XCTestCase {
    private let server = "http://127.0.0.1:3297"

    private func config(extra: String = "") throws -> ProjectConfig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AppOperationsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".simtool"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("App.xcworkspace"), withIntermediateDirectories: true)
        let yaml = """
        simulator: iPhone 16 Pro
        bundleId: com.example.MyApp
        build:
          workspace: App.xcworkspace
          scheme: App
        \(extra)
        """
        try yaml.write(to: root.appendingPathComponent(".simtool/config.yml"), atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try ProjectConfigLoader.load(startDirectory: root)
    }

    func testALaunchWithAServerArmsTheAppsLoggers() throws {
        typealias Launch = AppOperations
        XCTAssertEqual(try Launch.launchEnvironment(given: ["A": "1"], server: nil, physicalDevice: false, config: nil), ["A": "1"])
        XCTAssertEqual(try Launch.launchEnvironment(given: [:], server: "", physicalDevice: false, config: nil), [:], "\"\" launches without them")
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
            "an env entry of the same name wins"
        )
        XCTAssertThrowsError(try Launch.launchEnvironment(given: [:], server: "3297", physicalDevice: false, config: nil))
    }

    func testTheConfigCanTurnALoggerOff() throws {
        let quiet = try AppOperations.launchEnvironment(given: [:], server: server, physicalDevice: false, config: try config(extra: "stateLogger: false"))
        XCTAssertNil(quiet["SIMTOOL_STATE_LOGGER"], "the config's stateLogger: false holds: \(quiet)")
        XCTAssertEqual(quiet["SIMTOOL_NETWORK_LOGGER"], "1")
    }

    func testTheAppFacingURLIsTheSessionsOwnAddress() throws {
        // A server that took the next free port: the app is told that one.
        XCTAssertEqual(try AppOperations.appFacingURL(server: "http://127.0.0.1:3203", physicalDevice: false), "http://127.0.0.1:3203")
        XCTAssertEqual(try AppOperations.appFacingURL(server: "http://0.0.0.0:3203", physicalDevice: false), "http://127.0.0.1:3203")
    }

    func testAProfileResolvesItsVariables() throws {
        let config = try config(extra: """
        profiles:
          greet:
            arguments: ["-Greeting", "${GREETING}"]
            env: { MODE: "demo" }
            deeplink: "example://home"
        """)
        let launch = try AppOperations.resolveProfile(named: "greet", variables: ["GREETING": "Hola"], environment: [:], config: config)
        XCTAssertEqual(launch.arguments, ["-Greeting", "Hola"])
        XCTAssertEqual(launch.environment, ["MODE": "demo"])
        XCTAssertEqual(launch.deeplink, "example://home")
        // The server's environment supplies what `vars` does not; `vars` wins over it.
        XCTAssertEqual(try AppOperations.resolveProfile(named: "greet", variables: [:], environment: ["GREETING": "Hi"], config: config).arguments, ["-Greeting", "Hi"])
        XCTAssertEqual(try AppOperations.resolveProfile(named: "greet", variables: ["GREETING": "Hola"], environment: ["GREETING": "Hi"], config: config).arguments, ["-Greeting", "Hola"])
        XCTAssertThrowsError(try AppOperations.resolveProfile(named: "greet", variables: [:], environment: [:], config: config), "an unresolved ${VAR} fails")
        XCTAssertThrowsError(try AppOperations.resolveProfile(named: "nope", variables: [:], environment: [:], config: config)) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("greet"), "names the profiles there are")
        }
        XCTAssertThrowsError(try AppOperations.resolveProfile(named: "greet", variables: [:], environment: [:], config: nil), "no config, no profiles")
    }

    func testTheProfilesArgumentsAndEnvironmentGoFirst() {
        let request = AppLaunchRequest(
            profile: ResolvedLaunch(profile: "greet", arguments: ["-Greeting", "Hola"], environment: ["MODE": "demo", "A": "profile"], deeplink: "example://home"),
            environment: ["A=call"],
            launchArguments: ["-Extra"]
        )
        XCTAssertEqual(request.effectiveArguments, ["-Greeting", "Hola", "-Extra"])
        XCTAssertEqual(request.effectiveEnvironment, ["A=profile", "MODE=demo", "A=call"], "the call's entry comes last, so it wins")
        XCTAssertEqual(request.deeplinkAfterLaunch, "example://home")
        XCTAssertEqual(
            try SimulatorAppLifecycleClient.parseLaunchEnvironment(request.effectiveEnvironment)["A"], "call"
        )
        XCTAssertNil(AppLaunchRequest().deeplinkAfterLaunch)
    }

    // A launch with nothing to install fails before a simulator is chosen,
    // let alone booted: the message says what to set.
    func testALaunchWithNoAppFailsBeforeTouchingASimulator() async {
        let config = ProjectConfig(simulator: "no-such-simulator", bundleId: "com.example.App")
        let context = OperationContext(
            project: ProjectContext(config: config, directory: FileManager.default.temporaryDirectory),
            caller: "app_launch"
        )
        do {
            _ = try await AppOperations.launch(AppLaunchRequest(), context: context)
            XCTFail("launched with no app")
        } catch {
            let message = (error as? SimToolError)?.message ?? "\(error)"
            XCTAssertTrue(message.contains("no `appPath:`"), message)
            XCTAssertTrue(message.contains("`noInstall`"), message)
        }

        do {
            _ = try await AppOperations.install(path: nil, device: nil, context: context)
            XCTFail("installed with no app")
        } catch {
            let message = (error as? SimToolError)?.message ?? "\(error)"
            XCTAssertTrue(message.contains("or pass `path`"), message)
            XCTAssertFalse(message.contains("noInstall"), message)
        }

        let bare = OperationContext(project: ProjectContext(directory: FileManager.default.temporaryDirectory), caller: "app_launch")
        do {
            _ = try await AppOperations.launch(AppLaunchRequest(noInstall: true), context: bare)
            XCTFail("launched with no bundle id")
        } catch {
            let message = (error as? SimToolError)?.message ?? "\(error)"
            XCTAssertTrue(message.contains("`bundleId`"), message)
        }
    }
}
