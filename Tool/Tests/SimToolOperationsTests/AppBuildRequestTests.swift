import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

/// What a build is asked to build — pure: a config and a request, no xcodebuild.
final class AppBuildRequestTests: XCTestCase {
    private static let yaml = """
    simulator: iPhone 16 Pro
    bundleId: com.example.MyApp
    build:
      workspace: App.xcworkspace
      scheme: App
      settings:
        SWIFT_VERSION: "5"
    """

    private func makeProject(yaml: String = yaml) throws -> (ProjectContext, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AppBuildRequestTests-\(UUID().uuidString)")
        let simtool = root.appendingPathComponent(".simtool")
        try FileManager.default.createDirectory(at: simtool, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("App.xcworkspace"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Other.xcodeproj"), withIntermediateDirectories: true)
        try yaml.write(to: simtool.appendingPathComponent("config.yml"), atomically: true, encoding: .utf8)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        return (ProjectContext(config: config, directory: URL(fileURLWithPath: config.projectRoot)), root)
    }

    func testWithoutAWorkspaceOrProjectItBuildsTheConfiguredApp() throws {
        let (project, root) = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let selection = try AppBuildRequest().selection(project: project)
        XCTAssertEqual(selection.identity.scheme, "App")
        XCTAssertTrue(selection.identity.workspacePath?.hasSuffix("/App.xcworkspace") == true)
        XCTAssertEqual(selection.identity.buildSettings, ["SWIFT_VERSION=5"], "the config's settings apply on their own")
    }

    func testAParameterWinsOverTheConfigsKey() throws {
        let (project, root) = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let selection = try AppBuildRequest(
            scheme: "Other",
            configuration: "Release",
            buildSettings: ["SWIFT_VERSION=6", "FOO=1"],
            buildTimeout: "45m"
        ).selection(project: project)
        XCTAssertEqual(selection.identity.scheme, "Other")
        XCTAssertEqual(selection.identity.configuration, "Release")
        XCTAssertEqual(selection.identity.buildSettings, ["FOO=1", "SWIFT_VERSION=6"])
        XCTAssertEqual(selection.timeoutSeconds, 45 * 60)
    }

    func testARelativePathIsRelativeToTheProject() throws {
        let (project, root) = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let selection = try AppBuildRequest(project: "Other.xcodeproj", scheme: "Other").selection(project: project)
        XCTAssertTrue(selection.identity.projectPath?.hasSuffix("/Other.xcodeproj") == true, selection.identity.projectPath ?? "")
        XCTAssertNil(selection.identity.workspacePath)
        // The config's settings belong to the configured workspace, not to another project.
        XCTAssertNil(selection.identity.buildSettings)
    }

    func testAWorkspaceAndAProjectTogetherAreRefused() throws {
        let (project, root) = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try AppBuildRequest(workspace: "App.xcworkspace", project: "Other.xcodeproj").selection(project: project)) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("`workspace` or `project`"), "\(error)")
        }
    }

    func testWithoutAConfigTheErrorNamesTheParameters() {
        let project = ProjectContext(directory: FileManager.default.temporaryDirectory)
        XCTAssertThrowsError(try AppBuildRequest().selection(project: project)) { error in
            let message = (error as? SimToolError)?.message ?? ""
            XCTAssertTrue(message.contains("`workspace`") && message.contains("`project`"), message)
            XCTAssertFalse(message.contains("--"), message)
        }
    }

    func testABadBuildSettingOrTimeoutIsRefused() throws {
        let (project, root) = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try AppBuildRequest(buildSettings: ["NOEQUALS"]).selection(project: project))
        XCTAssertThrowsError(try AppBuildRequest(buildTimeout: "soon").selection(project: project))
    }

    func testATestBuildIsAlwaysXcodebuild() throws {
        let (project, root) = try makeProject(yaml: Self.yaml + "\n  builder: xcode-mcp\n")
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(try AppBuildRequest().selection(project: project).builder, .xcodeMCP, "a build follows the config")
        XCTAssertEqual(try AppBuildRequest().selection(project: project, test: true).builder, .xcodebuild, "`xcodebuild test` runs the tests whatever build.builder says")
    }
}
