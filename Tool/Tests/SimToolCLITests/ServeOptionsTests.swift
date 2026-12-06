import ArgumentParser
import SimToolCore
import SimToolOperations
import XCTest
@testable import SimToolCLI

/// What `serve` takes: every option still parses — launchd plists and scripts
/// pass them — and what the binary spawns of itself (a detached child) parses
/// back into the same settings.
final class ServeOptionsTests: XCTestCase {
    func testServeParsesWithoutBuiltInPortAndHostDefaults() throws {
        let command = try Serve.parse([])
        XCTAssertNil(command.device)
        XCTAssertNil(command.host)
        XCTAssertNil(command.port)
        XCTAssertNil(command.config)
        XCTAssertFalse(command.noReclaim)
        XCTAssertFalse(command.web, "serve must not open the browser by default")
    }

    func testEveryPublicOptionParses() throws {
        let serve = try Serve.parse([
            "--device", "iPhone 17", "--app", "com.example.app", "--port", "3300", "--host", "127.0.0.1",
            "--network", "--config", "/tmp/p/.simtool/config.yml", "--detach", "--web", "--verbose", "--json",
            "--no-network", "--no-state", "--idle-timeout", "5m", "--asleep",
            "--allow-origin", "https://a.example", "--allow-origin", "https://b.example",
            "--install-from", "https://builds.example/simulator/",
            "--stream-fps", "30", "--stream-bitrate", "2M", "--stream-max-size", "1024",
            "--slim", "--slim-keep", "push", "--slim-all",
        ])
        XCTAssertEqual(serve.device, "iPhone 17")
        XCTAssertEqual(serve.app, "com.example.app")
        XCTAssertEqual(serve.port, 3300)
        XCTAssertEqual(serve.host, "127.0.0.1")
        XCTAssertTrue(serve.network)
        XCTAssertEqual(serve.config, "/tmp/p/.simtool/config.yml")
        XCTAssertTrue(serve.detach)
        XCTAssertTrue(serve.web)
        XCTAssertTrue(serve.verbose)
        XCTAssertTrue(serve.common.json)
        XCTAssertTrue(serve.noNetwork)
        XCTAssertTrue(serve.noState)
        XCTAssertEqual(serve.idleTimeout, "5m")
        XCTAssertTrue(serve.asleep)
        XCTAssertEqual(serve.allowOrigin, ["https://a.example", "https://b.example"])
        XCTAssertEqual(serve.installFrom, ["https://builds.example/simulator/"])
        XCTAssertEqual(serve.streamFlags, StreamFlags(fps: 30, bitrate: "2M", maxSize: 1024))
        XCTAssertTrue(serve.slimFlags.isRequested)
    }

    /// Hidden or deprecated, but a LaunchAgent plist or a server SimTool started
    /// itself passes them: removing one would crash-loop the agent.
    func testTheHiddenOptionsStillParse() throws {
        let serve = try Serve.parse(["--no-open", "--detached-child", "--session-id", "abc", "--no-reclaim"])
        XCTAssertTrue(serve.noOpen)
        XCTAssertTrue(serve.detachedChild)
        XCTAssertEqual(serve.sessionId, "abc")
        XCTAssertTrue(serve.noReclaim)
        let help = Serve.helpMessage()
        for hidden in ["--no-open", "--detached-child", "--session-id", "--no-reclaim"] {
            XCTAssertFalse(help.contains(hidden), "\(hidden) stays out of --help")
        }
    }

    // MARK: - Slimming

    func testNoSlimmingUnlessAsked() throws {
        let serve = try Serve.parse([])
        XCTAssertEqual(serve.slimFlags, SlimFlags())
        XCTAssertFalse(serve.slimFlags.isRequested)
    }

    func testSlimAloneKeepsTheDefaults() throws {
        let serve = try Serve.parse(["--slim"])
        XCTAssertEqual(serve.slimFlags, SlimFlags(slim: true))
        XCTAssertEqual(try serve.slimFlags.request(), SimulatorSlimRequest())
    }

    func testSlimKeepRepeatsAndImpliesSlim() throws {
        let serve = try Serve.parse(["--slim-keep", "widgets", "--slim-keep", "siri,search"])
        XCTAssertEqual(serve.slimFlags.keep, ["widgets", "siri,search"])
        XCTAssertTrue(serve.slimFlags.isRequested)
        XCTAssertEqual(try serve.slimFlags.request()?.keep, ["widgets", "siri,search"])
    }

    func testSlimAllImpliesSlim() throws {
        XCTAssertEqual(try Serve.parse(["--slim-all"]).slimFlags.request()?.all, true)
    }

    func testTheSlimFlagsGoToADetachedChildAsGiven() throws {
        let serve = try Serve.parse(["--slim", "--slim-keep", "push", "--slim-all", "--detach"])
        XCTAssertEqual(serve.slimFlags.arguments, ["--slim", "--slim-keep", "push", "--slim-all"])
    }

    // MARK: - What the binary spawns of itself

    func testTheChildParsesTheIdleTimeoutItWasGiven() throws {
        let args = detachedServerArguments(
            parameters: ServeParameters(device: nil, host: "127.0.0.1", port: 3200),
            sessionId: "abc", app: nil, verbose: false, reclaimPort: true, config: nil, idleTimeout: "2m"
        )
        XCTAssertEqual(args.first, "serve")
        XCTAssertEqual(try Serve.parse(args.dropFirst().map { $0 }).idleTimeout, "2m")
    }

    func testTheChildParsesTheLoggersLeftOff() throws {
        let args = detachedServerArguments(
            parameters: ServeParameters(device: nil, host: "127.0.0.1", port: 3200),
            sessionId: "abc", app: "com.example.app", verbose: false, reclaimPort: true, noNetwork: true, config: nil
        )
        XCTAssertEqual(try Serve.parse(args.dropFirst().map { $0 }).noNetwork, true)
    }

    func testTheServerAnAutostartSpawnsParses() throws {
        // `server_start`: never reclaims, asleep when asked, a config and an app.
        let args = detachedServerArguments(
            parameters: ServeParameters(device: nil, host: "127.0.0.1", port: 3201),
            sessionId: "abc", app: "com.example.app", verbose: false, reclaimPort: false, config: "/tmp/p/.simtool/config.yml", asleep: true
        )
        let serve = try Serve.parse(args.dropFirst().map { $0 })
        XCTAssertTrue(serve.detachedChild)
        XCTAssertTrue(serve.noReclaim)
        XCTAssertTrue(serve.asleep)
    }

    // MARK: - Parameters, browser, loggers

    func testBrowserOpensOnlyWhenWebRequested() {
        XCTAssertFalse(shouldOpenBrowser(webRequested: false, json: false, detachedChild: false),
                       "the browser must stay closed unless --web is passed")
        XCTAssertTrue(shouldOpenBrowser(webRequested: true, json: false, detachedChild: false))
        XCTAssertFalse(shouldOpenBrowser(webRequested: true, json: true, detachedChild: false),
                       "--json output is for scripts; never open a browser")
        XCTAssertFalse(shouldOpenBrowser(webRequested: true, json: false, detachedChild: true),
                       "detached children run headless")
    }

    // `serve --app` launches the app itself — the stdout-capture relaunch, the
    // viewer's Launch — so it arms the loggers to report to it, as `app_launch` does.
    func testServeArmsTheLoggersOfTheAppItLaunches() throws {
        let armed = try Serve.parse(["--app", "com.example.app"]).appLoggers(host: "127.0.0.1", port: 3315, config: nil)
        XCTAssertEqual(armed, [
            "SIMCTL_CHILD_SIMTOOL_NETWORK_LOGGER": "1",
            "SIMCTL_CHILD_SIMTOOL_STATE_LOGGER": "1",
            "SIMCTL_CHILD_SIMTOOL_SERVER_URL": "http://127.0.0.1:3315",
        ])
        XCTAssertEqual(try Serve.parse(["--app", "com.example.app", "--no-network"]).appLoggers(host: "0.0.0.0", port: 3200, config: nil), [
            "SIMCTL_CHILD_SIMTOOL_STATE_LOGGER": "1",
            "SIMCTL_CHILD_SIMTOOL_SERVER_URL": "http://127.0.0.1:3200",
        ], "a server on every interface is reached on loopback")
        XCTAssertEqual(try Serve.parse(["--app", "com.example.app", "--no-network", "--no-state"]).appLoggers(host: "127.0.0.1", port: 3200, config: nil), [:])
        let quiet = ProjectConfig(simulator: "booted", bundleId: "com.example.app", build: .init(scheme: "App"), networkLogger: false)
        XCTAssertEqual(try Serve.parse(["--app", "com.example.app"]).appLoggers(host: "127.0.0.1", port: 3200, config: quiet).keys.sorted(),
                       ["SIMCTL_CHILD_SIMTOOL_SERVER_URL", "SIMCTL_CHILD_SIMTOOL_STATE_LOGGER"], "the config's networkLogger: false holds")
        XCTAssertEqual(try Serve.parse([]).appLoggers(host: "127.0.0.1", port: 3200, config: nil), [:], "no app, nothing to arm")
        // Without --app this process arms nothing, but the switches reach the
        // server, which arms a build installed from a URL and launched.
        XCTAssertEqual(try Serve.parse(["--no-state"]).armedLoggers(config: nil), AppLoggers(network: true, state: false))
        XCTAssertEqual(try Serve.parse([]).armedLoggers(config: quiet), AppLoggers(network: false, state: true))
    }

    func testServeParametersPreferExplicitFlagsOverConfig() {
        let params = ServeParameters.resolve(device: "UDID-1", host: "0.0.0.0", port: 3311, config: configFixture)
        XCTAssertEqual(params, ServeParameters(device: "UDID-1", host: "0.0.0.0", port: 3311, network: true))
    }

    func testServeParametersFallBackToConfigValues() {
        let params = ServeParameters.resolve(device: nil, host: nil, port: nil, config: configFixture)
        XCTAssertEqual(params, ServeParameters(device: "iPhone 16 Pro", host: "192.168.0.10", port: 4400, network: true))
    }

    func testServeParametersFallBackToBuiltInsWithoutConfig() {
        let params = ServeParameters.resolve(device: nil, host: nil, port: nil, config: nil)
        XCTAssertEqual(params, ServeParameters(device: nil, host: "127.0.0.1", port: 3200))
    }

    // The network door opens when asked for — by the flag or the config — or
    // when the host is one other devices reach: never plain HTTP to the network.
    func testServeOpensTheNetworkDoorWhenAskedOrWhenOthersReachTheHost() throws {
        XCTAssertTrue(ServeParameters.resolve(device: nil, host: nil, port: nil, network: true, config: nil).network)
        XCTAssertTrue(try Serve.parse(["--network"]).network)
        XCTAssertFalse(try Serve.parse([]).network)
        var config = configFixture
        config.server = ProjectConfig.Server(host: "127.0.0.1", port: 4400, network: true)
        XCTAssertTrue(ServeParameters.resolve(device: nil, host: nil, port: nil, config: config).network)
        config.server.network = false
        XCTAssertFalse(ServeParameters.resolve(device: nil, host: nil, port: nil, config: config).network)
        let arguments = detachedServerArguments(parameters: ServeParameters(device: "UDID-1", host: "127.0.0.1", port: 3311, network: true), sessionId: "S", app: nil, verbose: false, reclaimPort: true, config: nil)
        XCTAssertTrue(arguments.contains("--network"), "the detached server opens the door too: \(arguments)")
        XCTAssertFalse(detachedServerArguments(parameters: ServeParameters(device: nil, host: "127.0.0.1", port: 3311), sessionId: "S", app: nil, verbose: false, reclaimPort: true, config: nil).contains("--network"))
    }

    func testServeNamesAPhysicalDeviceAsOne() {
        let device = SimulatorDevice(udid: "00008150-000A1B2C3D4E5F60", name: "Test iPhone", runtime: "iOS 27.2", state: "Connected", isAvailable: true, kind: .physical, model: "iPhone Air")
        XCTAssertTrue(deviceLine(device).hasPrefix("Test iPhone · iPhone Air — a physical device, through AXe"))
        XCTAssertEqual(deviceLine(SimulatorDevice(udid: "U", name: "iPhone 17 Pro", runtime: "r", state: "Booted", isAvailable: true)), "iPhone 17 Pro")
    }

    // The firewall's list spells a path in /tmp with /private, or without it.
    func testTheFirewallRuleForThisExecutableIsFound() {
        let listing = [
            "ALF: total number of apps = 2 ",
            "",
            "1 : /private/tmp/build/debug/simtool ",
            "             (Allow incoming connections) ",
            "",
            "2 : /opt/homebrew/bin/simtool ",
            "             (Block incoming connections) ",
        ].joined(separator: "\n")
        XCTAssertTrue(FirewallCheck.allows("/tmp/build/debug/simtool", listing: listing))
        XCTAssertTrue(FirewallCheck.allows("/private/tmp/build/debug/simtool", listing: listing))
        XCTAssertFalse(FirewallCheck.allows("/opt/homebrew/bin/simtool", listing: listing), "blocked")
        XCTAssertFalse(FirewallCheck.allows("/usr/local/bin/simtool", listing: listing), "no rule yet: macOS asks")
    }

    private var configFixture: ProjectConfig {
        ProjectConfig(
            simulator: "iPhone 16 Pro",
            bundleId: "com.example.MyApp",
            build: ProjectConfig.Build(workspace: "App.xcworkspace", scheme: "App"),
            server: ProjectConfig.Server(host: "192.168.0.10", port: 4400)
        )
    }
}
