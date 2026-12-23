import Foundation
import SimToolCore
import SimToolOperations

/// The tools `simtool mcp` offers, served from their definitions: schemas
/// rendered against the project as it is now, calls validated, run in-process
/// as jobs and settled — answered in time, or with a job to wait for.
public final class SimToolMCPServer: MCPToolProvider, @unchecked Sendable {
    let definitions: [MCPToolDefinition]
    let runner: MCPJobRunner
    let explicitConfig: String?
    let directory: URL
    public let waitBudget: TimeInterval

    /// `definitions` are the tools to offer — `MCPToolRegistry.definitions` —
    /// besides `job_wait` and `job_cancel`, which this makes. `explicitConfig`
    /// is the `--config` the server was started with, `directory` where it
    /// looks for the project's config otherwise.
    public init(
        definitions: [MCPToolDefinition],
        explicitConfig: String?,
        directory: URL,
        waitBudget: TimeInterval,
        executable: URL = SelfExecutable.url
    ) {
        self.definitions = definitions
        self.runner = MCPJobRunner(executable: executable)
        self.explicitConfig = explicitConfig
        self.directory = directory
        self.waitBudget = waitBudget
    }

    var project: ProjectContext { ProjectContext.load(explicitConfig: explicitConfig, directory: directory) }

    /// Tools an older SimTool had, and what to do instead: an agent whose
    /// notes still name one learns why it is gone, not only that it is.
    static let removedTools: [String: String] = [
        "app_build": "app_build is gone: SimTool does not build apps since 1.5.0. Build the app for the iOS simulator with the project's own build system, then app_launch installs and launches the .app — `appPath`, or `appPath:` in .simtool/config.yml.",
        "app_test": "app_test is gone: SimTool does not build apps since 1.5.0, and xcodebuild test builds them. Run XCTest schemes with the project's own build system; test_run runs SimTool's YAML tests on the built app.",
        "app_cache_prune": "app_cache_prune is gone with SimTool's build cache (SimTool does not build apps since 1.5.0). What an older SimTool left can be deleted by hand: ~/Library/Caches/SimTool/app-builds and each project's .simtool/build.",
    ]

    public static func instructions(waitBudget: TimeInterval) -> String {
        """
        SimTool drives the iOS simulator of the project this server was started in. \
        project_status first: the config (simulator, app, launch profiles, deeplinks, tests), \
        this project's server and running jobs. The config is .simtool/config.yml, the \
        project's, with config.local.yml over it — this machine's simulator, port and other \
        personal settings, never committed: edit that one for anything personal. Read the screen with ax_tree (frames in screen \
        points, where input_* taps) or screenshot; act with input_* — by accessibility id or \
        label rather than coordinates where you can; wait for the screen with ax_wait or \
        tap_and_wait instead of sleeping. SimTool does not build apps: build the app for the iOS \
        simulator with the project's own build system first. app_launch installs that .app (`appPath`, \
        or the config's) when the simulator does not have this build yet, and launches it (`profile` \
        for its launch profiles); test_run installs it too, runs a YAML test and answers with a verdict. mock_*, logs_follow and the app's network events \
        need this project's server: server_start, then app_launch — a launch arms the app's \
        loggers to report to the running server. network_events lists calls briefly; `method` \
        with `brief: false` reads one whole. A call running longer than \(Int(waitBudget)) s answers \
        with a job id: call job_wait for its answer — a test run may take minutes; do not stop it. \
        Launch arguments are the app's own (account, environment, the screen to open): when \
        the user wants a scenario and has not given those values, ask rather than guess; a plain \
        launch needs no question. A physical device (devices lists it) is driven only \
        after a person allows it in an alert on this Mac's screen — tell them before the first call. \
        A tool's parameters are in its schema; its errors name the parameter to pass. doctor says \
        what tooling is missing. How to write a YAML test that proves a bug or a feature: the \
        simtool-test skill, served here — load it, or read the resource skill://simtool-test/SKILL.md.
        """
    }

    /// Stops what the calls started, and waits for it to end: the client went
    /// away, or this process was told to stop.
    public func shutdown(grace: TimeInterval) async {
        await runner.cancelAll(grace: grace)
    }

    // MARK: - tools/list

    public func tools() async -> [MCPTool] {
        let project = self.project
        return definitions.map { $0.tool(project: project, waitBudget: waitBudget) } + jobTools
    }

    private var jobTools: [MCPTool] {
        [
            MCPTool(
                name: "job_wait",
                title: "Wait for a job",
                description: "A call that ran longer than \(Int(waitBudget)) s answered with a job id; this waits for that job and answers with what the call would have. Still running after `seconds`, it answers with the job again.",
                inputSchema: Self.objectSchema([
                    "job": Self.schema("string", "The job id, as job-3."),
                    "seconds": Self.schema("number", "Seconds to wait (default and at most \(Int(waitBudget)))."),
                ], required: ["job"]),
                annotations: .reads
            ),
            MCPTool(
                name: "job_cancel",
                title: "Stop a job",
                description: "Stops a running job — a test run, an install — as Ctrl-C would: what it started stops with it.",
                inputSchema: Self.objectSchema(["job": Self.schema("string", "The job id, as job-3.")], required: ["job"]),
                annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: true, openWorld: false)
            ),
        ]
    }

    // MARK: - tools/call

    public func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPCallResult {
        switch name {
        case "job_wait": return await jobWait(arguments, context: context)
        case "job_cancel": return jobCancel(arguments)
        default: break
        }
        guard let definition = definitions.first(where: { $0.name == name }) else {
            return .error(Self.removedTools[name] ?? "No tool named \(name).")
        }
        let parsed: MCPArguments
        do {
            parsed = try MCPArguments(arguments, for: definition)
        } catch {
            return .error(Self.message(of: error))
        }
        let wait = definition.longRunning
            ? min(max(parsed.double(MCPToolDefinition.waitParameter) ?? waitBudget, 0), 600)
            : waitBudget
        let job = runner.start(tool: name, project: project, waitBudget: waitBudget) { context in
            await Self.execute(definition, parsed, context)
        }
        return await settle(job, wait: wait, context: context)
    }

    /// Runs the tool; whatever it throws is the call's error answer, which
    /// the model reads, not a protocol failure.
    static func execute(_ definition: MCPToolDefinition, _ arguments: MCPArguments, _ context: MCPToolContext) async -> MCPCallResult {
        do {
            return try await definition.run(arguments, context).callResult()
        } catch is CancellationError {
            return .error("Cancelled.")
        } catch {
            return .error(message(of: error))
        }
    }

    /// Waits for `job` up to `wait` seconds: its answer when it finishes, the
    /// job to wait for when it does not. A cancelled request stops the job.
    private func settle(_ job: MCPJob, wait: TimeInterval, context: MCPCallContext) async -> MCPCallResult {
        let finished = await runner.wait(for: job, upTo: wait, report: context.report)
        if !finished, Task.isCancelled {
            job.cancel()
            return .error("Cancelled: \(job.id) is stopped.")
        }
        guard finished, let result = job.result else {
            job.listed = true
            return Self.pending(job)
        }
        job.collected = true
        return result
    }

    /// The answer of a call that outlived its wait.
    static func pending(_ job: MCPJob) -> MCPCallResult {
        .json([
            "job": .string(job.id),
            "status": .string("running"),
            "tool": .string(job.tool),
            "elapsedSeconds": .number(Double(Int(job.elapsed))),
            "recent": .array(job.recentProgress.suffix(5).map { .string($0) }),
            "next": .string("Still running. Call job_wait with {\"job\": \"\(job.id)\"} for its answer, or job_cancel to stop it."),
        ])
    }

    private func jobWait(_ arguments: [String: JSONValue], context: MCPCallContext) async -> MCPCallResult {
        guard let id = arguments["job"]?.stringValue, let job = runner.job(id), job.listed else {
            let known = runner.all.map(\.id).joined(separator: ", ")
            return .error("No job \(arguments["job"]?.stringValue ?? "named")\(known.isEmpty ? "." : " — this session has: \(known).")")
        }
        let wait = min(max(arguments["seconds"]?.doubleValue ?? waitBudget, 0), waitBudget)
        return await settle(job, wait: wait, context: context)
    }

    private func jobCancel(_ arguments: [String: JSONValue]) -> MCPCallResult {
        guard let id = arguments["job"]?.stringValue, let job = runner.job(id), job.listed else {
            return .error("No job \(arguments["job"]?.stringValue ?? "named").")
        }
        let running = !job.isFinished
        job.cancel()
        return .json(["job": .string(id), "stopped": .bool(running)], notes: running ? [] : ["It had already finished; job_wait has its answer."])
    }

    // MARK: - Helpers

    static func message(of error: Error) -> String {
        (error as? SimToolError)?.message ?? error.localizedDescription
    }

    static func objectSchema(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties), "additionalProperties": .bool(false)]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        return .object(schema)
    }

    static func schema(_ type: String, _ description: String) -> JSONValue {
        .object(["type": .string(type), "description": .string(description)])
    }
}
