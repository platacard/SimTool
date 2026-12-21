import Foundation
import XCTest
import Yams
@testable import SimToolCore

final class ProjectConfigLoaderTests: XCTestCase {
    // How long a simulator SimTool holds may sit unused: unset is the
    // default, `off` never, anything else is a duration.
    func testIdleTimeoutReadsAsADuration() throws {
        for (value, expected) in [("15m", 900.0), ("90", 90), ("off", 0), ("\"off\"", 0)] as [(String, TimeInterval)] {
            let root = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            try writeConfig(minimalYAML + "\nidleTimeout: \(value)\n", in: root)
            XCTAssertEqual(try ProjectConfigLoader.load(startDirectory: root).idleTimeout, expected, value)
        }
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(minimalYAML, in: root)
        XCTAssertNil(try ProjectConfigLoader.load(startDirectory: root).idleTimeout)
        try assertLoadThrows(minimalYAML + "\nidleTimeout: soon\n", contains: "Invalid `idleTimeout`")
    }

    func testLoadsConfigFromWorkingDirectory() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(minimalYAML, in: root)

        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.simulator, "iPhone 16 Pro")
        XCTAssertEqual(config.bundleId, "com.example.MyApp")
        // No app to install unless the config names one; nothing about a build.
        XCTAssertNil(config.appPath)
        XCTAssertNil(config.appPathFile)
        XCTAssertTrue(config.ignoredBuild.isEmpty)
        XCTAssertTrue(config.files.notes.isEmpty)
        // Server defaults.
        XCTAssertEqual(config.server.host, "127.0.0.1")
        XCTAssertEqual(config.server.port, 3200)
        XCTAssertTrue(config.deeplinks.isEmpty)
        // Network and state loggers default on; app-facing URL points at the default server.
        XCTAssertTrue(config.networkLogger)
        XCTAssertTrue(config.stateLogger)
        XCTAssertEqual(config.appFacingServerURL, "http://127.0.0.1:3200")
        XCTAssertEqual(
            config.sourcePath,
            root.appendingPathComponent(".simtool/config.yml").standardizedFileURL.path
        )
        XCTAssertEqual(config.simtoolDirectory.path, root.appendingPathComponent(".simtool").standardizedFileURL.path)
    }

    // `projectRoot` resolves symlinks, not merely `standardizedFileURL`: on
    // macOS `/tmp` is itself a symlink to `/private/tmp`, so the same project
    // reached through either spelling must compare equal — otherwise it looks
    // foreign depending on which one happened to be current.
    func testProjectRootResolvesSymlinksSoTmpAndPrivateTmpAgree() throws {
        let name = "ProjectConfigLoaderTests-\(UUID().uuidString)"
        let viaTmp = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: viaTmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: viaTmp) }
        try writeConfig(minimalYAML, in: viaTmp)
        // Same directory, reached the way it would be if `/tmp` were not
        // resolved — the two must still name one project, not two.
        let viaPrivateTmp = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(name, isDirectory: true)

        let reachedThroughTmp = try ProjectConfigLoader.load(startDirectory: viaTmp)
        let reachedThroughPrivateTmp = try ProjectConfigLoader.load(startDirectory: viaPrivateTmp)

        XCTAssertEqual(reachedThroughTmp.projectRoot, reachedThroughPrivateTmp.projectRoot)
    }

    func testDiscoversConfigInAncestorDirectory() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(minimalYAML, in: root)
        let nested = root.appendingPathComponent("a/b/c", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        let config = try ProjectConfigLoader.load(startDirectory: nested)
        XCTAssertEqual(config.bundleId, "com.example.MyApp")
    }

    func testExplicitPathOverridesDiscovery() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configDir = root.appendingPathComponent("cfg", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let custom = configDir.appendingPathComponent("custom.yml")
        try Data(minimalYAML.utf8).write(to: custom)
        let elsewhere = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: elsewhere) }

        let config = try ProjectConfigLoader.load(explicitPath: custom.path, startDirectory: elsewhere)
        XCTAssertEqual(config.simulator, "iPhone 16 Pro")
    }

    func testExplicitPathAnchorsSimtoolDirectoryAtItsParent() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configDir = root.appendingPathComponent("cfg", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        // Relative paths resolve against the parent of the config's directory.
        try Data((minimalYAML + "\nappPath: Build/App.app\n").utf8).write(to: configDir.appendingPathComponent("custom.yml"))

        let config = try ProjectConfigLoader.load(
            explicitPath: configDir.appendingPathComponent("custom.yml").path,
            startDirectory: root
        )
        XCTAssertEqual(config.simtoolDirectory.path, configDir.standardizedFileURL.path)
        XCTAssertEqual(config.appPath, root.appendingPathComponent("Build/App.app").standardizedFileURL.path)
    }

    func testExplicitPathMissingThrows() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try ProjectConfigLoader.load(explicitPath: root.appendingPathComponent("nope.yml").path, startDirectory: root))
    }

    func testNoConfigFoundThrows() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try ProjectConfigLoader.load(startDirectory: root)) { error in
            XCTAssertTrue("\(error)".contains(".simtool/config.yml"))
        }
    }

    func testFullConfigParses() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let yaml = """
        simulator: 11111111-2222-3333-4444-555555555555
        bundleId: com.example.full
        appPath: /tmp/Build/Products/Debug-iphonesimulator/App.app
        server:
          host: 0.0.0.0
          port: 4500
        networkLogger: false
        stateLogger: false
        deeplinks:
          - name: Details
            url: myapp://items/42
          - name: Settings
            url: myapp://settings?section=general
        """
        try writeConfig(yaml, in: root)

        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.appPath, "/tmp/Build/Products/Debug-iphonesimulator/App.app")
        XCTAssertEqual(config.appPathFile, "config.yml")
        XCTAssertEqual(config.server.host, "0.0.0.0")
        XCTAssertEqual(config.server.port, 4500)
        XCTAssertEqual(config.deeplinks.map(\.name), ["Details", "Settings"])
        XCTAssertEqual(config.deeplinks.first?.url, "myapp://items/42")
        XCTAssertFalse(config.networkLogger)
        XCTAssertFalse(config.stateLogger)
        // host 0.0.0.0 is rewritten to loopback for the app-facing URL.
        XCTAssertEqual(config.appFacingServerURL, "http://127.0.0.1:4500")
    }

    // `server.network` opens the network door; a host other devices reach
    // opens it too — never plain HTTP to the network — and the app in the
    // simulator keeps reporting over loopback.
    func testTheNetworkDoorIsOpenedByAskingOrByAHostOthersReach() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(minimalYAML + "\nserver:\n  port: 3300\n  network: true\n  tls:\n    certificate: certs/server.pem\n    key: /etc/simtool/server-key.pem\n", in: root)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertTrue(config.server.network)
        XCTAssertTrue(config.server.opensNetwork)
        XCTAssertEqual(config.server.tls?.certificate, root.appendingPathComponent("certs/server.pem").standardizedFileURL.path)
        XCTAssertEqual(config.server.tls?.key, "/etc/simtool/server-key.pem")
        XCTAssertEqual(config.appFacingServerURL, "http://127.0.0.1:3300")
        try assertLoadThrows(minimalYAML + "\nserver:\n  tls:\n    certificate: a.pem\n", contains: "`server.tls`")

        XCTAssertFalse(ProjectConfig.Server().opensNetwork)
        XCTAssertFalse(ProjectConfig.Server(host: "localhost").opensNetwork)
        XCTAssertTrue(ProjectConfig.Server(host: "0.0.0.0").opensNetwork)
        XCTAssertTrue(ProjectConfig.Server(host: "192.168.1.20").opensNetwork)
        XCTAssertEqual(ProjectConfig.Server(host: "192.168.1.20", port: 3200).appFacingURL, "http://127.0.0.1:3200", "a server open to the network answers plain HTTP on loopback alone")
    }

    func testLaunchProfilesParse() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let yaml = """
        simulator: iPhone 16 Pro
        bundleId: com.example.MyApp
        profiles:
          staging-account1:
            arguments: [-UITesting, -Environment, staging, -AutoLogin, "${ACCOUNT1}", -Code, 1234]
            env: { SOME_FLAG: 1, OTHER: "yes" }
            deeplink: myapp://home
          empty-profile: {}
        """
        try writeConfig(yaml, in: root)

        let config = try ProjectConfigLoader.load(startDirectory: root)
        // Sorted by name so listings and error hints are stable.
        XCTAssertEqual(config.profiles.map(\.name), ["empty-profile", "staging-account1"])

        let profile = try config.profile(named: "staging-account1")
        // Numbers and booleans keep their literal text: argv is text.
        XCTAssertEqual(
            profile.arguments,
            ["-UITesting", "-Environment", "staging", "-AutoLogin", "${ACCOUNT1}", "-Code", "1234"]
        )
        XCTAssertEqual(profile.environment, ["SOME_FLAG": "1", "OTHER": "yes"])
        XCTAssertEqual(profile.deeplink, "myapp://home")
        XCTAssertTrue(config.profiles.first { $0.name == "empty-profile" }?.arguments.isEmpty == true)
    }

    /// A test naming a profile that does not exist must say so — launching with
    /// no arguments at all would silently test the wrong thing.
    func testUnknownProfileListsAvailableOnes() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig("""
        simulator: iPhone 16 Pro
        bundleId: com.example.MyApp
        profiles:
          staging:
            arguments: [-UITesting]
        """, in: root)

        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertThrowsError(try config.profile(named: "production")) { error in
            // Read `message` rather than interpolating: reflecting a struct
            // escapes the quotes around the profile name.
            let message = (error as? SimToolError)?.message ?? "\(error)"
            XCTAssertTrue(message.contains("Unknown launch profile 'production'"), message)
            XCTAssertTrue(message.contains("Available: staging"), message)
        }
    }

    func testInvalidProfileEnvironmentKeyThrows() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig("""
        simulator: iPhone 16 Pro
        bundleId: com.example.MyApp
        profiles:
          staging:
            env: { "BAD-KEY": 1 }
        """, in: root)

        XCTAssertThrowsError(try ProjectConfigLoader.load(startDirectory: root)) { error in
            XCTAssertTrue("\(error)".contains("invalid `env` key"))
        }
    }

    func testMissingRequiredFieldThrows() throws {
        try assertLoadThrows("""
        bundleId: com.example.MyApp
        """, contains: "simulator")

        try assertLoadThrows("""
        simulator: iPhone 16
        """, contains: "bundleId")
    }

    // The app SimTool installs is the one the project's build system made:
    // `appPath:` names it, relative to the project root like every path in
    // the config, and the personal file may name another.
    func testAppPathResolvesAgainstTheProjectRootAndKnowsItsFile() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(minimalYAML + "\nappPath: DerivedData/Build/Products/Debug-iphonesimulator/App.app\n", in: root)
        let shared = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(
            shared.appPath,
            root.appendingPathComponent("DerivedData/Build/Products/Debug-iphonesimulator/App.app").standardizedFileURL.path
        )
        XCTAssertEqual(shared.appPathFile, "config.yml")

        try writeLocalConfig("appPath: ~/Builds/App.app\n", in: root)
        let local = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(local.appPath, NSString(string: "~/Builds/App.app").expandingTildeInPath)
        XCTAssertEqual(local.appPathFile, "config.local.yml", "the personal file's path is the one taken")
    }

    // A config that SimTool 1.4 and older read still has `build:` — they
    // require it. It is not an error now: it is not read, and the config says
    // so once, where project_status and doctor show it.
    func testAnOldBuildBlockIsIgnoredWithANote() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // What an old config had, down to keys an old SimTool would refuse
        // now: nothing in the block is read, so nothing in it can fail.
        try writeConfig(minimalYAML + """

        build:
          workspace: Missing.xcworkspace
          scheme: App
          builder: something-else
          timeout: soon
        """, in: root)

        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.bundleId, "com.example.MyApp")
        XCTAssertNil(config.appPath)
        XCTAssertEqual(config.ignoredBuild, ["config.yml"])
        XCTAssertEqual(config.files.notes.count, 1, "\(config.files.notes)")
        let note = try XCTUnwrap(config.files.notes.first)
        XCTAssertTrue(note.contains("`build:` in config.yml is no longer read"), note)
        XCTAssertTrue(note.contains("set `appPath:`"), note)
        XCTAssertTrue(note.contains("SimTool 1.4 or older"), note)

        // The personal file may have one too; `build: null` there is no block.
        try writeLocalConfig("build:\n  scheme: Mine\n", in: root)
        XCTAssertEqual(try ProjectConfigLoader.load(startDirectory: root).ignoredBuild, ["config.yml", "config.local.yml"])
        try writeLocalConfig("build: null\n", in: root)
        XCTAssertEqual(try ProjectConfigLoader.load(startDirectory: root).ignoredBuild, ["config.yml"])
    }

    // `simtool mcp` and `serve` read the config on every call: the note goes
    // to their log once per project, not once per call.
    func testTheIgnoredBuildNoteIsLoggedOncePerProject() {
        var logged: [String] = []
        let project = "/projects/\(UUID().uuidString)/.simtool"
        for _ in 0..<3 { LegacyBuildBlock.logOnce("note", for: project) { logged.append($0) } }
        LegacyBuildBlock.logOnce("other", for: project + "-2") { logged.append($0) }
        XCTAssertEqual(logged, ["note", "other"])
    }

    func testTemplatesNameTheAppToInstallAndNoBuild() throws {
        let yaml = ProjectConfigTemplate.render()
        XCTAssertTrue(yaml.contains("# appPath: "), yaml)
        XCTAssertFalse(yaml.contains("build:"), yaml)
        XCTAssertFalse(yaml.contains("scheme"), yaml)
        let local = ProjectConfigTemplate.renderLocal()
        XCTAssertTrue(local.contains("simulator: booted"), local)
        XCTAssertTrue(local.contains("# idleTimeout: 15m"), "the idle timeout is there to change: \(local)")
        XCTAssertTrue(local.contains("# appPath: "), local)

        // The rendered starter configs are structurally valid: they decode
        // (placeholders are non-empty), the simulator in the personal one.
        let raw = try YAMLDecoder().decode(RawProjectConfig.self, from: yaml)
        XCTAssertNil(raw.simulator, "the shared config names no machine's simulator")
        XCTAssertNotNil(raw.bundleId)
        XCTAssertNil(raw.appPath, "the app's path is a TODO, commented out")
        XCTAssertEqual(try YAMLDecoder().decode(RawProjectConfig.self, from: local).simulator, "booted")
    }

    func testIncompleteDeeplinkThrows() throws {
        try assertLoadThrows("""
        simulator: iPhone 16
        bundleId: com.example.MyApp
        deeplinks:
          - url: myapp://no-name
        """, contains: "missing `name`")

        try assertLoadThrows("""
        simulator: iPhone 16
        bundleId: com.example.MyApp
        deeplinks:
          - name: NoURL
        """, contains: "missing `url`")
    }

    func testDuplicateDeeplinkNamesThrows() throws {
        try assertLoadThrows("""
        simulator: iPhone 16
        bundleId: com.example.MyApp
        deeplinks:
          - name: Dup
            url: myapp://one
          - name: Dup
            url: myapp://two
        """, contains: "Duplicate deeplink name")
    }

    func testInvalidYAMLThrows() throws {
        try assertLoadThrows("""
        simulator: [unterminated
        bundleId: com.example.MyApp
        """, contains: "YAML")
    }

    // MARK: - Helpers

    func testLoadIfPresentReturnsNilWhenNoConfigExists() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(try ProjectConfigLoader.loadIfPresent(startDirectory: root))
    }

    func testLoadIfPresentLoadsDiscoveredConfig() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(minimalYAML, in: root)

        let config = try ProjectConfigLoader.loadIfPresent(startDirectory: root)
        XCTAssertEqual(config?.simulator, "iPhone 16 Pro")
        XCTAssertEqual(config?.bundleId, "com.example.MyApp")
    }

    func testLoadIfPresentStillThrowsOnInvalidDiscoveredConfig() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig("bundleId: com.example.MyApp", in: root)

        XCTAssertThrowsError(try ProjectConfigLoader.loadIfPresent(startDirectory: root)) { error in
            XCTAssertTrue("\(error)".contains("simulator"), "\(error)")
        }
    }

    func testLoadIfPresentRequiresExplicitPathToExist() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("custom.yml").path

        XCTAssertThrowsError(try ProjectConfigLoader.loadIfPresent(explicitPath: missing, startDirectory: root))
    }

    private let minimalYAML = """
    simulator: iPhone 16 Pro
    bundleId: com.example.MyApp
    """

    private func assertLoadThrows(_ yaml: String, contains needle: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeConfig(yaml, in: root)
        XCTAssertThrowsError(try ProjectConfigLoader.load(startDirectory: root), file: file, line: line) { error in
            XCTAssertTrue("\(error)".contains(needle), "Expected error to contain '\(needle)', got: \(error)", file: file, line: line)
        }
    }

    private func writeConfig(_ yaml: String, in directory: URL) throws {
        let simtoolDir = directory.appendingPathComponent(SimToolDirectory.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: simtoolDir, withIntermediateDirectories: true)
        try Data(yaml.utf8).write(to: simtoolDir.appendingPathComponent(SimToolDirectory.configFileName))
    }

    private func writeLocalConfig(_ yaml: String, in directory: URL) throws {
        let simtoolDir = directory.appendingPathComponent(SimToolDirectory.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: simtoolDir, withIntermediateDirectories: true)
        try Data(yaml.utf8).write(to: simtoolDir.appendingPathComponent(SimToolDirectory.localConfigFileName))
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
