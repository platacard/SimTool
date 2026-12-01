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
}
