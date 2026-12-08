import Foundation
import XCTest
@testable import SimToolCore

// The apps menu: what a device has installed, what runs, and the launches through SimTool that order it.
final class InstalledAppsTests: XCTestCase {
    func testReadsADevicesAppsAndWhichOfThemRun() throws {
        let apps = Data(#"""
        {"result": {"apps": [
          {"bundleIdentifier": "com.example.app", "name": "Example Debug", "version": "2.1", "bundleVersion": "7", "hidden": false, "appClip": false,
           "url": "file:///private/var/containers/Bundle/Application/AAA/Example.app/"},
          {"bundleIdentifier": "com.example.clip", "name": "Clip", "appClip": true, "url": "file:///x/Clip.app/"},
          {"bundleIdentifier": "com.example.hidden", "name": "Hidden", "hidden": true},
          {"bundleIdentifier": "com.example.other", "name": "Other", "url": "file:///private/var/containers/Bundle/Application/BBB/Other.app/"}
        ]}}
        """#.utf8)
        let listed = try InstalledApps.parseDevicectlApps(apps)
        XCTAssertEqual(listed.map(\.app.bundleId), ["com.example.app", "com.example.other"])
        XCTAssertEqual(listed.first?.app.version, "2.1 (7)")
        XCTAssertEqual(listed.first?.app.name, "Example Debug")
        let processes = Data(#"""
        {"result": {"runningProcesses": [
          {"processIdentifier": 1148, "executable": "file:///private/var/containers/Bundle/Application/AAA/Example.app/Example"},
          {"processIdentifier": 37, "executable": "file:///System/Library/CoreServices/SpringBoard.app/SpringBoard"}
        ]}}
        """#.utf8)
        XCTAssertEqual(InstalledApps.runningOnDevice(processesJSON: processes, apps: listed), ["com.example.app"])
        XCTAssertThrowsError(try InstalledApps.parseDevicectlApps(Data("{}".utf8)))
    }

    func testReadsASimulatorsUserAppsAndWhichOfThemRun() throws {
        let listapps = Data("""
        {
            "com.apple.mobilesafari" =     {
                ApplicationType = System;
                CFBundleDisplayName = Safari;
                CFBundleIdentifier = "com.apple.mobilesafari";
            };
            "com.example.app" =     {
                ApplicationType = User;
                CFBundleDisplayName = "Example Debug";
                CFBundleIdentifier = "com.example.app";
                CFBundleShortVersionString = "2.1";
                CFBundleVersion = 7;
            };
        }
        """.utf8)
        let apps = try InstalledApps.parseSimctlListapps(listapps)
        XCTAssertEqual(apps, [InstalledApp(bundleId: "com.example.app", name: "Example Debug", version: "2.1 (7)")])
        let launchctl = """
        PID\tStatus\tLabel
        4211\t0\tUIKitApplication:com.example.app[5c1e][rb-legacy]
        -\t0\tcom.apple.something
        4300\t0\tUIKitApplication:com.apple.mobilesafari[0a9f]
        """
        XCTAssertEqual(InstalledApps.runningOnSimulator(launchctl: launchctl), ["com.example.app", "com.apple.mobilesafari"])
    }

    func testTheHistoryKeepsEachWayOnceNewestFirstAndOrdersTheApps() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-launches-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = AppLaunchHistory(file: directory.appendingPathComponent("device.json"))
        XCTAssertEqual(history.entries, [])
        history.record(.init(bundleId: "com.example.app", profile: "staging", arguments: [], launchedAt: 100))
        history.record(.init(bundleId: "com.example.app", arguments: ["-UseProxy", "YES"], environment: ["LOG": "1"], launchedAt: 200))
        history.record(.init(bundleId: "com.example.app", profile: "staging", arguments: [], launchedAt: 300))
        history.record(.init(bundleId: "com.example.tool", arguments: [], launchedAt: 250))

        let again = AppLaunchHistory(file: history.file)
        XCTAssertEqual(again.entries.count, 4, "kept across servers")
        let recent = again.recent(for: "com.example.app")
        XCTAssertEqual(recent.map(\.launchedAt), [300, 200], "the same way twice is offered once, at its latest")
        XCTAssertEqual(recent.last?.environment, ["LOG": "1"])
        XCTAssertEqual(again.lastLaunched(), ["com.example.app": 300, "com.example.tool": 250])

        let ordered = InstalledApps.ordered([
            InstalledApp(bundleId: "com.example.zeta", name: "Zeta"),
            InstalledApp(bundleId: "com.example.tool", name: "Tool"),
            InstalledApp(bundleId: "com.example.running", name: "Running", running: true),
            InstalledApp(bundleId: "com.example.alpha", name: "alpha"),
            InstalledApp(bundleId: "com.example.app", name: "App"),
        ], history: again)
        XCTAssertEqual(ordered.map(\.bundleId),
                       ["com.example.app", "com.example.tool", "com.example.running", "com.example.alpha", "com.example.zeta"])
        XCTAssertEqual(ordered.first?.recent.first?.profile, "staging")
        XCTAssertEqual(ordered.first?.lastLaunchedAt, 300)

        for index in 0..<(AppLaunchHistory.capacity + 5) {
            history.record(.init(bundleId: "com.example.app", arguments: ["\(index)"], launchedAt: Double(1_000 + index)))
        }
        XCTAssertEqual(history.entries.count, AppLaunchHistory.capacity)
        XCTAssertEqual(history.recent(for: "com.example.app", limit: 3).map(\.arguments), [["204"], ["203"], ["202"]])
    }

    func testTheAgentsLaunchesAreOfferedApartWithTheirArgumentsAndEnvironment() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-launches-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = AppLaunchHistory(file: directory.appendingPathComponent("device.json"))
        history.record(.init(bundleId: "com.example.app", arguments: ["-Old"], launchedAt: 50))
        history.record(.init(bundleId: "com.example.app", arguments: ["-UITests", "YES"], environment: ["API_URL": "https://example.test", "LOG": "1"],
                             by: .agent, launchedAt: 100))
        history.record(.init(bundleId: "com.example.app", arguments: ["-Mine"], by: .viewer, launchedAt: 200))
        history.record(.init(bundleId: "com.example.app", arguments: ["-UITests", "YES"], environment: ["LOG": "1", "API_URL": "https://example.test"],
                             by: .agent, launchedAt: 300))
        history.record(.init(bundleId: "com.example.app", by: .agent, launchedAt: 400))

        let app = try XCTUnwrap(InstalledApps.ordered([InstalledApp(bundleId: "com.example.app", name: "App")], history: history).first)
        XCTAssertEqual(app.agentLaunches.map(\.launchedAt), [400, 300], "the agent's, newest first, the same way once")
        XCTAssertEqual(app.agentLaunches.last?.arguments, ["-UITests", "YES"])
        XCTAssertEqual(app.agentLaunches.last?.environment, ["API_URL": "https://example.test", "LOG": "1"])
        XCTAssertEqual(app.recent.map(\.arguments), [["-Mine"], ["-Old"]], "a person's, and those kept before SimTool noted who")
        XCTAssertEqual(app.lastLaunchedAt, 400, "an agent's launch puts the app on top too")

        let json = String(decoding: try JSON.data(app, pretty: false), as: UTF8.self)
        XCTAssertTrue(json.contains(#""agentLaunches":[{"#), json)
    }

    func testAHistoryKeptBeforeWhoLaunchedWasNotedStillReads() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-launches-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("device.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"[{"bundleId":"com.example.app","arguments":["-A"],"environment":{},"launchedAt":10}]"#.utf8).write(to: file)
        let entries = AppLaunchHistory(file: file).entries
        XCTAssertEqual(entries.map(\.arguments), [["-A"]])
        XCTAssertNil(entries.first?.by)
    }

    func testTheAgentsHistoryIsTheProjectsAndStaysOutOfGit() throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-project-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: project) }
        let simtool = project.appendingPathComponent(".simtool", isDirectory: true)
        let history = AppLaunchHistory(simtoolDirectory: simtool, deviceUDID: "00008150-000A1B2C3D4E5F60")
        XCTAssertEqual(history.file.path, simtool.appendingPathComponent("launch-history/00008150-000A1B2C3D4E5F60.json").path)
        history.record(.init(bundleId: "com.example.app", environment: ["TOKEN": "x"], by: .agent))
        XCTAssertEqual(try String(contentsOf: simtool.appendingPathComponent(".gitignore"), encoding: .utf8), SimToolDirectory.gitignoreContents,
                       "the environment it keeps never reaches git")
        XCTAssertEqual(history.entries.first?.by, .agent)
    }
}
