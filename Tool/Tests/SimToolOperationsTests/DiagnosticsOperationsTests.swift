import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

/// `doctor`'s rows, and how `kill` picks what to stop.
final class DiagnosticsOperationsTests: XCTestCase {
    private func at(_ path: String, _ source: AxeClient.Location.Source) -> AxeClient.Location {
        AxeClient.Location(url: URL(fileURLWithPath: path), source: source)
    }

    func testSimToolsOwnAXeIsNamedAsSuch() {
        let check = DiagnosticsOperations.axeCheck(at("/opt/homebrew/Cellar/simtool/1.3.0/libexec/axe/axe", .bundled), version: AxeVersion("2.2.0-simtool.1"))
        XCTAssertTrue(check.available)
        XCTAssertNil(check.status)
        XCTAssertEqual(check.detail, "AXe 2.2.0 at /opt/homebrew/Cellar/simtool/1.3.0/libexec/axe/axe (SimTool's own)")
    }

    func testAXeTwoInPathIsAvailable() {
        let check = DiagnosticsOperations.axeCheck(at("/opt/homebrew/bin/axe", .path), version: AxeVersion("v2.2.0"))
        XCTAssertTrue(check.available)
        XCTAssertEqual(check.detail, "AXe 2.2.0 at /opt/homebrew/bin/axe (PATH)")
        XCTAssertEqual(DiagnosticsOperations.axeCheck(at("/tmp/axe", .environment), version: AxeVersion("v2.2.0")).detail, "AXe 2.2.0 at /tmp/axe (SIMTOOL_AXE)")
    }

    func testAXeOneIsOutdatedWithTheUpgrade() {
        let check = DiagnosticsOperations.axeCheck(at("/opt/homebrew/bin/axe", .path), version: AxeVersion("1.8.0"))
        XCTAssertFalse(check.available)
        XCTAssertEqual(check.status, "outdated")
        XCTAssertTrue(check.detail.contains("brew upgrade axe"))
    }

    func testNoAXeSaysWhereToGetIt() {
        let check = DiagnosticsOperations.axeCheck(nil, version: nil)
        XCTAssertFalse(check.available)
        XCTAssertTrue(check.detail.contains("Scripts/build-axe.sh"))
        XCTAssertTrue(check.detail.contains("brew install axe"))
    }

    func testThePairedDevicesAreOneLine() {
        let device = SimulatorDevice(udid: "00008150-000A1B2C3D4E5F60", name: "Test iPhone", runtime: "iOS 27.2", state: "Connected", isAvailable: true, kind: .physical, model: "iPhone Air")
        let check = DiagnosticsOperations.physicalDevicesCheck([device])
        XCTAssertEqual(check.status, "1 paired")
        XCTAssertTrue(check.detail.hasPrefix("Test iPhone (iPhone Air, Connected)."))
        XCTAssertTrue(check.detail.contains("doctor with `device`"), "the device check is named by its parameter, not a command")
        XCTAssertEqual(DiagnosticsOperations.physicalDevicesCheck([]).status, "none")
    }

    // MARK: - the network logger

    private func ack(_ version: String?, reported: Bool = true) -> MockAcknowledgementPayload {
        MockAcknowledgementPayload(generation: 0, logger: reported ? NetworkLoggerReportPayload(version: version, reportedAt: Date()) : nil)
    }

    func testAMismatchIsAFailedCheckThatNamesBothReleases() {
        let check = DiagnosticsOperations.networkLoggerCheck(.server(ack("0.10.0")), simtool: "1.0.0")
        XCTAssertFalse(check.available)
        XCTAssertEqual(check.status, "mismatch")
        XCTAssertTrue(check.detail.contains("0.10"), check.detail)
        XCTAssertTrue(check.detail.contains("1.0"), check.detail)
    }

    func testOneReleaseMatches() {
        let check = DiagnosticsOperations.networkLoggerCheck(.server(ack("1.0.2")), simtool: "1.0.0")
        XCTAssertTrue(check.available)
        XCTAssertEqual(check.status, "matches")
        XCTAssertEqual(check.detail, "SimToolNetworkLogger 1.0.2, SimTool is 1.0.0.")
    }

    func testALoggerFromBeforeVersionReportsIsAMismatchForA1Release() {
        let check = DiagnosticsOperations.networkLoggerCheck(.server(ack(nil)), simtool: "1.0.0")
        XCTAssertFalse(check.available)
        XCTAssertTrue(check.detail.contains("older than 1.0"), check.detail)
    }

    // Without a word from the app there is nothing to compare, and nothing is missing.
    func testNoServerOrNoAppIsNotAFailure() {
        let none = DiagnosticsOperations.networkLoggerCheck(.noServer, simtool: "1.0.0")
        XCTAssertTrue(none.available)
        XCTAssertEqual(none.status, "not checked")
        let silent = DiagnosticsOperations.networkLoggerCheck(.server(ack(nil, reported: false)), simtool: "1.0.0")
        XCTAssertTrue(silent.available)
        XCTAssertEqual(silent.status, "not heard")
        // In proxy mode the logger is off on purpose: no "not heard" to puzzle over.
        let proxied = DiagnosticsOperations.networkLoggerCheck(.server(ack(nil, reported: false)), simtool: "1.0.0", proxyMode: true)
        XCTAssertTrue(proxied.available)
        XCTAssertEqual(proxied.status, "off")
        XCTAssertEqual(DiagnosticsOperations.networkLoggerCheck(.server(ack("1.0.0")), simtool: "1.0.0", proxyMode: true).status, "matches", "a logger that reports anyway is still compared")
    }

    func testTheDoctorReportKeepsItsShape() throws {
        let data = try JSON.compactEncoder.encode(DoctorReport(checks: [ToolCheck(name: "simctl", available: true, detail: "/usr/bin/simctl")]))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["checks"])
        let check = try XCTUnwrap((object["checks"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(check.keys), ["name", "available", "detail"], "no status key unless there is one")
    }

    func testADeviceNobodyKnowsIsANotCheckedRowNotAFailureOfTheCall() async {
        let check = await DiagnosticsOperations.deviceReadiness("NOT-A-DEVICE-\(UUID().uuidString)")
        XCTAssertFalse(check.available)
        XCTAssertTrue(check.name.hasPrefix("device "))
        XCTAssertNotNil(check.status)
    }

    func testABlankDeviceIsNoDevice() {
        XCTAssertNil(DoctorRequest(device: "  ").device)
        XCTAssertEqual(DoctorRequest(device: " 0000-ABC ").device, "0000-ABC")
    }

    // MARK: - kill

    func testAUniquePrefixIdentifiesASession() throws {
        let sessions = [session(id: "E0D12083-7907-400B-84FF-F9C8A5E658B2"), session(id: "39C77E79-DFC0-416F-AEB3-3970630B8599")]
        XCTAssertEqual(try DiagnosticsOperations.select(id: "E0D12083-7907", among: sessions).sessionId, "E0D12083-7907-400B-84FF-F9C8A5E658B2")
    }

    func testAnExactIdStillWins() throws {
        XCTAssertEqual(try DiagnosticsOperations.select(id: "abc", among: [session(id: "abc"), session(id: "abcdef")]).sessionId, "abc")
    }

    // Killing the wrong server is worse than not killing one, so an ambiguous
    // prefix has to name the candidates rather than pick.
    func testAnAmbiguousPrefixRefusesAndNamesTheCandidates() {
        XCTAssertThrowsError(try DiagnosticsOperations.select(id: "abc", among: [session(id: "abc-1"), session(id: "abc-2")])) { error in
            let message = (error as? SimToolError)?.message ?? "\(error)"
            XCTAssertTrue(message.contains("abc-1"), message)
            XCTAssertTrue(message.contains("abc-2"), message)
        }
    }

    func testAPrefixMatchingNothingSaysSo() {
        XCTAssertThrowsError(try DiagnosticsOperations.select(id: "nope", among: [session(id: "abc")])) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("nope"))
        }
    }

    func testAKillNamesOrphansAProcessOrASession() throws {
        XCTAssertEqual(try KillRequest(sessionId: nil, orphans: true).plan, .orphans)
        XCTAssertThrowsError(try KillRequest(sessionId: "123", orphans: true))
        XCTAssertEqual(try KillRequest(sessionId: "4242", orphans: false).plan, .pid(4242))
        XCTAssertEqual(try KillRequest(sessionId: "E0D12083", orphans: false).plan, .session("E0D12083"), "letters make an id, not a PID")
        XCTAssertEqual(try KillRequest(sessionId: "1234567", orphans: false).plan, .session("1234567"), "seven digits is no PID")
        XCTAssertEqual(try KillRequest(sessionId: nil, orphans: false).plan, .session(nil))
    }

    func testThisSessionsOwnProcessIsNotStoppedFromHere() async {
        let own = ProcessInfo.processInfo.processIdentifier
        let record = ProcessRecord(pid: own, ppid: 1, executable: "/opt/homebrew/bin/simtool", arguments: ["simtool", "serve", "--port", "3200"], startedAt: Date())
        let list = SimToolProcessDiscovery.list(records: [record], sessions: [], helpersDirectory: "/x", ownPID: own, home: "/Users/x")
        let control = SimToolProcessControl(list: { list }, ownPID: own)
        do {
            _ = try await DiagnosticsOperations.kill(KillRequest(sessionId: "\(own)", orphans: false), control: control)
            XCTFail("stopped itself")
        } catch {
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("itself"), "\(error)")
        }
    }

    private func session(id: String) -> SessionInfo {
        SessionInfo(
            sessionId: id,
            pid: 1,
            device: SimulatorDevice(udid: "UDID", name: "iPhone", runtime: "iOS 18.2", state: "Booted", isAvailable: true),
            url: "http://127.0.0.1:3200",
            api: "http://127.0.0.1:3200/api/v1",
            startedAt: Date(timeIntervalSince1970: 100),
            projectRoot: "/Users/x/Workspace/mine"
        )
    }

    func testDoctorSaysWhichConfigFilesWereRead() {
        let directory = FileManager.default.temporaryDirectory
        let none = DiagnosticsOperations.projectConfigCheck(ProjectContext(directory: directory))
        XCTAssertEqual(none.status, "none")

        let broken = DiagnosticsOperations.projectConfigCheck(ProjectContext(configError: "Invalid `idleTimeout` 'soon' in config.local.yml", directory: directory))
        XCTAssertFalse(broken.available)
        XCTAssertEqual(broken.status, "error")
        XCTAssertTrue(broken.detail.contains("config.local.yml"))

        var config = ProjectConfig(simulator: "booted", bundleId: "com.example.App", build: ProjectConfig.Build(scheme: "App"))
        config.files = ProjectConfigFiles(
            shared: "/p/.simtool/config.yml",
            local: "/p/.simtool/config.local.yml",
            overlay: .init(overrides: ["server.port"], removes: ["idleTimeout"], repeats: ["bundleId"])
        )
        let loaded = DiagnosticsOperations.projectConfigCheck(ProjectContext(config: config, directory: directory))
        XCTAssertTrue(loaded.available)
        XCTAssertEqual(loaded.status, "loaded")
        for part in ["config.yml + config.local.yml (format 1)", "overrides server.port", "removes idleTimeout", "repeats config.yml in bundleId"] {
            XCTAssertTrue(loaded.detail.contains(part), "'\(part)' in: \(loaded.detail)")
        }
    }
}
