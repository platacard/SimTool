import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

final class ProjectContextTests: XCTestCase {
    private func makeProject(config: String? = nil, tests: [String] = []) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ProjectContextTests-\(UUID().uuidString)")
        let simtool = root.appendingPathComponent(".simtool")
        try FileManager.default.createDirectory(at: simtool, withIntermediateDirectories: true)
        if let config { try config.write(to: simtool.appendingPathComponent("config.yml"), atomically: true, encoding: .utf8) }
        for test in tests {
            let file = simtool.appendingPathComponent("tests").appendingPathComponent(test)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "name: t\nsteps: []\n".write(to: file, atomically: true, encoding: .utf8)
        }
        return root
    }

    private static let yaml = """
    simulator: iPhone 16 Pro
    bundleId: com.example.MyApp
    """

    func testACallsPathIsTheCallsDirectorysAndAnAbsoluteOneStays() {
        let directory = URL(fileURLWithPath: "/work/project", isDirectory: true)
        XCTAssertEqual(ProjectContext.path("DerivedData/../Build/Example.app", in: directory), "/work/project/Build/Example.app")
        XCTAssertEqual(ProjectContext.path("/builds/Example.app", in: directory), "/builds/Example.app")
        XCTAssertEqual(ProjectContext.path("~/Example.app", in: directory), NSString(string: "~/Example.app").expandingTildeInPath)
        XCTAssertNil(ProjectContext.path(nil, in: directory))
        XCTAssertNil(ProjectContext.path(" ", in: directory))
    }

    func testALoadedProjectHasItsConfigRootAndTests() throws {
        let root = try makeProject(config: Self.yaml, tests: ["login.yml", "flows/checkout.yaml", "notes.txt"])
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("Sources/Deep")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        let project = ProjectContext.load(explicitConfig: nil, directory: nested)
        XCTAssertEqual(project.config?.bundleId, "com.example.MyApp")
        XCTAssertNil(project.configError)
        XCTAssertEqual(project.directory.resolvingSymlinksInPath().path, root.resolvingSymlinksInPath().path, "relative paths resolve at the project's root")
        XCTAssertEqual(project.tests, [".simtool/tests/flows/checkout.yaml", ".simtool/tests/login.yml"])
        XCTAssertEqual(project.simtoolDirectory.resolvingSymlinksInPath().path, root.appendingPathComponent(".simtool").resolvingSymlinksInPath().path)
    }

    func testABrokenConfigIsSaidNotThrown() throws {
        let root = try makeProject(config: "simulator: [oops\n")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = ProjectContext.load(explicitConfig: nil, directory: root)
        XCTAssertNil(project.config)
        XCTAssertNotNil(project.configError)
    }

    func testWithoutAConfigTheDirectoryIsTheOneGiven() throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("ProjectContextTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        let project = ProjectContext.load(explicitConfig: nil, directory: empty)
        XCTAssertNil(project.config)
        XCTAssertNil(project.server, "a project without a config has no server of its own")
        XCTAssertEqual(project.directory, empty)
        XCTAssertEqual(project.tests, [])
    }

    func testAnExplicitConfigIsKept() throws {
        let root = try makeProject(config: Self.yaml)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent(".simtool/config.yml").path
        let project = ProjectContext.load(explicitConfig: path, directory: FileManager.default.temporaryDirectory)
        XCTAssertEqual(project.explicitConfigPath, path)
        XCTAssertEqual(project.config?.simulator, "iPhone 16 Pro")
        XCTAssertEqual(project.directory.resolvingSymlinksInPath().path, root.resolvingSymlinksInPath().path)
    }
}
