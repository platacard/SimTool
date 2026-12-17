import Foundation
import XCTest
@testable import SimToolCore

final class SimulatorAppLifecycleTests: XCTestCase {
    // `simctl install` copies a bundle with its files' sizes and modification
    // times, so the installed copy carries the stamp of the .app it came from.
    func testInstallIsNeededUnlessTheSimulatorHasThisVeryBuild() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let built = try makeApp(at: root.appendingPathComponent("Build/Example.app", isDirectory: true))
        try Data("strings".utf8).write(to: built.appendingPathComponent("Main.strings"))
        let app = SimulatorBuiltApp(path: built.path, bundleIdentifier: "com.example.app", source: "test")

        let installed = root.appendingPathComponent("Container/Example.app", isDirectory: true)
        try FileManager.default.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try copyPreservingTimes(built, to: installed)
        let installedStamp = try XCTUnwrap(SimulatorAppProductStamp(appBundleURL: installed))

        XCTAssertFalse(SimulatorAppLifecycleClient.needsInstall(app, installed: installedStamp), "the device runs this very build")
        XCTAssertTrue(SimulatorAppLifecycleClient.needsInstall(app, installed: nil), "nothing installed")

        // The build system rebuilt the app: a file in it was rewritten.
        let executable = built.appendingPathComponent("Example")
        try Data("binary v2".utf8).write(to: executable)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: executable.path)
        XCTAssertTrue(SimulatorAppLifecycleClient.needsInstall(app, installed: installedStamp), "a rebuilt app is another build")

        let gone = SimulatorBuiltApp(path: root.appendingPathComponent("Missing.app").path, bundleIdentifier: "com.example.app", source: "test")
        XCTAssertTrue(SimulatorAppLifecycleClient.needsInstall(gone, installed: installedStamp), "a bundle that cannot be read is never the installed one")
    }

    func testProductStampChangesWhenAnythingInTheBundleIsRewritten() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try makeApp(at: root.appendingPathComponent("Example.app", isDirectory: true))
        try Data("dylib v1".utf8).write(to: app.appendingPathComponent("Example.debug.dylib"))
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Base.lproj"), withIntermediateDirectories: true)
        try Data("strings".utf8).write(to: app.appendingPathComponent("Base.lproj/Main.strings"))

        let stamp = try XCTUnwrap(SimulatorAppProductStamp(appBundleURL: app))
        XCTAssertEqual(stamp.fileCount, 4)
        XCTAssertEqual(SimulatorAppProductStamp(appBundleURL: app), stamp, "reading it twice reads the same bundle")

        // With ENABLE_DEBUG_DYLIB the executable is a stub: a rebuild relinks
        // the dylib beside it and leaves the stub alone.
        let dylib = app.appendingPathComponent("Example.debug.dylib")
        try Data("dylib v2".utf8).write(to: dylib)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: dylib.path)
        let relinked = try XCTUnwrap(SimulatorAppProductStamp(appBundleURL: app))
        XCTAssertNotEqual(relinked, stamp)

        // A resource rewritten with the same size, at another time.
        let strings = app.appendingPathComponent("Base.lproj/Main.strings")
        try Data("STRINGS".utf8).write(to: strings)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 10)], ofItemAtPath: strings.path)
        XCTAssertNotEqual(SimulatorAppProductStamp(appBundleURL: app), relinked)

        XCTAssertNil(SimulatorAppProductStamp(appBundleURL: root.appendingPathComponent("Missing.app")))
        XCTAssertNil(SimulatorAppProductStamp(appBundleURL: strings), "a file is no bundle")
    }

    func testBundleIdentifierDiscovery() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Example.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.app"],
            format: .xml,
            options: 0
        )
        try plist.write(to: app.appendingPathComponent("Info.plist"))

        XCTAssertEqual(try SimulatorAppLifecycleClient.bundleIdentifier(appBundleURL: app), "com.example.app")

        let missing = root.appendingPathComponent("Missing.app", isDirectory: true)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        let missingPlist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "Missing"], format: .xml, options: 0)
        try missingPlist.write(to: missing.appendingPathComponent("Info.plist"))
        XCTAssertThrowsError(try SimulatorAppLifecycleClient.bundleIdentifier(appBundleURL: missing)) { error in
            XCTAssertTrue(error.localizedDescription.contains(missing.path))
        }
    }

    func testSimctlLaunchArgumentsTerminateRunningAndForwardLaunchArguments() {
        let withArgs = SimulatorAppLifecycleClient.simctlLaunchArguments(
            deviceUDID: "DEVICE",
            bundleIdentifier: "com.example.app",
            launchArguments: ["-DebugFlag", "1234", "-AnotherFlag", "value"]
        )
        XCTAssertEqual(withArgs, [
            "simctl", "launch", "--terminate-running-process",
            "DEVICE", "com.example.app",
            "-DebugFlag", "1234", "-AnotherFlag", "value",
        ])

        let withoutArgs = SimulatorAppLifecycleClient.simctlLaunchArguments(
            deviceUDID: "DEVICE",
            bundleIdentifier: "com.example.app"
        )
        XCTAssertEqual(withoutArgs, [
            "simctl", "launch", "--terminate-running-process",
            "DEVICE", "com.example.app",
        ])
    }

    func testLaunchEnvironmentParsingValidationAndSimctlChildEnvironment() throws {
        let environment = try SimulatorAppLifecycleClient.parseLaunchEnvironment([
            "SIMTOOL_NETWORK_LOGGER=1",
            "SIMTOOL_SERVER_URL=http://127.0.0.1:3311/path?token=a=b",
            "EMPTY=",
        ])

        XCTAssertEqual(environment["SIMTOOL_NETWORK_LOGGER"], "1")
        XCTAssertEqual(environment["SIMTOOL_SERVER_URL"], "http://127.0.0.1:3311/path?token=a=b")
        XCTAssertEqual(environment["EMPTY"], "")

        XCTAssertThrowsError(try SimulatorAppLifecycleClient.parseLaunchEnvironment(["INVALID"]))
        XCTAssertThrowsError(try SimulatorAppLifecycleClient.parseLaunchEnvironment(["=value"]))
        XCTAssertThrowsError(try SimulatorAppLifecycleClient.parseLaunchEnvironment(["BAD-KEY=value"]))

        let simctlEnvironment = SimulatorAppLifecycleClient.simctlChildEnvironment(
            launchEnvironment: environment,
            base: ["BASE": "value"]
        )
        XCTAssertEqual(simctlEnvironment["BASE"], "value")
        XCTAssertEqual(simctlEnvironment["SIMCTL_CHILD_SIMTOOL_NETWORK_LOGGER"], "1")
        XCTAssertEqual(simctlEnvironment["SIMCTL_CHILD_SIMTOOL_SERVER_URL"], "http://127.0.0.1:3311/path?token=a=b")
        XCTAssertEqual(simctlEnvironment["SIMCTL_CHILD_EMPTY"], "")
    }

    /// A bundle with what a built app has at least: an Info.plist naming the
    /// executable, and the executable.
    @discardableResult
    private func makeApp(at app: URL, executable: String = "Example", bundleIdentifier: String = "com.example.app") throws -> URL {
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": bundleIdentifier, "CFBundleExecutable": executable],
            format: .xml,
            options: 0
        )
        try plist.write(to: app.appendingPathComponent("Info.plist"))
        try Data("binary v1".utf8).write(to: app.appendingPathComponent(executable))
        return app
    }

    /// What `simctl install` does to the files' metadata: `cp -Rp` keeps
    /// sizes and modification times.
    private func copyPreservingTimes(_ source: URL, to destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cp")
        process.arguments = ["-Rp", source.path, destination.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
