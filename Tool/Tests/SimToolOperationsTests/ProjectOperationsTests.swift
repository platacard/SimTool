import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

final class ProjectOperationsTests: XCTestCase {
    private func makeDirectory(workspace: Bool = false) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ProjectOperationsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if workspace {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Demo.xcworkspace"), withIntermediateDirectories: true)
            let schemes = root.appendingPathComponent("Demo.xcworkspace/xcshareddata/xcschemes")
            try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
            try "".write(to: schemes.appendingPathComponent("Demo.xcscheme"), atomically: true, encoding: .utf8)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func context(_ directory: URL, notes: NoteBox = NoteBox()) -> OperationContext {
        OperationContext(project: ProjectContext(directory: directory), caller: "project_init", note: { notes.append($0) })
    }

    func testInitWritesAConfigAndInstallsNoSkillByDefault() throws {
        let root = try makeDirectory(workspace: true)
        let notes = NoteBox()
        let result = try ProjectOperations.initialize(ProjectInitRequest(), context: context(root, notes: notes))
        XCTAssertTrue(result.created)
        XCTAssertEqual(result.workspace, "Demo.xcworkspace")
        XCTAssertEqual(result.scheme, "Demo")
        XCTAssertEqual(result.skills, [], "a skill is installed only when the call says so")
        let config = root.appendingPathComponent(".simtool/config.yml")
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".simtool/.gitignore").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".claude").path))
        XCTAssertTrue(notes.lines.contains { $0.contains("bundleId") }, "says what is left to fill in")
        XCTAssertFalse(notes.lines.contains { $0.contains("build.scheme") }, "the scheme was detected")
    }

    func testInitWritesTheSharedConfigAndThePersonalOneBesideIt() throws {
        let root = try makeDirectory(workspace: true)
        let notes = NoteBox()
        let result = try ProjectOperations.initialize(ProjectInitRequest(), context: context(root, notes: notes))
        XCTAssertTrue(result.created)
        XCTAssertTrue(result.localCreated)
        let shared = try String(contentsOf: root.appendingPathComponent(".simtool/config.yml"), encoding: .utf8)
        let local = try String(contentsOf: root.appendingPathComponent(".simtool/config.local.yml"), encoding: .utf8)
        XCTAssertTrue(shared.contains("\nversion: 1"), shared)
        XCTAssertFalse(shared.contains("\nsimulator:"), "nothing of this machine goes into the shared file")
        XCTAssertTrue(local.contains("\nsimulator: booted"), local)
        XCTAssertTrue(notes.lines.contains { $0.contains("Commit .simtool/config.yml") }, "\(notes.lines)")
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.simulator, "booted")
        XCTAssertEqual(config.build.scheme, "Demo")
    }

    // A project that commits its config.yml: init writes this checkout's
    // personal file and leaves the project's alone — no `force` needed.
    func testInitBesideACommittedConfigWritesOnlyThePersonalOne() throws {
        let root = try makeDirectory()
        let simtool = root.appendingPathComponent(".simtool")
        try FileManager.default.createDirectory(at: simtool, withIntermediateDirectories: true)
        let shared = "simulator: iPhone 16 Pro\nbundleId: com.example.team\n"
        try shared.write(to: simtool.appendingPathComponent("config.yml"), atomically: true, encoding: .utf8)
        try SimToolDirectory.legacyGitignoreContents.write(to: simtool.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)

        let notes = NoteBox()
        let result = try ProjectOperations.initialize(ProjectInitRequest(), context: context(root, notes: notes))
        XCTAssertFalse(result.created)
        XCTAssertTrue(result.localCreated)
        XCTAssertEqual(try String(contentsOf: simtool.appendingPathComponent("config.yml"), encoding: .utf8), shared)
        let local = try String(contentsOf: simtool.appendingPathComponent("config.local.yml"), encoding: .utf8)
        XCTAssertTrue(local.contains("\n# simulator: booted"), "the project's simulator is not replaced: \(local)")
        XCTAssertTrue(notes.lines.contains { $0.contains("config.local.yml for this machine") }, "\(notes.lines)")
        XCTAssertTrue(notes.lines.contains { $0.contains("older SimTool") && $0.contains("!/config.yml") }, "the old `*` is named: \(notes.lines)")
    }

    func testInitAnswersWithTheOldKeys() throws {
        let root = try makeDirectory()
        let result = try ProjectOperations.initialize(ProjectInitRequest(), context: context(root))
        let data = try JSON.compactEncoder.encode(result)
        let keys = Set(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys)
        XCTAssertTrue(keys.isSuperset(of: ["configPath", "created", "skills", "localConfigPath", "localCreated"]), "\(keys)")
    }

    func testAnExistingConfigIsKeptUnlessForced() throws {
        let root = try makeDirectory()
        _ = try ProjectOperations.initialize(ProjectInitRequest(), context: context(root))
        let config = root.appendingPathComponent(".simtool/config.yml")
        try "bundleId: mine\n".write(to: config, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try ProjectOperations.initialize(ProjectInitRequest(), context: context(root))) { error in
            let message = (error as? SimToolError)?.message ?? ""
            XCTAssertTrue(message.contains("`force`") && message.contains("`skill`"), message)
            XCTAssertFalse(message.contains("--"), message)
        }
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "bundleId: mine\n")

        let forced = try ProjectOperations.initialize(ProjectInitRequest(force: true), context: context(root))
        XCTAssertFalse(forced.created, "it existed")
        XCTAssertNotEqual(try String(contentsOf: config, encoding: .utf8), "bundleId: mine\n")
    }

    func testASkillCanBeInstalledAloneAlongsideAnExistingConfig() throws {
        let root = try makeDirectory()
        _ = try ProjectOperations.initialize(ProjectInitRequest(), context: context(root))
        let config = root.appendingPathComponent(".simtool/config.yml")
        try "bundleId: mine\n".write(to: config, atomically: true, encoding: .utf8)

        let result = try ProjectOperations.initialize(ProjectInitRequest(skill: .local, skillAgent: .both), context: context(root))
        XCTAssertFalse(result.created)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "bundleId: mine\n", "the config is left alone")
        XCTAssertEqual(Set(result.skills.map(\.agent)), ["claude", "codex"])
        XCTAssertTrue(result.skills.allSatisfy { $0.scope == "local" && $0.outcome == .created })
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".claude/skills").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".codex/skills").path))
    }

    func testTheSkillAgentChoicesNameTheirLayouts() {
        XCTAssertEqual(SkillAgentChoice.claude.agents, [.claude])
        XCTAssertEqual(SkillAgentChoice.codex.agents, [.codex])
        XCTAssertEqual(SkillAgentChoice.both.agents, [.claude, .codex])
    }
}

private final class NoteBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.withLock { storage.append(line) } }
    var lines: [String] { lock.withLock { storage } }
}
