import Foundation
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

/// What the project fills in — pure request-building, no simulator.
final class MCPProjectInjectionTests: XCTestCase {
    private func session(url: String) -> SessionInfo {
        SessionInfo(
            sessionId: "s1",
            pid: 1,
            device: SimulatorDevice(udid: "AAAA", name: "iPhone", runtime: "", state: "Booted", isAvailable: true),
            url: url,
            api: url + "/api/v1",
            startedAt: Date()
        )
    }

    private func project(server: SessionInfo? = nil, withConfig: Bool = true) -> ProjectContext {
        let config = withConfig ? ProjectConfig(simulator: "iPhone 16 Pro", bundleId: "com.example.App", build: ProjectConfig.Build(scheme: "App")) : nil
        return ProjectContext(config: config, directory: FileManager.default.temporaryDirectory, server: server)
    }

    private func arguments(_ values: [String: JSONValue]) -> MCPArguments {
        MCPArguments(tool: "t", values: values)
    }

    func testTheProjectsServerIsTheDefault() throws {
        let served = project(server: session(url: "http://127.0.0.1:3297"))
        let target = try ServerTarget.resolve(arguments([:]), project: served, required: true)
        XCTAssertEqual(target.url?.absoluteString, "http://127.0.0.1:3297")
        XCTAssertFalse(target.explicit)
    }

    func testAServerNamedInTheCallWins() throws {
        let served = project(server: session(url: "http://127.0.0.1:3297"))
        XCTAssertEqual(try ServerTarget.resolve(arguments(["server": "http://127.0.0.1:3400"]), project: served, required: true).url?.absoluteString, "http://127.0.0.1:3400")
        XCTAssertEqual(try ServerTarget.resolve(arguments(["port": 3401]), project: served, required: true).url?.absoluteString, "http://127.0.0.1:3401")
        XCTAssertEqual(try ServerTarget.resolve(arguments(["host": "10.0.0.2", "port": 3402]), project: served, required: false).url?.absoluteString, "http://10.0.0.2:3402")
    }

    func testWithoutAServerARequiredToolSaysHowToStartOne() {
        XCTAssertThrowsError(try ServerTarget.resolve(arguments([:]), project: project(), required: true)) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("server_start"))
        }
    }

    func testWithoutAServerAnOptionalToolReadsTheAppsOwnContainer() throws {
        XCTAssertNil(try ServerTarget.resolve(arguments([:]), project: project(), required: false).url)
    }

    func testWithoutAConfigARequiredToolTriesTheDefaultPort() throws {
        XCTAssertEqual(try ServerTarget.resolve(arguments([:]), project: project(withConfig: false), required: true).url?.absoluteString, "http://127.0.0.1:3200")
    }

    func testLogsFollowReadsTheProjectsAppUnlessToldOtherwise() throws {
        let tool = try XCTUnwrap(LogTools.all.first { $0.name == "logs_follow" })
        func request(_ given: [String: JSONValue]) throws -> LogTools.FollowRequest {
            LogTools.FollowRequest(arguments: try MCPArguments(given, for: tool), project: project())
        }
        XCTAssertEqual(try request([:]).app, "com.example.App")
        XCTAssertEqual(try request([:]).limit, 200)
        XCTAssertNil(try request(["app": ""]).app, "\"\" is every process")
        XCTAssertEqual(try request(["app": "com.example.Other", "since": 7, "stdout": true, "waitSeconds": 3]).since, 7)
        XCTAssertTrue(try request(["stdout": true]).captureStdout)
    }

    func testProjectStatusSaysWhatIsThere() {
        let served = project(server: session(url: "http://127.0.0.1:3297"))
        let status = ProjectTools.status(project: served, simulator: nil, jobs: [MCPJobSummary(id: "job-1", tool: "app_build", running: true, elapsedSeconds: 12)])
        XCTAssertEqual(status["config"]?.objectValue?["bundleId"], .string("com.example.App"))
        XCTAssertEqual(status["server"]?.objectValue?["url"], .string("http://127.0.0.1:3297"))
        XCTAssertEqual(status["jobs"]?.arrayValue?.first?.objectValue?["tool"], .string("app_build"))

        XCTAssertEqual(status["config"]?.objectValue?["version"], .number(1))
        XCTAssertNil(status["config"]?.objectValue?["local"], "one file: nothing over it")

        var layered = ProjectConfig(simulator: "booted", bundleId: "com.example.App", build: ProjectConfig.Build(scheme: "App"))
        layered.files = ProjectConfigFiles(
            shared: "/p/.simtool/config.yml",
            local: "/p/.simtool/config.local.yml",
            overlay: .init(overrides: ["server.port"], adds: ["simulator"], repeats: ["bundleId"])
        )
        let two = ProjectTools.status(project: ProjectContext(config: layered, directory: FileManager.default.temporaryDirectory), simulator: nil, jobs: [])
        let config = two["config"]?.objectValue
        XCTAssertEqual(config?["files"]?.objectValue?["local"], .string("/p/.simtool/config.local.yml"))
        XCTAssertEqual(config?["local"]?.objectValue?["overrides"], .array([.string("server.port")]))
        XCTAssertEqual(config?["local"]?.objectValue?["repeats"], .array([.string("bundleId")]))
        XCTAssertTrue(config?["notes"]?.arrayValue?.first?.stringValue?.contains("bundleId") == true, "\(String(describing: config?["notes"]))")

        let bare = ProjectTools.status(project: project(withConfig: false), simulator: nil, jobs: [])
        XCTAssertEqual(bare["config"], .null)
        XCTAssertEqual(bare["server"], .null)
        XCTAssertTrue(bare["note"]?.stringValue?.contains("`device`") == true)
    }
}
