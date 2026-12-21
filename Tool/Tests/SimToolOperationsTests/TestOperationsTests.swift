import Foundation
import XCTest
@testable import SimToolOperations
import SimToolClient
import SimToolCore

/// The test run's logic that needs no simulator: what is refused before one is
/// touched, how runs add up, which server `test_list` reads.
final class TestOperationsTests: XCTestCase {
    private func step() -> TestStep {
        TestStep(action: .waitFor(TestTarget(kind: .id, query: "Main"), timeout: nil))
    }

    private func session(id: String, project: String?, at seconds: TimeInterval) -> SessionInfo {
        SessionInfo(
            sessionId: id,
            pid: 1,
            device: SimulatorDevice(udid: "AAAA", name: "iPhone", runtime: "", state: "Booted", isAvailable: true),
            url: "http://127.0.0.1:3200",
            api: "http://127.0.0.1:3200/api/v1",
            startedAt: Date(timeIntervalSince1970: seconds),
            projectRoot: project
        )
    }

    // MARK: - Preflight

    // The check the receiver of a test file hits first: the file refers to an
    // account it does not define, and nothing on this machine defines it either.
    func testUnresolvedVariablesNameWhatNothingDefines() {
        let test = TestDefinition(
            name: "Tab order",
            launch: TestLaunch(profile: "staging"),
            setup: ["echo ${SEED}"],
            steps: [step()]
        )
        let profiles = [LaunchProfile(name: "staging", arguments: ["-FastLoginPhone", "${ACCOUNT}"])]
        XCTAssertEqual(TestOperations.unresolvedVariables(test: test, profiles: profiles, environment: [:], overrides: [:]), ["ACCOUNT", "SEED"])
    }

    func testTheTestFileTheEnvironmentAndAnOverrideAllSatisfyAReference() {
        var test = TestDefinition(launch: TestLaunch(profile: "staging"), steps: [step()])
        test.variables = ["ACCOUNT": "+34600000000"]
        let profiles = [LaunchProfile(name: "staging", arguments: ["-Phone", "${ACCOUNT}", "-Seed", "${SEED}"])]
        XCTAssertEqual(TestOperations.unresolvedVariables(test: test, profiles: profiles, environment: ["SEED": "7"], overrides: [:]), [])
        XCTAssertEqual(TestOperations.unresolvedVariables(test: test, profiles: profiles, environment: [:], overrides: ["SEED": "7"]), [])
    }

    // An exported empty string is not a value: it logs the run in as nobody.
    func testAnEmptyValueCountsAsUnresolved() {
        let test = TestDefinition(launch: TestLaunch(arguments: ["-Phone", "${ACCOUNT}"]), steps: [step()])
        XCTAssertEqual(TestOperations.unresolvedVariables(test: test, profiles: [], environment: ["ACCOUNT": ""], overrides: [:]), ["ACCOUNT"])
    }

    func testATestNamingAnUndefinedProfileFailsPreflight() {
        let test = TestDefinition(launch: TestLaunch(profile: "staging-typo"), steps: [step()])
        XCTAssertEqual(
            TestOperations.unknownProfile(test: test, profiles: [LaunchProfile(name: "staging-account1")]),
            "Unknown launch profile 'staging-typo'. Available: staging-account1."
        )
        XCTAssertNil(TestOperations.unknownProfile(test: TestDefinition(launch: TestLaunch(profile: "staging-account1"), steps: [step()]), profiles: [LaunchProfile(name: "staging-account1")]))
        // No `launch.profile` at all is not an error — most tests never name one.
        XCTAssertNil(TestOperations.unknownProfile(test: TestDefinition(steps: [step()]), profiles: []))
    }

    // A test that cannot run as written is `inconclusive`: the claim was never
    // tested, so fix the test.
    func testAnUndefinedVariableEndsTheRunAsInconclusive() {
        let test = TestDefinition(launch: TestLaunch(arguments: ["-AutoLogin", "${ACCOUNT}"]), steps: [step()])
        XCTAssertThrowsError(try TestOperations.preflight(test: test, profiles: [], environment: [:], overrides: [:])) {
            guard let failure = $0 as? TestRunPreflightFailure else { return XCTFail("wrong error type: \($0)") }
            XCTAssertEqual(failure.verdict, .inconclusive)
            XCTAssertTrue(failure.message.contains("ACCOUNT"), failure.message)
            XCTAssertTrue(failure.message.contains("`var`"), "names the parameter, not a flag: \(failure.message)")
            XCTAssertFalse(failure.message.contains("--"), failure.message)
        }
    }

    func testATypodProfileEndsTheRunAsInconclusive() {
        let test = TestDefinition(launch: TestLaunch(profile: "staging-typo"), steps: [step()])
        XCTAssertThrowsError(try TestOperations.preflight(test: test, profiles: [LaunchProfile(name: "staging-account1")], environment: [:], overrides: [:])) {
            guard let failure = $0 as? TestRunPreflightFailure else { return XCTFail("wrong error type: \($0)") }
            XCTAssertEqual(failure.verdict, .inconclusive)
            XCTAssertTrue(failure.message.contains("staging-typo"), failure.message)
        }
    }

    func testARunnableTestPassesPreflight() {
        let test = TestDefinition(launch: TestLaunch(profile: "staging-account1"), steps: [step()])
        XCTAssertNoThrow(try TestOperations.preflight(test: test, profiles: [LaunchProfile(name: "staging-account1")], environment: [:], overrides: [:]))
    }

    // An environment that cannot host a run is `infra`, the verdict that says a
    // result would not be trustworthy.
    func testAnEnvironmentThatCannotHostARunIsInfra() {
        XCTAssertEqual(TestRunPreflightFailure(cause: .environment, message: "no free port").verdict, .infra)
    }

    func testVariableOverridesNeedANameAndAValue() throws {
        XCTAssertEqual(try TestOperations.parseVariableOverrides(["A=1", "B=x=y"]), ["A": "1", "B": "x=y"])
        XCTAssertThrowsError(try TestOperations.parseVariableOverrides(["A"]))
        XCTAssertThrowsError(try TestOperations.parseVariableOverrides(["=1"]))
    }

    // The run judges the build the project made: no `appPath` anywhere is an
    // infra answer before a server is started, not a run of whatever the
    // simulator happens to have.
    func testTheAppUnderTestIsTheConfiguredBuildOrNoneWhenAsked() throws {
        let config = ProjectConfig(simulator: "booted", bundleId: "com.example.App")
        XCTAssertThrowsError(try TestOperations.appUnderTest(TestRunParameters(test: "a.yml"), config: config)) { error in
            let failure = error as? TestRunPreflightFailure
            XCTAssertEqual(failure?.verdict, .infra)
            XCTAssertTrue((failure?.message ?? "").contains("no `appPath:`"), "\(error)")
            XCTAssertTrue((failure?.message ?? "").contains("To judge what the simulator already has, pass `noInstall`."), "\(error)")
        }
        XCTAssertNil(try TestOperations.appUnderTest(TestRunParameters(test: "a.yml", noInstall: true), config: config))
        XCTAssertNil(try TestOperations.appUnderTest(TestRunParameters(test: "a.yml"), config: nil), "no project, no project app")
        XCTAssertThrowsError(try TestOperations.appUnderTest(TestRunParameters(test: "a.yml", appPath: "/nowhere/App.app"), config: nil)) { error in
            XCTAssertTrue(((error as? TestRunPreflightFailure)?.message ?? "").contains("No app at /nowhere/App.app"), "\(error)")
        }
    }

    // MARK: - A preflight failure is an answer

    private func context(directory: URL, notes: Notes) -> OperationContext {
        OperationContext(project: ProjectContext(directory: directory), caller: "test_run", note: { notes.append($0) })
    }

    func testARunThatCannotStartAnswersAVerdictNotAnError() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TestOperationsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let notes = Notes()

        // An unreadable file.
        let missing = try await TestOperations.run(TestRunParameters(test: "nope.yml"), context: context(directory: directory, notes: notes), environment: [:])
        XCTAssertEqual(missing.verdict, .inconclusive)
        XCTAssertEqual(missing.file, "nope.yml")
        XCTAssertNotNil(missing.infraReason)

        // A reference nothing defines — before any server is looked for.
        try """
        name: needs an account
        launch:
          arguments: ["-Account", "${ACCOUNT}"]
        steps:
          - waitFor: { id: Main }
        """.write(to: directory.appendingPathComponent("a.yml"), atomically: true, encoding: .utf8)
        let undefined = try await TestOperations.run(TestRunParameters(test: "a.yml"), context: context(directory: directory, notes: notes), environment: [:])
        XCTAssertEqual(undefined.verdict, .inconclusive)
        XCTAssertTrue(undefined.infraReason?.contains("ACCOUNT") == true, undefined.infraReason ?? "")

        // A repeat count that cannot run even once.
        let never = try await TestOperations.run(TestRunParameters(test: "a.yml", repeatCount: 0), context: context(directory: directory, notes: notes), environment: [:])
        XCTAssertEqual(never.verdict, .inconclusive)
        XCTAssertTrue(never.infraReason?.contains("`repeat`") == true, never.infraReason ?? "")
        XCTAssertEqual(notes.lines.count, 3, "each reason is also a note")
    }

    func testAPreflightReportCarriesTheReasonAndTheScalesHeadline() {
        let report = TestOperations.preflightReport(TestRunPreflightFailure(cause: .environment, message: "no free port"), test: "tests/a.yml")
        XCTAssertEqual(report.verdict, .infra)
        XCTAssertEqual(report.headline, TestVerdict.infra.headline(for: nil))
        XCTAssertEqual(report.infraReason, "no free port")
        XCTAssertEqual(report.file, "a.yml")
        XCTAssertEqual(report.totalSteps, 0)
        XCTAssertEqual(report.sessions, [])
    }

    // MARK: - Aggregation

    func testTheWorstRunWins() {
        let test = TestDefinition(name: "t", kind: .bug, steps: [step(), step()])
        let file = URL(fileURLWithPath: "/tmp/t.yml")
        func result(_ verdict: TestVerdict) -> TestRunResult { TestRunResult(verdict: verdict, kind: .bug, completedSteps: 2, totalSteps: 2) }

        XCTAssertEqual(TestOperations.report(for: [result(.satisfied), result(.satisfied)], test: test, file: file).verdict, .satisfied)
        XCTAssertEqual(TestOperations.report(for: [result(.satisfied), result(.inconclusive)], test: test, file: file).verdict, .inconclusive)
        XCTAssertEqual(TestOperations.report(for: [result(.inconclusive), result(.unsatisfied)], test: test, file: file).verdict, .unsatisfied)
        XCTAssertEqual(TestOperations.report(for: [result(.unsatisfied), result(.infra)], test: test, file: file).verdict, .infra)

        let mixed = TestOperations.report(for: [result(.satisfied), result(.unsatisfied), result(.satisfied)], test: test, file: file)
        XCTAssertEqual(mixed.runs, TestRunReport.Runs(total: 3, satisfied: 2))
        XCTAssertTrue(mixed.runs?.isFlaky == true)
        XCTAssertEqual(mixed.file, "t.yml")
        XCTAssertEqual(mixed.totalSteps, 2)
        XCTAssertNil(TestOperations.report(for: [result(.satisfied)], test: test, file: file).runs, "one run has no tally")
        XCTAssertEqual(TestOperations.report(for: [], test: test, file: file).verdict, .inconclusive)
    }

    // MARK: - Listing

    // `list` reads recorded sessions off a server. Taking whichever server
    // happens to be running showed one checkout the *other* checkout's history.
    func testListUsesAServerOfThisProject() {
        let sessions = [
            session(id: "mine", project: "/Users/x/Workspace/mine", at: 100),
            session(id: "other", project: "/Users/x/Workspace/other", at: 300),
        ]
        XCTAssertEqual(
            TestOperations.listTarget(explicit: nil, sessions: sessions, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in true }),
            .use("http://127.0.0.1:3200/api/v1")
        )
    }

    func testListRefusesAServerOfAnotherProjectAndSaysWhose() {
        let foreign = session(id: "other", project: "/Users/x/Workspace/other", at: 300)
        XCTAssertEqual(
            TestOperations.listTarget(explicit: nil, sessions: [foreign], projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in true }),
            .noServer(foreign: foreign)
        )
        XCTAssertTrue(TestOperations.noServerMessage(foreign: foreign).contains("/Users/x/Workspace/other"))
    }

    func testListMentionsAnUnlabelledForeignServerToo() {
        let stray = session(id: "stray", project: nil, at: 300)
        XCTAssertEqual(
            TestOperations.listTarget(explicit: nil, sessions: [stray], projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in true }),
            .noServer(foreign: stray)
        )
        XCTAssertTrue(TestOperations.noServerMessage(foreign: stray).contains("another checkout"))
    }

    func testTheNoServerMessageNamesTheToolAndStaysShortWhenNothingElseIsRunning() {
        let message = TestOperations.noServerMessage(foreign: nil)
        XCTAssertFalse(message.contains("another"), message)
        XCTAssertTrue(message.contains("server_start"), message)
        XCTAssertFalse(message.contains("simtool "), message)
    }

    func testListHonoursAnExplicitServerWhoeverItBelongsTo() {
        let sessions = [session(id: "other", project: "/Users/x/Workspace/other", at: 300)]
        XCTAssertEqual(
            TestOperations.listTarget(explicit: "http://127.0.0.1:9999", sessions: sessions, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in true }),
            .use("http://127.0.0.1:9999")
        )
    }

    func testListTreatsADeadSessionAsNoServerAndDoesNotMentionADeadForeignOne() {
        let mine = [session(id: "mine", project: "/Users/x/Workspace/mine", at: 100)]
        XCTAssertEqual(
            TestOperations.listTarget(explicit: nil, sessions: mine, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in false }),
            .noServer(foreign: nil)
        )
        let other = [session(id: "other", project: "/Users/x/Workspace/other", at: 300)]
        XCTAssertEqual(
            TestOperations.listTarget(explicit: nil, sessions: other, projectRoot: "/Users/x/Workspace/mine", isAlive: { _ in false }),
            .noServer(foreign: nil)
        )
    }

    // Stopping the server the run started takes the viewer down with it: the
    // page a person opened to watch the run goes dead the moment the run ends.
    func testALeftServerIsSaidToBeStoppableByToolNotByCommand() {
        let note = TestOperations.keptNote(url: "http://127.0.0.1:3200", idleTimeout: nil)
        XCTAssertTrue(note.contains("http://127.0.0.1:3200"), note)
        XCTAssertTrue(note.contains("server_stop") && note.contains("`stopServer`"), note)
        XCTAssertFalse(note.contains("simtool ") || note.contains("--"), note)
    }
}

private final class Notes: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.withLock { storage.append(line) } }
    var lines: [String] { lock.withLock { storage } }
}
