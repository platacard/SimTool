import Foundation
import XCTest
@testable import SimToolCore

final class SimulatorBuiltAppTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testTheCallsPathWinsOverTheConfigs() throws {
        let configured = try makeApp("Products/Debug-iphonesimulator/Example.app", bundleId: "com.example.app")
        let explicit = try makeApp("Elsewhere/Other.app", bundleId: "com.example.other")
        var config = ProjectConfig(simulator: "booted", bundleId: "com.example.app", appPath: configured.path)
        config.appPathFile = "config.local.yml"

        let fromCall = try SimulatorBuiltApp.resolve(explicit: explicit.path, config: config)
        XCTAssertEqual(fromCall.path, explicit.path)
        XCTAssertEqual(fromCall.bundleIdentifier, "com.example.other", "the bundle id is the app's own, not the config's")
        XCTAssertEqual(fromCall.source, "the call's `appPath`")

        let fromConfig = try SimulatorBuiltApp.resolve(explicit: "  ", config: config)
        XCTAssertEqual(fromConfig.path, configured.path)
        XCTAssertEqual(fromConfig.source, "`appPath` in config.local.yml")

        let named = try SimulatorBuiltApp.resolve(explicit: explicit.path, config: nil, parameter: "path")
        XCTAssertEqual(named.source, "the call's `path`")
    }

    func testNoAppSaysWhatToSetAndThatSimToolDoesNotBuild() {
        XCTAssertThrowsError(try SimulatorBuiltApp.resolve(explicit: nil, config: nil)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("pass `appPath`"), message)
            XCTAssertTrue(message.contains("SimTool does not build apps"), message)
            XCTAssertTrue(message.contains("`noInstall`"), message)
        }

        var config = ProjectConfig(simulator: "booted", bundleId: "com.example.app")
        XCTAssertThrowsError(try SimulatorBuiltApp.resolve(explicit: nil, config: config)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("no `appPath:`"), message)
            XCTAssertTrue(message.contains("Build com.example.app for the iOS simulator"), message)
            XCTAssertTrue(message.contains(".simtool/config.yml") && message.contains(".simtool/config.local.yml"), message)
            XCTAssertTrue(message.contains("`noInstall`"), message)
            XCTAssertFalse(message.contains("`build:`"), "a config without the old block is not told about it")
        }

        config.ignoredBuild = ["config.yml"]
        XCTAssertThrowsError(try SimulatorBuiltApp.resolve(explicit: nil, config: config, parameter: "path", alternative: nil)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("The `build:` block in config.yml is no longer read"), message)
            XCTAssertTrue(message.contains("or pass `path`"), message)
            XCTAssertFalse(message.contains("noInstall"), "app_install has no other way: \(message)")
        }
    }

    func testAMissingAppSaysWhereItLookedAndWhatIsBesideIt() throws {
        try makeApp("Products/Debug-iphonesimulator/Example Dev.app", bundleId: "com.example.app")
        try makeApp("Products/Debug-iphonesimulator/ExampleUITests-Runner.app", bundleId: "com.example.runner")
        let missing = root.appendingPathComponent("Products/Debug-iphonesimulator/Example.app").path
        var config = ProjectConfig(simulator: "booted", bundleId: "com.example.app", appPath: missing)
        config.appPathFile = "config.yml"

        XCTAssertThrowsError(try SimulatorBuiltApp.resolve(explicit: nil, config: config)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("No app at \(missing) (`appPath` in config.yml)"), message)
            XCTAssertTrue(message.contains("build it for the iOS simulator with your build system"), message)
            XCTAssertTrue(message.contains("holds: Example Dev.app, ExampleUITests-Runner.app."), message)
        }

        let nowhere = root.appendingPathComponent("NoSuchFolder/Example.app").path
        XCTAssertThrowsError(try SimulatorBuiltApp.resolve(explicit: nowhere, config: nil)) { error in
            XCTAssertFalse(error.localizedDescription.contains("holds:"), error.localizedDescription)
        }
    }

    func testOnlyASimulatorAppBundleIsTaken() throws {
        let file = root.appendingPathComponent("Example.ipa")
        try Data("zip".utf8).write(to: file)
        XCTAssertThrowsError(try SimulatorBuiltApp.resolve(explicit: file.path, config: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains("is not an .app bundle"), error.localizedDescription)
        }

        let folder = root.appendingPathComponent("Products", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertThrowsError(try SimulatorBuiltApp.resolve(explicit: folder.path, config: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains("is not an .app bundle"), error.localizedDescription)
        }

        let device = try makeApp("Debug-iphoneos/Example.app", bundleId: "com.example.app", platforms: ["iPhoneOS"])
        XCTAssertThrowsError(try SimulatorBuiltApp.resolve(explicit: device.path, config: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains("not the simulator"), error.localizedDescription)
        }
    }

    @discardableResult
    private func makeApp(_ relativePath: String, bundleId: String, platforms: [String] = ["iPhoneSimulator"]) throws -> URL {
        let app = root.appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleId,
            "CFBundleExecutable": "Example",
            "CFBundleSupportedPlatforms": platforms,
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"))
        try Data("binary".utf8).write(to: app.appendingPathComponent("Example"))
        return app
    }
}
