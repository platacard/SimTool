import Foundation
import XCTest
import Yams
@testable import SimToolCore

/// The config in two files: the shared `config.yml` and the personal
/// `config.local.yml` over it, the format version, and the one-time copy of a
/// personal `config.yml`.
final class ProjectConfigLayersTests: XCTestCase {
    private let sharedYAML = """
    bundleId: com.example.MyApp
    build:
      workspace: App.xcworkspace
      scheme: App
    """

    // MARK: - Which files

    func testASingleConfigYmlLoadsAsItAlwaysDid() throws {
        let root = try project(shared: "simulator: iPhone 16 Pro\n" + sharedYAML)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.simulator, "iPhone 16 Pro")
        XCTAssertEqual(config.sourcePath, simtool(root).appendingPathComponent("config.yml").path)
        XCTAssertEqual(config.files.shared, config.sourcePath)
        XCTAssertNil(config.files.local)
        XCTAssertEqual(config.files.version, 1, "no `version:` is format 1")
        XCTAssertEqual(config.files.overlay, ProjectConfigFiles.Overlay())
        XCTAssertTrue(config.files.hints.isEmpty)
    }

    func testThePersonalFileAloneIsAConfigToo() throws {
        let root = try project(local: "simulator: booted\n" + sharedYAML)
        let config = try ProjectConfigLoader.load(startDirectory: root.appendingPathComponent("App.xcworkspace"))
        XCTAssertEqual(config.simulator, "booted")
        XCTAssertNil(config.files.shared)
        XCTAssertEqual(config.sourcePath, simtool(root).appendingPathComponent("config.local.yml").path)
        XCTAssertEqual(config.simtoolDirectory.path, simtool(root).path)
        XCTAssertEqual(config.build.workspace, root.appendingPathComponent("App.xcworkspace").standardizedFileURL.path)
    }

    func testNeitherFileIsNoConfig() throws {
        let root = try project()
        XCTAssertNil(try ProjectConfigLoader.loadIfPresent(startDirectory: root))
        XCTAssertThrowsError(try ProjectConfigLoader.load(startDirectory: root)) { error in
            let message = (error as? SimToolError)?.message ?? ""
            XCTAssertTrue(message.contains("config.yml") && message.contains("config.local.yml"), message)
        }
    }

    // MARK: - Merging

    func testMappingsMergeKeyByKeyAndThePersonalFileWins() throws {
        let root = try project(shared: """
        bundleId: com.example.MyApp
        server:
          host: 127.0.0.1
          port: 3200
          network: false
        build:
          workspace: App.xcworkspace
          scheme: App
          configuration: Debug
          settings:
            MACOSX_DEPLOYMENT_TARGET: 15.0
            SKIP_LAZY_PREBUILD: "true"
        profiles:
          team:
            arguments: [-Environment, staging]
            env: { TEAM_FLAG: "1" }
        """, local: """
        simulator: booted
        server:
          port: 3301
        build:
          configuration: Beta
          settings:
            SKIP_LAZY_PREBUILD: "false"
            EXTRA: "1"
        profiles:
          team:
            env: { MINE: "2" }
          mine:
            arguments: [-Mine]
        """)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.simulator, "booted")
        XCTAssertEqual(config.server.port, 3301)
        XCTAssertEqual(config.server.host, "127.0.0.1", "a key the personal file leaves out stays the project's")
        XCTAssertEqual(config.build.scheme, "App")
        XCTAssertEqual(config.build.configuration, "Beta")
        XCTAssertEqual(config.build.settings, ["MACOSX_DEPLOYMENT_TARGET": "15.0", "SKIP_LAZY_PREBUILD": "false", "EXTRA": "1"], "values keep their text across the merge")
        XCTAssertEqual(config.profiles.map(\.name), ["mine", "team"])
        let team = try config.profile(named: "team")
        XCTAssertEqual(team.arguments, ["-Environment", "staging"])
        XCTAssertEqual(team.environment, ["TEAM_FLAG": "1", "MINE": "2"])
        XCTAssertEqual(config.files.local, simtool(root).appendingPathComponent("config.local.yml").path)
    }

    func testListsAreReplacedWhole() throws {
        let root = try project(shared: sharedYAML + """

        simulator: booted
        deeplinks:
          - { name: Home, url: "myapp://home" }
          - { name: Settings, url: "myapp://settings" }
        network:
          intercept: [api.example.com, "*.example.net"]
        profiles:
          team: { arguments: [-A, -B] }
        """, local: """
        deeplinks:
          - { name: Mine, url: "myapp://mine" }
        network:
          intercept: [mine.example.org]
        profiles:
          team: { arguments: [-C] }
        """)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.deeplinks.map(\.name), ["Mine"])
        XCTAssertEqual(config.network.intercept, ["mine.example.org"])
        XCTAssertEqual(try config.profile(named: "team").arguments, ["-C"])
    }

    func testNullInThePersonalFileRemovesTheSharedKey() throws {
        let root = try project(shared: """
        bundleId: com.example.MyApp
        simulator: iPhone 16 Pro
        idleTimeout: 30m
        build:
          workspace: App.xcworkspace
          scheme: App
          settings: { KEEP: "1", DROP: "2" }
        network:
          intercept: [api.example.com]
        profiles:
          team: { arguments: [-A] }
          other: { arguments: [-B] }
        """, local: """
        simulator: booted
        idleTimeout: null
        build:
          settings: { DROP: ~ }
        network:
          intercept:
        profiles:
          team: null
        """)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertNil(config.idleTimeout)
        XCTAssertEqual(config.build.settings, ["KEEP": "1"])
        XCTAssertEqual(config.network.intercept, [])
        XCTAssertEqual(config.profiles.map(\.name), ["other"])
        XCTAssertEqual(config.files.overlay.removes, ["idleTimeout", "build.settings.DROP", "network.intercept", "profiles.team"])
    }

    // What the team hides stays hidden: the personal file adds to it.
    func testRedactionKeysAddUp() throws {
        let root = try project(shared: sharedYAML + """

        simulator: booted
        network:
          redact:
            keys: [x-team-secret]
            sensitiveOptions: [pkg.sensitive]
        """, local: """
        network:
          redact:
            keys: [x-mine, x-team-secret]
        """)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.network.redact.keys, ["x-team-secret", "x-mine"])
        XCTAssertEqual(config.network.redact.sensitiveOptions, ["pkg.sensitive"])
        XCTAssertEqual(config.files.overlay.adds, ["network.redact.keys"])

        try write("network:\n  redact:\n    keys: null\n", to: simtool(root).appendingPathComponent("config.local.yml"))
        XCTAssertEqual(try ProjectConfigLoader.load(startDirectory: root).network.redact.keys, [], "only null drops them")
    }

    // `workspace` and `project` are one choice: the personal file names the
    // other one without having to null the shared one.
    func testWorkspaceAndProjectAreOneChoice() throws {
        let root = try project(shared: "simulator: booted\n" + sharedYAML, local: "build:\n  project: App.xcodeproj\n")
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertNil(config.build.workspace)
        XCTAssertEqual(config.build.project, root.appendingPathComponent("App.xcodeproj").standardizedFileURL.path)
        XCTAssertEqual(config.build.scheme, "App")
        XCTAssertEqual(config.files.overlay.overrides, ["build.project"])
    }

    func testTheOverlaySaysWhatThePersonalFileDoes() throws {
        let root = try project(shared: sharedYAML + """

        simulator: booted
        idleTimeout: 15m
        server: { port: 3200 }
        """, local: """
        simulator: booted
        bundleId: com.example.MyApp
        server: { port: 3301 }
        idleTimeout: null
        deeplinks: [{ name: Mine, url: "myapp://mine" }]
        """)
        let files = try ProjectConfigLoader.load(startDirectory: root).files
        XCTAssertEqual(files.overlay.overrides, ["server.port"])
        XCTAssertEqual(files.overlay.removes, ["idleTimeout"])
        XCTAssertEqual(files.overlay.adds, ["deeplinks"])
        XCTAssertEqual(files.overlay.repeats, ["simulator", "bundleId"])
        XCTAssertFalse(files.overlay.repeatsEverything)
        let hint = try XCTUnwrap(files.repeatsHint)
        XCTAssertTrue(hint.contains("simulator, bundleId") && hint.contains("can go"), hint)
    }

    func testAPersonalFileThatRepeatsTheSharedOneSaysSo() throws {
        let yaml = "simulator: booted\n" + sharedYAML + "\nserver: { port: 3200 }\n"
        let root = try project(shared: yaml, local: "# mine\n" + yaml)
        let files = try ProjectConfigLoader.load(startDirectory: root).files
        XCTAssertTrue(files.overlay.repeatsEverything)
        XCTAssertTrue(files.hints.contains { $0.contains("repeats config.yml entirely") }, "\(files.hints)")
    }

    func testMergeKeysAndAnchorsMergeAsTheDecoderReadsThem() throws {
        let root = try project(shared: """
        simulator: booted
        bundleId: com.example.MyApp
        base: &base
          workspace: App.xcworkspace
          scheme: App
        build:
          <<: *base
          configuration: Debug
        """, local: "build:\n  configuration: Beta\n")
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.build.scheme, "App")
        XCTAssertEqual(config.build.configuration, "Beta")
    }

    // MARK: - Errors name the file

    func testAnErrorNamesTheFileTheValueIsIn() throws {
        let root = try project(shared: "simulator: booted\n" + sharedYAML, local: "idleTimeout: soon\n")
        assertLoadThrows(root, contains: ["Invalid `idleTimeout`", "config.local.yml"])

        try write("simulator: booted\n" + sharedYAML + "\nnetwork:\n  intercept: [https://api.example.com]\n", to: simtool(root).appendingPathComponent("config.yml"))
        try write("server: { port: 3301 }\n", to: simtool(root).appendingPathComponent("config.local.yml"))
        assertLoadThrows(root, contains: ["`network.intercept` entry", "in config.yml:"], excluding: ["config.local.yml"])

        try write("server:\n  port: lots\n", to: simtool(root).appendingPathComponent("config.local.yml"))
        assertLoadThrows(root, contains: ["config.local.yml", "`server.port`"])

        try write("server: [port\n", to: simtool(root).appendingPathComponent("config.local.yml"))
        assertLoadThrows(root, contains: ["Failed to parse", "config.local.yml"])
    }

    func testARequiredFieldNeitherFileSetsNamesBoth() throws {
        let root = try project(shared: sharedYAML, local: "server: { port: 3301 }\n")
        assertLoadThrows(root, contains: ["Neither config.yml nor config.local.yml sets required field `simulator`", "belongs in config.local.yml"])

        let alone = try project(shared: sharedYAML)
        assertLoadThrows(alone, contains: ["config.yml is missing required field `simulator`", "config.local.yml"])
    }

    // MARK: - --config

    func testAnExplicitConfigReadsItsLocalPairBesideIt() throws {
        let root = try project()
        let directory = root.appendingPathComponent("cfg", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write("simulator: iPhone 16 Pro\n" + sharedYAML, to: directory.appendingPathComponent("custom.yml"))
        try write("simulator: booted\nbuild:\n  derivedDataPath: DD\n", to: directory.appendingPathComponent("custom.local.yml"))

        let config = try ProjectConfigLoader.load(explicitPath: directory.appendingPathComponent("custom.yml").path, startDirectory: try project())
        XCTAssertEqual(config.simulator, "booted")
        XCTAssertEqual(config.build.derivedDataPath, root.appendingPathComponent("DD").standardizedFileURL.path, "both files resolve paths from one root")
        XCTAssertEqual(config.files.local, directory.appendingPathComponent("custom.local.yml").path)
        XCTAssertEqual(config.sourcePath, directory.appendingPathComponent("custom.yml").path)

        // The path a server is handed again (`--config <sourcePath>`) loads the same config.
        XCTAssertEqual(try ProjectConfigLoader.load(explicitPath: config.sourcePath).simulator, "booted")
    }

    func testTheLocalPairOfAPath() {
        func pair(_ path: String) -> String { SimToolDirectory.localConfig(pairedWith: URL(fileURLWithPath: path)).path }
        XCTAssertEqual(pair("/p/.simtool/config.yml"), "/p/.simtool/config.local.yml")
        XCTAssertEqual(pair("/p/foo.yaml"), "/p/foo.local.yaml")
        XCTAssertEqual(pair("/p/simtool"), "/p/simtool.local")
    }

    // MARK: - version

    func testVersionIsOneWhenAbsentAndReadWhenWritten() throws {
        XCTAssertEqual(try ProjectConfigLoader.load(startDirectory: try project(shared: "simulator: booted\n" + sharedYAML)).files.version, 1)
        let written = try project(shared: "version: 1\nsimulator: booted\n" + sharedYAML, local: "version: 1\nserver: { port: 3301 }\n")
        let files = try ProjectConfigLoader.load(startDirectory: written).files
        XCTAssertEqual(files.version, 1)
        XCTAssertFalse(files.overlay.repeats.contains("version"), "`version` may be written in both")
    }

    func testANewerFormatSaysToUpdateSimTool() throws {
        let root = try project(shared: "version: 2\nsimulator: booted\n" + sharedYAML)
        assertLoadThrows(root, contains: ["config.yml is written in config format 2", "reads formats up to 1", "update SimTool"])

        let local = try project(shared: "simulator: booted\n" + sharedYAML, local: "version: 3\n")
        assertLoadThrows(local, contains: ["config.local.yml is written in config format 3"])
    }

    func testAVersionThatIsNotAWholeNumberIsAnError() throws {
        for value in ["one", "1.5", "0", "-1"] {
            assertLoadThrows(try project(shared: "version: \(value)\nsimulator: booted\n" + sharedYAML), contains: ["`version`", "whole number"])
        }
    }

    // Both files describe one config: they say the same format or one says none.
    func testTwoFilesThatDisagreeOnTheVersionAreAnError() throws {
        let shared = ProjectConfigLayers.Layer(url: URL(fileURLWithPath: "/p/.simtool/config.yml"), root: Node.Mapping([]), version: 1)
        let local = ProjectConfigLayers.Layer(url: URL(fileURLWithPath: "/p/.simtool/config.local.yml"), root: Node.Mapping([]), version: 2)
        XCTAssertThrowsError(try ProjectConfigLayers.version(shared: shared, local: local)) { error in
            let message = (error as? SimToolError)?.message ?? ""
            XCTAssertTrue(message.contains("`version: 1`") && message.contains("`version: 2`") && message.contains("must agree"), message)
        }
        let silent = ProjectConfigLayers.Layer(url: local.url, root: Node.Mapping([]), version: nil)
        XCTAssertEqual(try ProjectConfigLayers.version(shared: shared, local: silent), 1)
        XCTAssertEqual(try ProjectConfigLayers.version(shared: nil, local: nil), ProjectConfigFormat.current)
    }

    // MARK: - Templates

    func testTheTemplatesSplitTheProjectFromThisMachine() throws {
        let shared = ProjectConfigTemplate.render(.init(workspace: "App.xcworkspace", scheme: "App"))
        let local = ProjectConfigTemplate.renderLocal()
        XCTAssertTrue(shared.contains("version: 1 "), shared)
        XCTAssertFalse(shared.contains("\nsimulator:"), "the simulator is this machine's: \(shared)")
        XCTAssertTrue(local.contains("\nsimulator: booted"), local)
        XCTAssertTrue(ProjectConfigTemplate.renderLocal(sharedSetsSimulator: true).contains("\n# simulator: booted"))

        let root = try project(shared: shared, local: local)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.simulator, "booted")
        XCTAssertEqual(config.bundleId, "com.example.app")
        XCTAssertEqual(config.files.overlay.adds, ["simulator"])
        XCTAssertTrue(config.files.hints.isEmpty, "\(config.files.hints)")
        XCTAssertTrue(ProjectConfigTemplate.namesSimulator(simtool(root).appendingPathComponent("config.local.yml")))
        XCTAssertFalse(ProjectConfigTemplate.namesSimulator(simtool(root).appendingPathComponent("config.yml")))
    }

    // MARK: - The one-time copy

    func testAnUntrackedConfigYmlInAGitRepoIsCopiedOnce() throws {
        try XCTSkipUnless(gitIsAvailable(), "git not available")
        let original = "simulator: iPhone 16 Pro\n" + sharedYAML + "\n"
        let root = try project(shared: original)
        try git(["init", "-q"], in: root)
        var logged: [String] = []
        let shared = simtool(root).appendingPathComponent("config.yml")
        let local = simtool(root).appendingPathComponent("config.local.yml")

        let note = LocalConfigCopy.copyIfNeeded(shared: shared, local: local, log: { logged.append($0) })
        XCTAssertNotNil(note)
        XCTAssertEqual(logged.count, 1)
        let copy = try String(contentsOf: local, encoding: .utf8)
        XCTAssertTrue(copy.hasPrefix("# Copied from config.yml by SimTool"), copy)
        XCTAssertTrue(copy.hasSuffix(original), "a copy of the file, under a comment")
        XCTAssertEqual(try String(contentsOf: shared, encoding: .utf8), original, "config.yml stays where it was")

        // Loading reads both — the same config as before — and says what happened.
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.simulator, "iPhone 16 Pro")
        XCTAssertEqual(config.files.local, local.path)
        XCTAssertTrue(config.files.hints.contains { $0.hasPrefix("Copied .simtool/config.yml into config.local.yml") }, "\(config.files.hints)")
        XCTAssertTrue(config.files.hints.contains { $0.contains("repeats config.yml entirely") }, "\(config.files.hints)")

        // Once there, it is never written again.
        try write("simulator: booted\n", to: local)
        XCTAssertNil(LocalConfigCopy.copyIfNeeded(shared: shared, local: local, log: { logged.append($0) }))
        XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), "simulator: booted\n")
        XCTAssertEqual(logged.count, 1)
    }

    func testTheLoaderMakesTheCopyItself() throws {
        try XCTSkipUnless(gitIsAvailable(), "git not available")
        let root = try project(shared: "simulator: booted\n" + sharedYAML)
        try git(["init", "-q"], in: root)
        _ = try ProjectConfigLoader.loadIfPresent(startDirectory: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: simtool(root).appendingPathComponent("config.local.yml").path))
    }

    func testATrackedConfigYmlIsAlreadySharedAndNotCopied() throws {
        try XCTSkipUnless(gitIsAvailable(), "git not available")
        let root = try project(shared: "simulator: booted\n" + sharedYAML)
        try git(["init", "-q"], in: root)
        try git(["add", ".simtool/config.yml"], in: root)
        XCTAssertNil(copy(in: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: simtool(root).appendingPathComponent("config.local.yml").path))
    }

    func testAnExistingConfigLocalYmlIsNeverReplaced() throws {
        try XCTSkipUnless(gitIsAvailable(), "git not available")
        let root = try project(shared: "simulator: booted\n" + sharedYAML, local: "server: { port: 3301 }\n")
        try git(["init", "-q"], in: root)
        XCTAssertNil(copy(in: root))
        XCTAssertEqual(try String(contentsOf: simtool(root).appendingPathComponent("config.local.yml"), encoding: .utf8), "server: { port: 3301 }\n")
    }

    func testOutsideAGitRepoNothingIsCopied() throws {
        let root = try project(shared: "simulator: booted\n" + sharedYAML)
        XCTAssertNil(copy(in: root))
        XCTAssertNil(copy(in: root, git: { _ in .unknown }), "no git to ask: no guess")
        XCTAssertFalse(FileManager.default.fileExists(atPath: simtool(root).appendingPathComponent("config.local.yml").path))
    }

    func testAWorktreeCopiesToo() throws {
        try XCTSkipUnless(gitIsAvailable(), "git not available")
        let main = try project()
        try git(["init", "-q"], in: main)
        try git(["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "--no-verify", "--allow-empty", "-m", "init"], in: main)
        let worktree = main.appendingPathComponent("wt", isDirectory: true)
        try git(["worktree", "add", "-q", worktree.path], in: main)
        XCTAssertFalse(try FileManager.default.attributesOfItem(atPath: worktree.appendingPathComponent(".git").path)[.type] as? FileAttributeType == .typeDirectory, "a worktree's .git is a file")
        try FileManager.default.createDirectory(at: simtool(worktree), withIntermediateDirectories: true)
        try write("simulator: booted\n" + sharedYAML, to: simtool(worktree).appendingPathComponent("config.yml"))

        XCTAssertNotNil(copy(in: worktree))
        XCTAssertTrue(FileManager.default.fileExists(atPath: simtool(worktree).appendingPathComponent("config.local.yml").path))
    }

    func testAnArbitraryConfigFileIsNeverCopied() throws {
        try XCTSkipUnless(gitIsAvailable(), "git not available")
        let root = try project()
        try git(["init", "-q"], in: root)
        let file = root.appendingPathComponent("custom.yml")
        try write("simulator: booted\n" + sharedYAML, to: file)
        XCTAssertNil(LocalConfigCopy.copyIfNeeded(shared: file, local: SimToolDirectory.localConfig(pairedWith: file), log: { _ in }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("custom.local.yml").path))
    }

    func testTheCopyAppearsWholeAndNeverOverwrites() throws {
        let root = try project()
        let target = root.appendingPathComponent("config.local.yml")
        XCTAssertTrue(LocalConfigCopy.createExclusively(target, contents: Data("first\n".utf8)))
        XCTAssertFalse(LocalConfigCopy.createExclusively(target, contents: Data("second\n".utf8)), "the second writer finds it and leaves it")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "first\n")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [], "no temporary file is left behind")
    }

    // MARK: - Helpers

    private func copy(in root: URL, git: ((URL) -> LocalConfigCopy.Tracking)? = nil) -> String? {
        let shared = simtool(root).appendingPathComponent("config.yml")
        let local = simtool(root).appendingPathComponent("config.local.yml")
        if let git {
            return LocalConfigCopy.copyIfNeeded(shared: shared, local: local, git: git, log: { _ in })
        }
        return LocalConfigCopy.copyIfNeeded(shared: shared, local: local, log: { _ in })
    }

    private func assertLoadThrows(_ root: URL, contains needles: [String], excluding unwanted: [String] = [], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ProjectConfigLoader.load(startDirectory: root), file: file, line: line) { error in
            let message = (error as? SimToolError)?.message ?? "\(error)"
            for needle in needles {
                XCTAssertTrue(message.contains(needle), "Expected '\(needle)' in: \(message)", file: file, line: line)
            }
            for needle in unwanted {
                XCTAssertFalse(message.contains(needle), "Did not expect '\(needle)' in: \(message)", file: file, line: line)
            }
        }
    }

    /// A project with the two fixtures the configs name, and the given files.
    private func project(shared: String? = nil, local: String? = nil) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectConfigLayersTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for fixture in ["App.xcworkspace", "App.xcodeproj"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(fixture, isDirectory: true), withIntermediateDirectories: true)
        }
        if shared != nil || local != nil {
            try FileManager.default.createDirectory(at: simtool(root), withIntermediateDirectories: true)
        }
        if let shared { try write(shared, to: simtool(root).appendingPathComponent("config.yml")) }
        if let local { try write(local, to: simtool(root).appendingPathComponent("config.local.yml")) }
        return root
    }

    private func simtool(_ root: URL) -> URL {
        root.appendingPathComponent(".simtool", isDirectory: true)
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    private func gitIsAvailable() -> Bool {
        FileManager.default.isExecutableFile(atPath: "/usr/bin/git")
    }

    private func git(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // The throwaway repo knows nothing of the runner's identity or hooks.
        process.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null", "HOME": directory.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
    }
}
