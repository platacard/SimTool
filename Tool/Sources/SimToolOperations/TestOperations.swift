import Foundation
import SimToolClient
import SimToolCore

/// A run that ended before it could produce a verdict: the test could not run as
/// written, or the machine around it could not host a run.
///
/// It is an answer, never a failed call. Reported as a failure, a broken test
/// would read as a reproduced bug — the claim was never tested. A test that
/// cannot run as written is `inconclusive` (fix the test); an environment with
/// nowhere to run it is `infra`, the verdict that says a result would not be
/// trustworthy.
public struct TestRunPreflightFailure: Error, LocalizedError, Equatable, Sendable {
    public enum Cause: Sendable {
        /// The test itself: an unreadable file, a parse error, a typo'd profile,
        /// a `${VAR}` nothing defines.
        case test
        /// The machine around it: no free port, a server that cannot be started.
        case environment
    }

    public var cause: Cause
    public var message: String

    public init(cause: Cause, message: String) {
        self.cause = cause
        self.message = message
    }

    public var verdict: TestVerdict {
        switch cause {
        case .test: .inconclusive
        case .environment: .infra
        }
    }

    public var errorDescription: String? { message }
}

/// `test_run` as asked.
public struct TestRunParameters: Sendable, Equatable {
    /// Path to the YAML test, relative to the project.
    public var test: String
    public var title: String?
    public var noSession: Bool
    public var evidence: TestEvidenceLevel
    public var repeatCount: Int
    /// `NAME=value` overrides of a `${VAR}`.
    public var variables: [String]
    public var stopServer: Bool
    /// The built `.app` to install before the run, absolute; nil takes the
    /// config's `appPath`.
    public var appPath: String?
    /// Judge what the simulator has: install nothing before the run.
    public var noInstall: Bool
    /// The server to run against; nil is the project's, started when none runs.
    public var server: String?

    public init(
        test: String,
        title: String? = nil,
        noSession: Bool = false,
        evidence: TestEvidenceLevel = .failure,
        repeatCount: Int = 1,
        variables: [String] = [],
        stopServer: Bool = false,
        appPath: String? = nil,
        noInstall: Bool = false,
        server: String? = nil
    ) {
        self.test = test
        self.title = title
        self.noSession = noSession
        self.evidence = evidence
        self.repeatCount = repeatCount
        self.variables = variables
        self.stopServer = stopServer
        self.appPath = appPath
        self.noInstall = noInstall
        self.server = server
    }
}

/// Running the project's YAML tests, and listing what they recorded.
public enum TestOperations {
    // MARK: - Run

    /// Runs the test and answers with its report. The verdict is the answer —
    /// satisfied, unsatisfied, inconclusive or infra — and one that is not
    /// satisfied is not a failed call: a test that cannot run as written, or a
    /// machine with nowhere to run it, is answered as `inconclusive` and `infra`.
    ///
    /// A cancelled run stops the executor and — with `stopServer` — the server
    /// it started, then ends as cancelled.
    public static func run(
        _ request: TestRunParameters,
        context: OperationContext,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> TestRunReport {
        do {
            return try await runOrThrow(request, context: context, environment: environment)
        } catch let failure as TestRunPreflightFailure {
            context.note(failure.message)
            return preflightReport(failure, test: request.test)
        }
    }

    private static func runOrThrow(_ request: TestRunParameters, context: OperationContext, environment: [String: String]) async throws -> TestRunReport {
        guard request.repeatCount >= 1 else {
            throw TestRunPreflightFailure(cause: .test, message: "`repeat` must be at least 1.")
        }
        let overrides = try parseVariableOverrides(request.variables)
        let config = context.project.config
        let testURL = fileURL(request.test, project: context.project)
        let parsed: TestDefinition
        do {
            parsed = try TestDefinitionParser.load(contentsOf: testURL)
        } catch {
            throw TestRunPreflightFailure(cause: .test, message: message(of: error))
        }
        try preflight(test: parsed, profiles: config?.profiles ?? [], environment: environment, overrides: overrides)
        let app = try appUnderTest(request, config: config)
        if let description = parsed.description { context.progress(description) }

        let server: RunServer
        do {
            server = try await resolveServer(explicit: request.server, context: context)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Nothing about the test is wrong here — there is nowhere to run it.
            throw TestRunPreflightFailure(cause: .environment, message: message(of: error))
        }

        let report: TestRunReport
        do {
            report = try await execute(parsed, file: testURL, request: request, app: app, server: server, overrides: overrides, context: context)
        } catch {
            await stopOwnedServer(server, if: request.stopServer)
            throw error
        }
        if Task.isCancelled {
            await stopOwnedServer(server, if: request.stopServer)
            throw CancellationError()
        }
        if let owned = server.owned {
            if request.stopServer {
                await stop(owned)
                context.note("Stopped the server it started.")
            } else {
                // Left running on purpose: it serves the viewer, and the run
                // just recorded is what someone opens the viewer to read.
                let idleTimeout = try? SimulatorHold.idleTimeout(flag: nil, config: config)
                context.note(keptNote(url: owned.url, idleTimeout: idleTimeout))
            }
        }
        return report
    }

    /// Said when a run leaves the server it started up: it stays because the
    /// viewer is served by it, and its simulator goes down for good only when
    /// the server is stopped.
    public static func keptNote(url: String, idleTimeout: TimeInterval?) -> String {
        let timeout = idleTimeout ?? SimulatorIdleTimeout.defaultSeconds
        let unused = timeout > 0
            ? " Left unused for \(SimulatorIdleTimeout.describe(timeout)), it shuts the simulator down and starts it again when it is used."
            : ""
        return "The server it started is still running on \(url) — open it, or stop it with server_stop.\(unused) `stopServer` stops it automatically."
    }

    private static func stopOwnedServer(_ server: RunServer, if stopRequested: Bool) async {
        guard stopRequested, let owned = server.owned else { return }
        await stop(owned)
    }

    /// Stopping a server is cleanup that must not be cut short by the run's own
    /// cancellation: its waits give up the moment their task is cancelled.
    private static func stop(_ session: SessionInfo) async {
        await Task.detached { await SessionControl.stop(session) }.value
    }

    // MARK: - Server

    /// The server a run talks to, and the session of the one it started, if it did.
    struct RunServer: Sendable {
        var client: SimToolClient
        /// Where the app, from inside its device, posts its logger events.
        var url: String
        /// Set when this run started the server: it is the run's to stop.
        var owned: SessionInfo?
    }

    private static func resolveServer(explicit: String?, context: OperationContext) async throws -> RunServer {
        if let explicit, !explicit.isEmpty {
            guard let url = URL(string: explicit) else { throw SimToolError("Invalid server URL: \(explicit)") }
            return RunServer(client: SimToolClient(baseURL: url), url: explicit, owned: nil)
        }
        let config = context.project.config
        let projectRoot = config?.projectRoot
        let sessions = (try? SessionStore.shared.list()) ?? []
        // A session file outlives the process that wrote it — a SIGKILL or a
        // machine crash leaves it behind — and a run should not have to be told
        // to stop a server that is not actually there before it starts its own.
        for stale in sessions where stale.projectRoot == projectRoot && !isProcessAlive(stale.pid) {
            SessionStore.shared.remove(stale.sessionId)
        }
        if let mine = ProjectServers.reusableSession(from: sessions, projectRoot: projectRoot), let url = URL(string: mine.api) {
            return RunServer(client: SimToolClient(baseURL: url), url: mine.url, owned: nil)
        }
        // Worth saying out loud: the reason a server is running and this run
        // still starts one is not obvious, and the alternative — driving another
        // checkout's simulator — is worse than a second server.
        if let note = ProjectServers.foreignServerNote(ProjectServers.foreignRunningSession(from: sessions, projectRoot: projectRoot)) {
            context.note(note)
        }
        let parameters = ServeParameters.resolve(device: nil, host: nil, port: nil, config: config)
        context.progress("Starting this project's SimTool server…")
        let (started, startedNote) = try await ServerAutostart.start(
            parameters: parameters,
            config: context.project.explicitConfigPath ?? config?.sourcePath,
            executable: context.executable
        )
        context.note(startedNote)
        if let port = URL(string: started.url)?.port, port != Int(parameters.port) {
            context.note("Port \(parameters.port) was taken, so the server is on \(port).")
        }
        guard let url = URL(string: started.api) else {
            await stop(started)
            throw SimToolError("Started a server but its API URL is unreadable: \(started.api)")
        }
        return RunServer(client: SimToolClient(baseURL: url), url: started.url, owned: started)
    }

    // MARK: - Execute

    private static func execute(
        _ test: TestDefinition,
        file: URL,
        request: TestRunParameters,
        app: SimulatorBuiltApp?,
        server: RunServer,
        overrides: [String: String],
        context: OperationContext
    ) async throws -> TestRunReport {
        let config = context.project.config
        // The app posts to the server this run talks to — the session's own
        // address, which is not the config's when its port was taken — and
        // only where a project says that it is one.
        var appFacing: String?
        if config != nil { appFacing = try? AppOperations.appFacingURL(server: server.url, physicalDevice: false) }
        var results: [TestRunResult] = []
        for attempt in 1...request.repeatCount {
            if request.repeatCount > 1 { context.progress("Run \(attempt)/\(request.repeatCount)") }
            let executor = TestRunExecutor(
                client: server.client,
                options: TestRunOptions(
                    title: request.title,
                    testFile: file,
                    recordSession: !request.noSession,
                    evidence: request.evidence,
                    profiles: config?.profiles ?? [],
                    defaultApp: config?.bundleId,
                    appFacingServerURL: appFacing,
                    projectRoot: config.map { URL(fileURLWithPath: $0.projectRoot) },
                    variableOverrides: overrides,
                    prepareApp: app.map { appPreparation($0, client: server.client, context: context) }
                )
            )
            executor.onNarration = context.progress
            results.append(await executor.run(test))
            // A run that cannot be trusted will not become trustworthy by being
            // repeated, and repeating a reproduction that already succeeded
            // only costs minutes.
            if let last = results.last, last.verdict == .infra || last.cancelled { break }
            if Task.isCancelled { break }
        }
        return report(for: results, test: test, file: file)
    }

    /// The built app the run installs before it stages anything: the call's
    /// `appPath`, else the config's. Nil with `noInstall`, and without a
    /// project config and a path, where there is no project app: the run
    /// judges what the simulator has. A project with no app to install is
    /// `infra` — a verdict is about the build that produced it, and silently
    /// judging whatever happens to be installed is the mistake this closes.
    static func appUnderTest(_ request: TestRunParameters, config: ProjectConfig?) throws -> SimulatorBuiltApp? {
        guard !request.noInstall else { return nil }
        guard config != nil || request.appPath != nil else { return nil }
        do {
            return try SimulatorBuiltApp.resolve(
                explicit: request.appPath,
                config: config,
                alternative: "To judge what the simulator already has, pass `noInstall`."
            )
        } catch {
            throw TestRunPreflightFailure(cause: .environment, message: message(of: error))
        }
    }

    /// Installs the built app on the run's simulator when it does not have
    /// that build yet. It runs before the recorder starts — a video of an
    /// install is not what anyone opens a session to watch.
    static func appPreparation(_ app: SimulatorBuiltApp, client: SimToolClient, context: OperationContext) -> @Sendable () async throws -> Void {
        {
            let device = try await SimulatorDeviceClient.resolve((try? await client.config())?.udid)
            let installed = try await SimulatorAppLifecycleClient.installIfNeeded(app, device: device, progress: { context.progress($0) })
            if installed.ran {
                context.note("Installed \(URL(fileURLWithPath: app.path).lastPathComponent) (\(app.source)) on \(device.name) — the run judges this build.")
            }
        }
    }

    // MARK: - Report

    /// The answer for a run that never started: no steps ran, and why.
    static func preflightReport(_ failure: TestRunPreflightFailure, test: String) -> TestRunReport {
        TestRunReport(
            verdict: failure.verdict,
            headline: failure.verdict.headline(for: nil),
            file: URL(fileURLWithPath: test).lastPathComponent,
            infraReason: failure.message
        )
    }

    /// Aggregates one or more runs. The worst answer wins, in the order
    /// infra → unsatisfied → inconclusive → satisfied: a run that saw the claim
    /// fail outranks one that learned nothing, and an untrustworthy run outranks
    /// both.
    public static func report(for results: [TestRunResult], test: TestDefinition, file: URL) -> TestRunReport {
        let ranking: [TestVerdict] = [.infra, .unsatisfied, .inconclusive, .satisfied]
        let verdict = ranking.first { verdict in results.contains { $0.verdict == verdict } } ?? .inconclusive
        let last = results.last
        let satisfiedRuns = results.filter { $0.verdict == .satisfied }.count
        return TestRunReport(
            verdict: verdict,
            headline: verdict.headline(for: test.kind),
            kind: test.kind,
            reference: test.reference,
            name: test.name,
            file: file.lastPathComponent,
            criteria: last?.criteria ?? [],
            failures: results.flatMap(\.failures),
            mocks: last?.mocks ?? [],
            completedSteps: last?.completedSteps ?? 0,
            totalSteps: test.steps.count,
            runs: results.count > 1 ? TestRunReport.Runs(total: results.count, satisfied: satisfiedRuns) : nil,
            sessions: results.compactMap { $0.session?.id },
            evidence: last?.evidence ?? [],
            infraReason: results.compactMap(\.infraReason).first
        )
    }

    // MARK: - Preflight

    static func fileURL(_ path: String, project: ProjectContext) -> URL {
        let expanded = NSString(string: path).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
        return project.directory.appendingPathComponent(expanded).standardizedFileURL
    }

    public static func parseVariableOverrides(_ raw: [String]) throws -> [String: String] {
        var overrides: [String: String] = [:]
        for entry in raw {
            guard let separator = entry.firstIndex(of: "="), separator != entry.startIndex else {
                throw SimToolError("`var` expects NAME=value, got \"\(entry)\".")
            }
            overrides[String(entry[entry.startIndex..<separator])] = String(entry[entry.index(after: separator)...])
        }
        return overrides
    }

    static func message(of error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    /// Everything that can be known to be wrong before a server is started or a
    /// simulator is touched. Throws `.test`, so a test that cannot run as written
    /// is answered `inconclusive` rather than as a reproduced bug.
    public static func preflight(
        test: TestDefinition,
        profiles: [LaunchProfile],
        environment: [String: String],
        overrides: [String: String]
    ) throws {
        // A typo'd profile must fail here, not after the executor has already
        // started a server and booted a simulator to discover it.
        if let profileError = unknownProfile(test: test, profiles: profiles) {
            throw TestRunPreflightFailure(cause: .test, message: profileError)
        }
        let missing = unresolvedVariables(test: test, profiles: profiles, environment: environment, overrides: overrides)
        guard !missing.isEmpty else { return }
        let one = missing.count == 1
        throw TestRunPreflightFailure(cause: .test, message: """
            This test refers to \(missing.joined(separator: ", ")) without defining \(one ? "it" : "them") — \
            usually the account it runs as. Export \(one ? "it" : "them"), pass `var` as \(missing[0])=…, \
            or add \(one ? "it" : "them") under `variables:` in the test.
            """)
    }

    /// `${VAR}` the test refers to and nothing supplies: not its own
    /// `variables:`, not the environment, not `var`.
    ///
    /// Checked before the run touches the simulator, because that is where this
    /// fails for the person a test was handed to: `expand` would report it too,
    /// but only after the boot, the reset and the mocks — and a name referenced
    /// only from `setup:` would never be reported at all, since the shell expands
    /// an unset variable to nothing.
    public static func unresolvedVariables(
        test: TestDefinition,
        profiles: [LaunchProfile],
        environment: [String: String],
        overrides: [String: String]
    ) -> [String] {
        let profile = profiles.first { $0.name == test.launch.profile }
        let launch = test.launch.resolved(profile: profile)
        let available = test.resolvedVariables(environment: environment, overrides: overrides)
        return LaunchVariables.names(in: launch, setup: test.setup)
            .filter { (available[$0] ?? "").isEmpty }
    }

    /// The test's `launch.profile` naming one this project does not define — a
    /// typo the executor would also catch, but only after a server started and a
    /// simulator booted for it. Nil means the name resolves, or the test named
    /// none at all.
    public static func unknownProfile(test: TestDefinition, profiles: [LaunchProfile]) -> String? {
        guard let name = test.launch.profile, !profiles.contains(where: { $0.name == name }) else { return nil }
        return ProjectConfig.unknownProfileMessage(name: name, profiles: profiles)
    }

    // MARK: - List

    /// Which server's recorded sessions to list.
    public enum ListTarget: Equatable, Sendable {
        case use(String)
        /// Nothing to list from, plus the running server that is not ours —
        /// carried whole, because one without a `projectRoot` is still worth
        /// mentioning and a bare path cannot express that.
        case noServer(foreign: SessionInfo?)
    }

    /// Why there is nothing to list, and what is running instead.
    public static func noServerMessage(foreign: SessionInfo?) -> String {
        var message = "No SimTool server for this project is running. Start one with server_start, or pass `server`."
        guard let foreign else { return message }
        let whose = foreign.projectRoot.map { "for \($0)" } ?? "for another checkout"
        message += " A server is running \(whose) — its recorded sessions are that project's history, not this one's."
        return message
    }

    /// Deliberately not "the newest server running": a server records sessions
    /// into the project it was started for, so listing whichever one is up would
    /// show this checkout another checkout's history and say nothing about it.
    /// `run` matches on the project root for the same reason; `list` reads the
    /// same state and has to agree.
    public static func listTarget(
        explicit: String?,
        sessions: [SessionInfo],
        projectRoot: String?,
        isAlive: (Int32) -> Bool = { isProcessAlive($0) }
    ) -> ListTarget {
        if let explicit, !explicit.isEmpty { return .use(explicit) }
        if let mine = ProjectServers.reusableSession(from: sessions, projectRoot: projectRoot, isAlive: isAlive) {
            return .use(mine.api)
        }
        return .noServer(foreign: ProjectServers.foreignRunningSession(from: sessions, projectRoot: projectRoot, isAlive: isAlive))
    }

    /// The recorded test sessions of the project's server. It never starts a
    /// server: listing recorded sessions must not boot a simulator.
    public static func list(server: String?, context: OperationContext) async throws -> TestSessionListPayload {
        let sessions = (try? SessionStore.shared.list()) ?? []
        switch listTarget(explicit: server, sessions: sessions, projectRoot: context.project.config?.projectRoot) {
        case .use(let api):
            guard let url = URL(string: api) else { throw SimToolError("Invalid server URL: \(api)") }
            return try await SimToolClient(baseURL: url).testSessions()
        case .noServer(let foreign):
            throw SimToolError(noServerMessage(foreign: foreign))
        }
    }
}
