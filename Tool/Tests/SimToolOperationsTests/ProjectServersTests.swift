import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

/// Which running server belongs to a project, and what is said before a
/// tool starts one of its own.
final class ProjectServersTests: XCTestCase {
    // A server that is up but unlabelled — started before this field existed, or
    // outside any project — is still worth mentioning: "no server running" reads
    // as a contradiction next to the `sessions` tool listing one.
    func testTheForeignServerNoteSpeaksUpForAnUnlabelledServer() {
        let note = ProjectServers.foreignServerNote(session(id: "stray", project: nil, at: 100))

        XCTAssertEqual(note, "A SimTool server is running for another checkout — starting one for this project instead.")
    }

    func testTheForeignServerNoteNamesTheProjectWhenItKnowsIt() {
        let note = ProjectServers.foreignServerNote(session(id: "other", project: "/Users/x/Workspace/other", at: 100))

        XCTAssertEqual(note, "A SimTool server is running for another project (/Users/x/Workspace/other) — starting one for this project instead.")
    }

    func testNoForeignServerMeansNoNote() {
        XCTAssertNil(ProjectServers.foreignServerNote(nil))
    }

    // "No SimTool server running" was false whenever one was up for another
    // checkout, which is the common case in a slot pool.
    func testTheAutostartNoteIsAboutThisProject() {
        XCTAssertEqual(
            ServerAutostart.startedNote(url: "http://127.0.0.1:3203"),
            "No SimTool server for this project — started one on http://127.0.0.1:3203"
        )
    }

    func testTheKeptServerNoteSaysHowToStopIt() {
        let note = ServerAutostart.keptNote(url: "http://127.0.0.1:3203", sessionId: "E0D12083-7907-400B-84FF-F9C8A5E658B2")

        XCTAssertTrue(note.contains("http://127.0.0.1:3203"), note)
        XCTAssertTrue(note.contains("`kill` with `sessionId` E0D12083"), note)
    }

    // A server belonging to another checkout drives another simulator and writes
    // its sessions into another project. Reusing it would report a verdict about
    // the wrong app.
    //
    // `isAlive` is forced to `true` throughout this group: these tests assert
    // the project-matching logic only, and must not depend on what process
    // pid 1 (the fixture's stand-in pid) happens to be on the machine running
    // the suite.
    func testAServerFromAnotherProjectIsNotReused() {
        let sessions = [session(id: "other", project: "/Users/x/Workspace/other", at: 200)]

        XCTAssertNil(ProjectServers.reusableSession(from: sessions, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in true }))
    }

    func testTheNewestSessionOfThisProjectIsReused() {
        let sessions = [
            session(id: "newest-elsewhere", project: "/Users/x/Workspace/other", at: 300),
            session(id: "mine-new", project: "/Users/x/Workspace/mine", at: 200),
            session(id: "mine-old", project: "/Users/x/Workspace/mine", at: 100),
        ]

        XCTAssertEqual(
            ProjectServers.reusableSession(from: sessions, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in true })?.sessionId,
            "mine-new"
        )
    }

    // Two runs outside any project share the "no project" context, which is what
    // the behaviour was before sessions recorded a project at all.
    func testOutsideAnyProjectASessionWithoutOneIsReused() {
        let sessions = [session(id: "rootless", project: nil, at: 100)]

        XCTAssertEqual(ProjectServers.reusableSession(from: sessions, projectRoot: nil, isAlive: { _ in true })?.sessionId, "rootless")
        XCTAssertNil(ProjectServers.reusableSession(from: sessions, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in true }))
    }

    // A session file outlives the process that wrote it — SIGKILL, a crash — and
    // that stale file must not be handed back as if the server were still there.
    func testASessionWhoseProcessIsGoneIsNotReused() {
        let sessions = [session(id: "dead", project: "/Users/x/Workspace/mine", at: 200)]

        XCTAssertNil(ProjectServers.reusableSession(from: sessions, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in false }))
    }

    // The "another project's server is running" note must name an actual
    // server: a different, live project — never our own (a dead session of
    // ours reads as "another project" once it stops being reusable) and never
    // a session whose process is already gone.
    func testAnotherProjectsLiveSessionIsWorthNaming() {
        let sessions = [session(id: "other", project: "/Users/x/Workspace/other", at: 200)]

        XCTAssertEqual(
            ProjectServers.foreignRunningSession(from: sessions, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in true })?.projectRoot,
            "/Users/x/Workspace/other"
        )
    }

    // Before finding 1's liveness check, a dead session of our own project fell
    // through to here (reusableSession had already failed to match it) and was
    // reported as "another project" — which it plainly is not.
    func testADeadSessionOfOurOwnProjectIsNotWorthNaming() {
        let sessions = [session(id: "mine-dead", project: "/Users/x/Workspace/mine", at: 200)]

        XCTAssertNil(ProjectServers.foreignRunningSession(from: sessions, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in false }))
    }

    // A dead session of a genuinely different project is just as un-newsworthy:
    // nothing is actually running there either.
    func testADeadSessionOfAnotherProjectIsNotWorthNaming() {
        let sessions = [session(id: "other-dead", project: "/Users/x/Workspace/other", at: 200)]

        XCTAssertNil(ProjectServers.foreignRunningSession(from: sessions, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in false }))
    }

    private func session(id: String, project: String?, at seconds: TimeInterval) -> SessionInfo {
        SessionInfo(
            sessionId: id,
            pid: 1,
            device: SimulatorDevice(udid: "UDID", name: "iPhone", runtime: "iOS 18.2", state: "Booted", isAvailable: true),
            url: "http://127.0.0.1:3200",
            api: "http://127.0.0.1:3200/api/v1",
            startedAt: Date(timeIntervalSince1970: seconds),
            projectRoot: project
        )
    }
}
