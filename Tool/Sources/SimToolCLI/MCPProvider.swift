import Foundation
import ImageIO
import SimToolClient
import SimToolCore

/// The tools `simtool mcp` offers: the CLI commands, generated from the
/// command tree, and a few made here where one command is not the right
/// shape — a screenshot as an image, the project at a glance, the project's
/// server, log lines read on from a cursor, waiting for an element, and the
/// jobs a long call leaves behind.
final class SimToolMCPProvider: MCPToolProvider, @unchecked Sendable {
    let tree: IntrospectedCommand
    let commandTools: [MCPCommandTool]
    let runner: MCPJobRunner
    let explicitConfig: String?
    let directory: URL
    let waitBudget: TimeInterval

    private let lock = NSLock()
    private var answers: [String: @Sendable (MCPJob) async -> MCPCallResult] = [:]

    init(tree: IntrospectedCommand, allCommands: Bool, executable: URL, explicitConfig: String?, directory: URL, waitBudget: TimeInterval) {
        self.tree = tree
        self.commandTools = MCPCommandToolSpec.specs(in: tree, allCommands: allCommands).compactMap { spec in
            CommandIntrospection.command(at: spec.path, in: tree).map { MCPCommandTool(spec: spec, command: $0) }
        }
        self.runner = MCPJobRunner(executable: executable)
        self.explicitConfig = explicitConfig
        self.directory = directory
        self.waitBudget = waitBudget
    }

    var project: MCPProject { MCPProject.load(explicitConfig: explicitConfig, directory: directory) }

    static func instructions(waitBudget: TimeInterval) -> String {
        """
        SimTool drives the iOS simulator of the project this server was started in. \
        project_status first: the config (simulator, app, launch profiles, deeplinks, tests), \
        this project's server and running jobs. Read the screen with ax_tree (frames in screen \
        points, where input_* taps) or screenshot; act with input_* — by accessibility id or \
        label rather than coordinates where you can; wait for the screen with ax_wait or \
        tap_and_wait instead of sleeping. app_launch builds, installs and launches the \
        project's app (`profile` for its launch profiles); test_run runs a YAML test and \
        answers with a verdict. mock_*, logs_follow and the app's network events need this \
        project's server: server_start, then app_launch — a launch arms the app's loggers to \
        report to the running server. network_events lists calls briefly; `method` with \
        `brief: false` reads one whole. A call running longer than \(Int(waitBudget)) s answers with a job id: \
        call job_wait for its answer. A command's parameters are its CLI options in \
        camelCase (--start-x is startX); its errors quote the CLI's spelling.
        """
    }

    // MARK: - tools/list

    func tools() async -> [MCPTool] {
        let project = self.project
        return commandTools.map { $0.tool(project: project, waitBudget: waitBudget) } + manualTools(project: project)
    }

    private func manualTools(project: MCPProject) -> [MCPTool] {
        let device = schemaString("Simulator UDID or name, or a physical device's. " + (project.config.map { "This project's: \($0.simulator)." } ?? "Defaults to the booted simulator."))
        let target: [String: JSONValue] = [
            "id": schemaString("Accessibility identifier."),
            "label": schemaString("Accessibility label."),
            "text": schemaString("Text in a label, value or title, case-insensitive."),
        ]
        return [
            MCPTool(
                name: "project_status",
                title: "The project SimTool serves",
                description: "This project as SimTool sees it: its .simtool/config.yml (simulator, app bundle id, launch profiles, deeplinks, server port), its YAML tests, its running SimTool server, the simulator's state, and this session's jobs. Reads only.",
                inputSchema: objectSchema([:]),
                annotations: .reads
            ),
            MCPTool(
                name: "screenshot",
                title: "Screenshot",
                description: "The simulator's screen as a PNG image (a physical device's screen is not shown). The image is scaled down to `maxDimension` pixels on its longer side; taps take screen points, which ax_tree reports frames in.",
                inputSchema: objectSchema([
                    "device": device,
                    "maxDimension": schemaInteger("Longest side of the image in pixels (default 1000)."),
                    "display": schemaString("One screen of a device with several (an iPhone Duo): simctl's name for it, as primary-1."),
                ]),
                annotations: .reads
            ),
            MCPTool(
                name: "server_start",
                title: "Start this project's SimTool server",
                description: "Starts this project's SimTool server in the background (`simtool serve --detach`) — the viewer, the mocks, the app's network and state loggers and log capture run there — or answers with the one already running. It keeps running after this session ends; server_stop stops it.",
                inputSchema: objectSchema([
                    "app": schemaString("Bundle id to capture stdout of by default — the server relaunches that app to attach its console."),
                    "asleep": schemaBoolean("Start with the simulator off: it boots when first used."),
                ]),
                annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: false)
            ),
            MCPTool(
                name: "server_stop",
                title: "Stop this project's SimTool server",
                description: "Stops this project's SimTool server; it shuts its simulator down unless another server or a build is on it. Servers of other projects are left alone.",
                inputSchema: objectSchema([:]),
                annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: true, openWorld: false)
            ),
            MCPTool(
                name: "logs_follow",
                title: "Follow the app's logs",
                description: "Log lines this project's server captures, read on from a cursor: call without `since` to start capturing (it answers with what is there and a `cursor`), then with `since` set to the last `cursor` for what came after. `waitSeconds` waits for a line to arrive. Needs the server (server_start). For a few seconds of logs without one, logs_tail.",
                inputSchema: objectSchema([
                    "since": schemaInteger("The `cursor` of the previous answer; omit to (re)start the capture."),
                    "limit": schemaInteger("Most lines to answer with (default 200)."),
                    "app": schemaString("Bundle id or subsystem prefix to capture" + (project.config.map { "; defaults to this project's app, \($0.bundleId)" } ?? "") + ". Used when the capture starts."),
                    "stdout": schemaBoolean("Also capture the app's stdout/print, which relaunches it. Used when the capture starts."),
                    "waitSeconds": schemaNumber("Wait up to this long for a line when there is none yet (default 0)."),
                ]),
                annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: false)
            ),
            MCPTool(
                name: "ax_wait",
                title: "Wait for an element",
                description: "Waits until an element is on screen — or, with `gone`, until it is not — by reading the accessibility tree again and again. Name it by `id`, `label` or `text`. Answers with the element and its frame in screen points, or fails with what is on screen.",
                inputSchema: objectSchema(target.merging([
                    "gone": schemaBoolean("Wait for the element to disappear instead."),
                    "timeout": schemaNumber("Seconds to wait (default 10, at most \(Int(waitBudget)))."),
                    "device": device,
                ]) { $1 }),
                annotations: .reads
            ),
            MCPTool(
                name: "tap_and_wait",
                title: "Tap, then wait for an element",
                description: "input_tap and then ax_wait in one call: tap an element (`id`, `label`) or a point (`x`, `y`), then wait for the element the tap should bring (`waitId`, `waitLabel`, `waitText`), or for one to go (`gone`). What already matched before the tap does not count — the wait is for something new; for an element that stays, ax_wait.",
                inputSchema: objectSchema([
                    "id": schemaString("Accessibility identifier to tap."),
                    "label": schemaString("Accessibility label to tap."),
                    "x": schemaNumber("X to tap, in screen points."),
                    "y": schemaNumber("Y to tap, in screen points."),
                    "waitId": schemaString("Accessibility identifier to wait for."),
                    "waitLabel": schemaString("Accessibility label to wait for."),
                    "waitText": schemaString("Text to wait for in a label, value or title."),
                    "gone": schemaBoolean("Wait for that element to disappear instead."),
                    "timeout": schemaNumber("Seconds to wait after the tap (default 10, at most \(Int(waitBudget)))."),
                    "device": device,
                ]),
                annotations: .acts
            ),
            MCPTool(
                name: "job_wait",
                title: "Wait for a job",
                description: "A call that ran longer than \(Int(waitBudget)) s answered with a job id; this waits for that job and answers with what the call would have. Still running after `seconds`, it answers with the job again.",
                inputSchema: objectSchema([
                    "job": schemaString("The job id, as job-3."),
                    "seconds": schemaNumber("Seconds to wait (default and at most \(Int(waitBudget)))."),
                ], required: ["job"]),
                annotations: .reads
            ),
            MCPTool(
                name: "job_cancel",
                title: "Stop a job",
                description: "Stops a running job — a build, a test run — as Ctrl-C would: what it started stops with it.",
                inputSchema: objectSchema(["job": schemaString("The job id, as job-3.")], required: ["job"]),
                annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: true, openWorld: false)
            ),
        ]
    }

    // MARK: - tools/call

    func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPCallResult {
        do {
            if let tool = commandTools.first(where: { $0.spec.name == name }) {
                return try await callCommand(tool, arguments: arguments, context: context)
            }
            switch name {
            case "project_status": return await projectStatus()
            case "screenshot": return try await screenshot(arguments)
            case "server_start": return try await serverStart(arguments, context: context)
            case "server_stop": return try await serverStop(context: context)
            case "logs_follow": return try await logsFollow(arguments)
            case "ax_wait": return try await axWait(arguments, context: context)
            case "tap_and_wait": return try await tapAndWait(arguments, context: context)
            case "job_wait": return try await jobWait(arguments, context: context)
            case "job_cancel": return try jobCancel(arguments)
            default: return .error("No tool named \(name).")
            }
        } catch {
            return .error((error as? SimToolError)?.message ?? error.localizedDescription)
        }
    }

    private func callCommand(_ tool: MCPCommandTool, arguments: [String: JSONValue], context: MCPCallContext) async throws -> MCPCallResult {
        let project = self.project
        let invocation = try tool.invocation(arguments, project: project)
        let wait = min(max(arguments[MCPCommandTool.waitParameter]?.doubleValue ?? waitBudget, 0), 600)
        let deeplink = invocation.deeplinkAfterLaunch
        return try await run(tool.spec.name, invocation.arguments, in: project.directory, wait: wait, context: context) { job in
            let result = tool.result(of: job)
            guard let deeplink, !result.isError, let udid = result.structured?["device"]?.objectValue?["udid"]?.stringValue else { return result }
            // The profile's deeplink, once the app runs.
            var opened = result
            do {
                let output = try await ProcessRunner.runXcrun(["simctl", "openurl", udid, deeplink])
                opened.content.append(.text(output.status == 0 ? "Opened the profile's deeplink \(deeplink)." : "The profile's deeplink \(deeplink) did not open: \(output.stderrString)"))
            } catch {
                opened.content.append(.text("The profile's deeplink \(deeplink) did not open: \(error.localizedDescription)"))
            }
            return opened
        }
    }

    /// Runs `simtool <arguments>` as a job and answers with `answer(job)`
    /// once it finishes — or, after `wait` seconds, with the job to wait for.
    private func run(
        _ tool: String,
        _ arguments: [String],
        in directory: URL,
        wait: TimeInterval,
        context: MCPCallContext,
        answer: @escaping @Sendable (MCPJob) async -> MCPCallResult
    ) async throws -> MCPCallResult {
        let job = try runner.start(tool: tool, arguments: arguments, directory: directory)
        lock.withLock { answers[job.id] = answer }
        return await settle(job, wait: wait, context: context)
    }

    private func settle(_ job: MCPJob, wait: TimeInterval, context: MCPCallContext) async -> MCPCallResult {
        let finished = await runner.wait(for: job, upTo: wait, report: context.report)
        if !finished, Task.isCancelled {
            job.terminate()
            return .error("Cancelled: \(job.id) is stopped.")
        }
        guard finished else { return MCPCommandTool.pending(job) }
        let answer = lock.withLock { answers[job.id] }
        job.collected = true
        return await (answer ?? { MCPCommandTool.result(of: $0, verdicts: false) })(job)
    }

    /// Runs a command to the end — for the steps of a tool made here, which
    /// are short — and answers with its JSON.
    private func runToEnd(_ arguments: [String], directory: URL, timeout: TimeInterval, context: MCPCallContext) async throws -> (JSONValue?, MCPCallResult) {
        let job = try runner.start(tool: arguments.prefix { !$0.hasPrefix("-") }.joined(separator: "_"), arguments: arguments, directory: directory, listed: false)
        defer { job.collected = true }
        guard await runner.wait(for: job, upTo: timeout, report: context.report) else {
            job.terminate()
            throw SimToolError("simtool \(arguments.joined(separator: " ")) did not finish in \(Int(timeout)) s.")
        }
        let result = MCPCommandTool.result(of: job, verdicts: false)
        return (result.structured.map { .object($0) }, result)
    }

    // MARK: - Tools made here

    private func projectStatus() async -> MCPCallResult {
        let project = self.project
        var status: [String: JSONValue] = ["directory": .string(project.directory.path)]
        if let error = project.configError { status["configError"] = .string(error) }
        if let config = project.config {
            status["config"] = .object([
                "path": .string(config.sourcePath),
                "simulator": .string(config.simulator),
                "bundleId": .string(config.bundleId),
                "scheme": .string(config.build.scheme),
                "server": .object(["host": .string(config.server.host), "port": .number(Double(config.server.port))]),
                "profiles": .array(config.profiles.map { profile in
                    var object: [String: JSONValue] = [
                        "name": .string(profile.name),
                        "arguments": .array(profile.arguments.map { .string($0) }),
                        "environment": .array(profile.environment.keys.sorted().map { .string($0) }),
                    ]
                    if let deeplink = profile.deeplink { object["deeplink"] = .string(deeplink) }
                    return .object(object)
                }),
                "deeplinks": .array(config.deeplinks.map { .object(["name": .string($0.name), "url": .string($0.url)]) }),
                "tests": .array(project.tests.map { .string($0) }),
            ])
            if let device = try? await SimulatorDeviceClient.resolve(config.simulator) {
                status["simulator"] = .object([
                    "name": .string(device.name),
                    "udid": .string(device.udid),
                    "state": .string(device.state),
                    "runtime": .string(device.runtime),
                ])
            }
        } else if project.configError == nil {
            status["config"] = .null
            status["note"] = .string("No .simtool/config.yml here or above: commands take --device, and default to the booted simulator.")
        }
        if let server = project.server {
            status["server"] = .object([
                "sessionId": .string(server.sessionId),
                "url": .string(server.url),
                "device": .string(server.device.name),
                "asleep": .bool(server.asleep),
                "pid": .number(Double(server.pid)),
            ])
        } else {
            status["server"] = .null
        }
        status["jobs"] = .array(runner.all.filter { !$0.collected || !$0.isFinished }.map { job in
            .object([
                "job": .string(job.id),
                "tool": .string(job.tool),
                "running": .bool(!job.isFinished),
                "elapsedSeconds": .number(Double(Int(job.elapsed))),
            ])
        })
        return .json(status)
    }

    private func screenshot(_ arguments: [String: JSONValue]) async throws -> MCPCallResult {
        let project = self.project
        let maxDimension = max(64, Int(arguments["maxDimension"]?.doubleValue ?? 1000))
        let requested = arguments["device"]?.stringValue ?? (project.explicitConfigPath != nil ? project.config?.simulator : nil)
        // A physical device's screen is not shown (see docs/physical-devices.md).
        let device = try await resolveDeviceToDrive(requested)
        let original = try await SimulatorScreenshotClient.png(deviceUDID: device.udid, display: arguments["display"]?.stringValue)
        let png = try SimulatorScreenshotClient.downscaled(pngData: original, maxDimension: maxDimension)
        let size = { (data: Data) -> String in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else { return "?" }
            return "\(width)×\(height)"
        }
        let scaled = png.count == original.count ? "" : ", scaled down from \(size(original))"
        return MCPCallResult(content: [
            .image(png, mimeType: "image/png"),
            .text("\(device.name): \(size(png)) px\(scaled)."),
        ])
    }

    private func serverStart(_ arguments: [String: JSONValue], context: MCPCallContext) async throws -> MCPCallResult {
        let project = self.project
        if let server = project.server {
            return .json(["started": .bool(false), "session": try Self.json(server)], notes: ["This project's server is already running."])
        }
        // Never takes the port from whoever holds it (`--no-reclaim`): it may
        // be another project's server.
        var command = ["serve", "--detach", "--json", "--no-reclaim"]
        if let path = project.explicitConfigPath { command.append("--config=\(path)") }
        if let app = arguments["app"]?.stringValue, !app.isEmpty { command.append("--app=\(app)") }
        if arguments["asleep"]?.boolValue == true { command.append("--asleep") }
        return try await run("server_start", command, in: project.directory, wait: waitBudget, context: context) { job in
            let result = MCPCommandTool.result(of: job, verdicts: false)
            guard !result.isError, let session = result.structured else { return result }
            return .json(["started": .bool(true), "session": .object(session)])
        }
    }

    private func serverStop(context: MCPCallContext) async throws -> MCPCallResult {
        let project = self.project
        guard let server = project.server else { return .error("No SimTool server is running for this project.") }
        return try await run("server_stop", ["kill", server.sessionId, "--json"], in: project.directory, wait: waitBudget, context: context) { job in
            MCPCommandTool.result(of: job, verdicts: false)
        }
    }

    private func logsFollow(_ arguments: [String: JSONValue]) async throws -> MCPCallResult {
        let project = self.project
        guard let server = project.server, let url = URL(string: server.api) else {
            return .error("No SimTool server is running for this project: start it with server_start, or read a few seconds of logs with logs_tail.")
        }
        let client = SimToolClient(baseURL: url)
        let limit = max(1, Int(arguments["limit"]?.doubleValue ?? 200))
        var since = arguments["since"]?.doubleValue.map { Int($0) }
        var started: JSONValue?
        if since == nil {
            let app = arguments["app"]?.stringValue ?? project.config?.bundleId
            let status = try await client.startLogCapture(app: app?.isEmpty == true ? nil : app, captureStdout: arguments["stdout"]?.boolValue ?? false)
            started = try Self.json(status)
            since = nil
        }
        let deadline = Date().addingTimeInterval(min(max(arguments["waitSeconds"]?.doubleValue ?? 0, 0), waitBudget))
        var payload = try await client.logCaptureEntries(since: since, limit: limit)
        while payload.entries.isEmpty, Date() < deadline, !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(500))
            payload = try await client.logCaptureEntries(since: since, limit: limit)
        }
        var object = try Self.json(payload).objectValue ?? [:]
        if let started { object["capture"] = started }
        return .json(object)
    }

    private struct Target {
        var id: String?
        var label: String?
        var text: String?

        var isEmpty: Bool { id == nil && label == nil && text == nil }

        var description: String {
            [id.map { "id \"\($0)\"" }, label.map { "label \"\($0)\"" }, text.map { "text \"\($0)\"" }].compactMap { $0 }.joined(separator: ", ")
        }

        /// A label matches spaces aside: a formatted number's no-break spaces
        /// read as the spaces the caller typed.
        func matches(_ node: [String: JSONValue]) -> Bool {
            if let id, node["id"]?.stringValue != id { return false }
            if let label, !AccessibilityText.equals(node["label"]?.stringValue, label) { return false }
            if let text {
                let fields = ["label", "value", "title"].compactMap { node[$0]?.stringValue }
                if !fields.contains(where: { AccessibilityText.contains($0, text) }) { return false }
            }
            return true
        }

        /// One element on screen: what it says and where it is. The same
        /// text at another place — a title on the screen a tap opened — is
        /// another element.
        static func key(_ node: [String: JSONValue]) -> String {
            let frame = node["frame"]?.arrayValue?.map(MCPCommandTool.plain).joined(separator: ",") ?? ""
            return (["id", "label", "value", "type"].map { node[$0].map(MCPCommandTool.plain) ?? "" } + [frame]).joined(separator: "|")
        }
    }

    private func axWait(_ arguments: [String: JSONValue], context: MCPCallContext) async throws -> MCPCallResult {
        let target = Target(id: arguments["id"]?.stringValue, label: arguments["label"]?.stringValue, text: arguments["text"]?.stringValue)
        return try await waitFor(target, gone: arguments["gone"]?.boolValue ?? false, timeout: arguments["timeout"]?.doubleValue, device: arguments["device"]?.stringValue, context: context)
    }

    /// What a read of the screen gave: the flat list of labeled nodes, or the
    /// failed command's answer to pass on.
    private enum ScreenRead {
        case nodes([[String: JSONValue]])
        case failed(MCPCallResult)
    }

    private func screenNodes(device: String?, project: MCPProject, timeout: TimeInterval, context: MCPCallContext) async throws -> ScreenRead {
        var command = ["ax", "tree", "--flat", "--labeled", "--json"]
        if let device = device ?? (project.explicitConfigPath != nil ? project.config?.simulator : nil) { command.append("--device=\(device)") }
        let (json, result) = try await runToEnd(command, directory: project.directory, timeout: timeout, context: context)
        if result.isError { return .failed(result) }
        return .nodes((json?.objectValue?["nodes"]?.arrayValue ?? []).compactMap(\.objectValue))
    }

    /// Waits for `target` — or for it to go. A node whose `Target.key` is in
    /// `seenBefore` does not count: it was there before the action waited on.
    private func waitFor(_ target: Target, gone: Bool, timeout: Double?, device: String?, seenBefore: Set<String> = [], context: MCPCallContext) async throws -> MCPCallResult {
        guard !target.isEmpty else { throw SimToolError("Name the element: `id`, `label` or `text`.") }
        let project = self.project
        let limit = min(max(timeout ?? 10, 0), waitBudget)
        let started = Date()
        var last: [[String: JSONValue]] = []
        repeat {
            switch try await screenNodes(device: device, project: project, timeout: max(limit, 20), context: context) {
            case .failed(let result): return result
            case .nodes(let nodes): last = nodes
            }
            let match = last.first { target.matches($0) && !seenBefore.contains(Target.key($0)) }
            let elapsed = Double(Int(Date().timeIntervalSince(started) * 10)) / 10
            if gone, last.first(where: target.matches) == nil {
                return .json(["gone": .bool(true), "elapsedSeconds": .number(elapsed)])
            }
            if !gone, let match {
                return .json(["found": .bool(true), "node": .object(match), "elapsedSeconds": .number(elapsed)])
            }
            if Task.isCancelled { return .error("Cancelled.") }
            try? await Task.sleep(for: .milliseconds(300))
        } while Date().timeIntervalSince(started) < limit
        let onScreen = last.prefix(60).map { node in
            ["id", "label", "value"].compactMap { key in node[key]?.stringValue.map { "\(key)=\($0)" } }.joined(separator: " ")
        }
        var message = "\(target.description) is \(gone ? "still on screen" : "not on screen") after \(Int(limit)) s."
        if !gone, last.contains(where: target.matches) {
            message = "Only what was on screen before the tap matches \(target.description) — nothing new appeared in \(Int(limit)) s. The tap may not have changed the screen; to wait for an element that stays, ax_wait."
        }
        return .json([
            gone ? "gone" : "found": .bool(false),
            "message": .string(message),
            "onScreen": .array(onScreen.map { .string($0) }),
        ], isError: true)
    }

    /// Taps, then waits for what the tap brings. What matched the wait before
    /// the tap is left out: a `waitText` of "Save" already on the screen being
    /// left would otherwise answer at once, before the next screen came.
    private func tapAndWait(_ arguments: [String: JSONValue], context: MCPCallContext) async throws -> MCPCallResult {
        let project = self.project
        let target = Target(id: arguments["waitId"]?.stringValue, label: arguments["waitLabel"]?.stringValue, text: arguments["waitText"]?.stringValue)
        guard !target.isEmpty else { throw SimToolError("Name the element to wait for: `waitId`, `waitLabel` or `waitText`.") }
        let gone = arguments["gone"]?.boolValue ?? false
        var seenBefore: Set<String> = []
        if !gone {
            switch try await screenNodes(device: arguments["device"]?.stringValue, project: project, timeout: 20, context: context) {
            case .failed(let result): return result
            case .nodes(let nodes): seenBefore = Set(nodes.filter(target.matches).map(Target.key))
            }
        }
        var tap = ["input", "tap", "--json"]
        for key in ["id", "label", "x", "y", "device"] {
            guard let value = arguments[key] else { continue }
            tap.append("--\(key)=\(MCPCommandTool.plain(value))")
        }
        if arguments["device"] == nil, project.explicitConfigPath != nil, let simulator = project.config?.simulator { tap.append("--device=\(simulator)") }
        let (tapped, tapResult) = try await runToEnd(tap, directory: project.directory, timeout: waitBudget, context: context)
        if tapResult.isError { return tapResult }
        var waited = try await waitFor(target, gone: gone, timeout: arguments["timeout"]?.doubleValue, device: arguments["device"]?.stringValue, seenBefore: seenBefore, context: context)
        var structured = waited.structured ?? [:]
        structured["tap"] = tapped ?? .object([:])
        waited.structured = structured
        waited.content = [.text(String(decoding: (try? JSON.compactEncoder.encode(JSONValue.object(structured))) ?? Data(), as: UTF8.self))]
        return waited
    }

    private func jobWait(_ arguments: [String: JSONValue], context: MCPCallContext) async throws -> MCPCallResult {
        guard let id = arguments["job"]?.stringValue, let job = runner.job(id) else {
            let known = runner.all.map(\.id).joined(separator: ", ")
            return .error("No job \(arguments["job"]?.stringValue ?? "named")\(known.isEmpty ? "." : " — this session has: \(known).")")
        }
        let wait = min(max(arguments["seconds"]?.doubleValue ?? waitBudget, 0), waitBudget)
        return await settle(job, wait: wait, context: context)
    }

    private func jobCancel(_ arguments: [String: JSONValue]) throws -> MCPCallResult {
        guard let id = arguments["job"]?.stringValue, let job = runner.job(id) else {
            return .error("No job \(arguments["job"]?.stringValue ?? "named").")
        }
        let running = !job.isFinished
        job.terminate()
        return .json(["job": .string(id), "stopped": .bool(running)], notes: running ? [] : ["It had already finished; job_wait has its answer."])
    }

    // MARK: - Schema helpers

    static func json<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSON.compactEncoder.encode(value))
    }
}

func objectSchema(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
    var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties), "additionalProperties": .bool(false)]
    if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
    return .object(schema)
}

func schemaString(_ description: String) -> JSONValue {
    .object(["type": .string("string"), "description": .string(description)])
}

func schemaInteger(_ description: String) -> JSONValue {
    .object(["type": .string("integer"), "description": .string(description)])
}

func schemaNumber(_ description: String) -> JSONValue {
    .object(["type": .string("number"), "description": .string(description)])
}

func schemaBoolean(_ description: String) -> JSONValue {
    .object(["type": .string("boolean"), "description": .string(description)])
}
