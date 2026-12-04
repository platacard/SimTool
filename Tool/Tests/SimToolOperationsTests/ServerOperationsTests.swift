import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

final class ServerOperationsTests: XCTestCase {
    private func session(url: String = "http://127.0.0.1:3297") -> SessionInfo {
        SessionInfo(
            sessionId: "s1",
            pid: 1,
            device: SimulatorDevice(udid: "AAAA", name: "iPhone", runtime: "", state: "Booted", isAvailable: true),
            url: url,
            api: url + "/api/v1",
            startedAt: Date()
        )
    }

    func testStartingWhileTheProjectsServerRunsReusesIt() async throws {
        let project = ProjectContext(directory: FileManager.default.temporaryDirectory, server: session())
        let result = try await ServerOperations.start(app: nil, asleep: false, context: OperationContext(project: project, caller: "server_start"))
        XCTAssertFalse(result.started)
        XCTAssertEqual(result.session.sessionId, "s1")
        XCTAssertEqual(result.notes, ["This project's server is already running."])
    }

    func testStoppingWithoutAServerSaysSo() async {
        let context = OperationContext(project: ProjectContext(directory: FileManager.default.temporaryDirectory), caller: "server_stop")
        do {
            _ = try await ServerOperations.stop(context: context)
            XCTFail("nothing to stop")
        } catch {
            XCTAssertEqual((error as? SimToolError)?.message, "No SimTool server is running for this project.")
        }
    }

    func testTheStartedAnswerEncodesTheSessionWithoutTheNotes() throws {
        let result = ServerStartResult(started: true, session: session(), notes: ["a note"])
        let object = try JSONDecoder().decode(JSONValue.self, from: JSON.compactEncoder.encode(result)).objectValue
        XCTAssertEqual(object?["started"], .bool(true))
        XCTAssertEqual(object?["session"]?.objectValue?["url"], .string("http://127.0.0.1:3297"))
        XCTAssertNil(object?["notes"])
    }
}
