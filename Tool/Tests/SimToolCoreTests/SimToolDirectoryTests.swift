import Foundation
import XCTest
@testable import SimToolCore

final class SimToolDirectoryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("simtool-dir-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testLocateFindsExistingDirectoryUpTheTree() throws {
        let simtool = root.appendingPathComponent(".simtool", isDirectory: true)
        try FileManager.default.createDirectory(at: simtool, withIntermediateDirectories: true)
        let nested = root.appendingPathComponent("a/b/c", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        XCTAssertEqual(SimToolDirectory.locate(startDirectory: nested)?.path, simtool.standardizedFileURL.path)
    }

    func testLocateReturnsNilWhenAbsent() throws {
        XCTAssertNil(SimToolDirectory.locate(startDirectory: root))
    }

    func testLocateIgnoresAFileNamedDotSimtool() throws {
        // A stray *file* named .simtool must not be mistaken for the directory.
        try Data().write(to: root.appendingPathComponent(".simtool"))
        XCTAssertNil(SimToolDirectory.locate(startDirectory: root))
    }

    func testResolveFallsBackToStartDirectory() throws {
        let resolved = SimToolDirectory.resolve(startDirectory: root)
        XCTAssertEqual(resolved.path, root.standardizedFileURL.appendingPathComponent(".simtool").path)
        // Fallback must not create anything on disk.
        XCTAssertFalse(FileManager.default.fileExists(atPath: resolved.path))
    }

    func testEnsureCreatesDirectoryAndGitignore() throws {
        let simtool = root.appendingPathComponent(".simtool", isDirectory: true)
        try SimToolDirectory.ensure(simtool)

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: simtool.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        let gitignore = simtool.appendingPathComponent(".gitignore")
        XCTAssertEqual(try String(contentsOf: gitignore, encoding: .utf8), SimToolDirectory.gitignoreContents)
    }

    // What git makes of the new folder's .gitignore: the shared config and
    // the .gitignore itself can be committed, nothing else in the folder can.
    func testTheGitignoreLetsOnlyTheSharedConfigIntoGit() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/git"), "git not available")
        let simtool = root.appendingPathComponent(".simtool", isDirectory: true)
        try SimToolDirectory.ensure(simtool)
        XCTAssertEqual(git(["init", "-q"]), 0)
        func ignored(_ path: String) -> Bool { git(["check-ignore", "-q", "--no-index", path]) == 0 }
        XCTAssertFalse(ignored(".simtool/config.yml"))
        XCTAssertFalse(ignored(".simtool/.gitignore"))
        for path in [".simtool/config.local.yml", ".simtool/build/input-hashes.tsv", ".simtool/test-sessions/s1/report.json",
                     ".simtool/launch-history/A.json", ".simtool/tests/smoke.yml", ".simtool/tests/config.yml"] {
            XCTAssertTrue(ignored(path), path)
        }
        XCTAssertFalse(SimToolDirectory.hasLegacyGitignore(simtool))
        try Data(SimToolDirectory.legacyGitignoreContents.utf8).write(to: simtool.appendingPathComponent(".gitignore"))
        XCTAssertTrue(SimToolDirectory.hasLegacyGitignore(simtool))
    }

    private func git(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null", "HOME": root.path]
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    func testEnsureKeepsExistingGitignore() throws {
        let simtool = root.appendingPathComponent(".simtool", isDirectory: true)
        try FileManager.default.createDirectory(at: simtool, withIntermediateDirectories: true)
        let gitignore = simtool.appendingPathComponent(".gitignore")
        try Data("custom\n".utf8).write(to: gitignore)

        try SimToolDirectory.ensure(simtool)
        XCTAssertEqual(try String(contentsOf: gitignore, encoding: .utf8), "custom\n")
    }

    func testEnsureEnclosingCreatesNearestSimtoolAncestor() throws {
        let nested = root.appendingPathComponent(".simtool/build", isDirectory: true)
        try SimToolDirectory.ensureEnclosing(nested)

        let gitignore = root.appendingPathComponent(".simtool/.gitignore")
        XCTAssertEqual(try String(contentsOf: gitignore, encoding: .utf8), SimToolDirectory.gitignoreContents)
    }

    func testEnsureEnclosingIsNoOpOutsideSimtool() throws {
        let plain = root.appendingPathComponent("artifacts", isDirectory: true)
        try SimToolDirectory.ensureEnclosing(plain)
        // Nothing is created: no .gitignore anywhere, no directory.
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".gitignore").path))
    }

    func testWellKnownSubdirectories() {
        let simtool = URL(fileURLWithPath: "/proj/.simtool", isDirectory: true)
        XCTAssertEqual(SimToolDirectory.buildMetadataDirectory(in: simtool).path, "/proj/.simtool/build")
        XCTAssertEqual(SimToolDirectory.testSessionsDirectory(in: simtool).path, "/proj/.simtool/test-sessions")
    }
}
