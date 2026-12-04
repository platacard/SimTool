import ArgumentParser
import Foundation
import SimToolCore
import SimToolMCP
import SimToolOperations

/// The tools `simtool mcp` served before they were declared in `SimToolMCP`,
/// still served: the CLI's commands, generated from the command tree and run
/// as the CLI with `--json`, and the two made-here tools that read the screen
/// through it. A declared tool of the same name shadows its bridged one
/// (`MCPToolRegistry.definitions`), so each area's work replaces the bridge
/// one tool at a time. Deleted with the commands themselves.
enum MCPLegacyBridge {
    /// Every tool the bridge can serve, as definitions: the curated commands
    /// are core, the rest are extended. `waitBudget` is the seconds a call
    /// waits, said in the descriptions.
    static func definitions(tree: IntrospectedCommand, waitBudget: TimeInterval) -> [MCPToolDefinition] {
        let curatedNames = Set(MCPCommandToolSpec.curated.map(\.name))
        let commands = MCPCommandToolSpec.specs(in: tree, allCommands: true).compactMap { spec in
            CommandIntrospection.command(at: spec.path, in: tree).map { MCPCommandTool(spec: spec, command: $0) }
        }
        return commands.map { $0.definition(exposure: curatedNames.contains($0.spec.name) ? .core : .extended) }
            + LegacyScreenTools.definitions(waitBudget: waitBudget)
    }
}

/// A command offered as a tool, and what about it the command tree cannot
/// say: the tool's name, its hints, the defaults that suit an agent, and
/// where the project's own data goes.
struct MCPCommandToolSpec {
    enum Extra {
        /// `app launch` takes a `profiles:` entry of the config by name.
        case launchProfile
        /// `mock` and `network events` talk to this project's server.
        case projectServer(required: Bool)
        /// `logs tail` scopes to the project's app unless told otherwise.
        case projectApp
        /// `open` names one of the config's deeplinks.
        case deeplinkName
        /// `test run` lists the project's tests.
        case projectTests
        /// `app launch` arms the app's loggers to report to the project's
        /// server when it runs: `network events` and mocks see nothing otherwise.
        case appLoggers
    }

    var path: [String]
    var name: String
    var annotations: MCPToolAnnotations?
    /// Parameters not offered: they make no sense through a tool call.
    var hidden: Set<String> = []
    /// What an absent parameter means through a tool, where it differs from the CLI.
    var defaults: [String: JSONValue] = [:]
    /// Exit codes 1–3 with a JSON report are verdicts (`test run`), not failures.
    var exitCodesAreVerdicts = false
    /// Offers `waitSeconds`: the command may take minutes (a build).
    var mayRunLong = false
    var extras: [Extra] = []

    init(
        _ path: [String],
        name: String? = nil,
        annotations: MCPToolAnnotations? = nil,
        hidden: Set<String> = [],
        defaults: [String: JSONValue] = [:],
        exitCodesAreVerdicts: Bool = false,
        mayRunLong: Bool = false,
        extras: [Extra] = []
    ) {
        self.path = path
        self.name = name ?? path.joined(separator: "_").replacingOccurrences(of: "-", with: "_")
        self.annotations = annotations
        self.hidden = hidden
        self.defaults = defaults
        self.exitCodesAreVerdicts = exitCodesAreVerdicts
        self.mayRunLong = mayRunLong
        self.extras = extras
    }

    /// The commands agents use most, offered by default.
    static let curated: [MCPCommandToolSpec] = [
        .init(["devices"], annotations: .reads),
        .init(["sessions"], annotations: .reads),
        .init(["app", "launch"], annotations: .acts, mayRunLong: true, extras: [.launchProfile, .appLoggers]),
        .init(["input", "tap"], annotations: .acts),
        .init(["input", "long-press"], annotations: .acts),
        .init(["input", "type"], annotations: .acts),
        // Standard input is the client's channel: text comes as `text`.
        .init(["input", "paste"], annotations: .acts, hidden: ["stdin"]),
        .init(["input", "swipe"], annotations: .acts),
        .init(["input", "scroll"], annotations: .acts),
        .init(["input", "button"], annotations: .acts),
        .init(["input", "keyboard"], annotations: .acts),
        // The flat list of labeled nodes is what an agent reads; the nested
        // tree with AXe's raw payload runs to hundreds of kilobytes.
        .init(["ax", "tree"], annotations: .reads, hidden: ["raw"], defaults: ["flat": .bool(true), "labeled": .bool(true)]),
        .init(["ax", "find"], annotations: .reads, hidden: ["raw"]),
        .init(["logs", "tail"], annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: false), extras: [.projectApp]),
        // Fifteen calls with their bodies are tens of kilobytes: the brief list
        // finds the call, `method` with `brief: false` reads it whole.
        .init(["network", "events"], annotations: .reads, defaults: ["brief": .bool(true)], extras: [.projectServer(required: false)]),
        .init(["mock", "set"], annotations: .acts, extras: [.projectServer(required: true)]),
        .init(["mock", "list"], annotations: .reads, extras: [.projectServer(required: true)]),
        .init(["mock", "remove"], annotations: .acts, extras: [.projectServer(required: true)]),
        .init(["mock", "clear"], annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: true, openWorld: false), extras: [.projectServer(required: true)]),
        .init(["test", "run"], annotations: .acts, exitCodesAreVerdicts: true, mayRunLong: true, extras: [.projectTests]),
        .init(["test", "list"], annotations: .reads),
        .init(["open"], name: "deeplink_open", annotations: .acts, extras: [.deeplinkName]),
    ]

    /// Commands `--all-commands` still leaves out: they serve in the
    /// foreground until stopped, ask a person, or write the project's files —
    /// `server_start` and `server_stop` cover the server.
    static let neverOffered: Set<[String]> = [
        ["serve"], ["run"], ["interactive"], ["mcp"], ["duo-render"], ["init"], ["checksum"], ["help"],
    ]

    /// The curated tools, plus — with `allCommands` — every other command.
    static func specs(in tree: IntrospectedCommand, allCommands: Bool) -> [MCPCommandToolSpec] {
        guard allCommands else { return curated }
        let curatedPaths = Set(curated.map(\.path))
        let rest = CommandIntrospection.leaves(of: tree)
            .filter { $0.shouldDisplay && !$0.path.isEmpty && !curatedPaths.contains($0.path) && !neverOffered.contains($0.path) && !neverOffered.contains([$0.path[0]]) }
            .map { MCPCommandToolSpec($0.path) }
        return curated + rest
    }
}

/// A command and its spec: the tool `tools/list` shows, and the argv a call becomes.
struct MCPCommandTool {
    var spec: MCPCommandToolSpec
    var command: IntrospectedCommand

    /// Parameters a call may set, in the command's own order.
    var parameters: [CommandParameter] {
        command.parameters.filter { !$0.isHidden && $0.cliName != "json" && !spec.hidden.contains($0.name) }
    }

    private func has(_ matches: (MCPCommandToolSpec.Extra) -> Bool) -> Bool {
        spec.extras.contains(where: matches)
    }

    /// The tool as a definition: its schema, rendered against the project,
    /// and a `run` that starts the command as a process.
    func definition(exposure: MCPToolDefinition.Exposure) -> MCPToolDefinition {
        let tool = self
        var parameters = self.parameters.map { tool.parameter($0) }
        for extra in spec.extras {
            switch extra {
            case .launchProfile:
                parameters.append(MCPParameter(
                    name: "profile",
                    kind: .string,
                    help: "",
                    projectHelp: { Self.profileHelp($0.config?.profiles ?? []) },
                    projectChoices: { $0.config?.profiles.map(\.name) }
                ))
                parameters.append(.keyValues("vars", "Values for the ${VAR} references in the profile; the server's environment supplies the rest."))
            case .deeplinkName:
                // Without a name the CLI asks a person.
                if let index = parameters.firstIndex(where: { $0.name == "name" }) { parameters[index].required = true }
            default:
                break
            }
        }
        return MCPToolDefinition(
            name: spec.name,
            title: "simtool " + spec.path.joined(separator: " "),
            summary: command.abstract,
            details: command.discussion,
            annotations: spec.annotations ?? MCPToolAnnotations(),
            exposure: exposure,
            longRunning: spec.mayRunLong,
            parameters: parameters,
            projectNotes: { project in tool.notes(project: project) },
            run: { arguments, context in
                try await tool.run(arguments, context)
            }
        )
    }

    private func notes(project: ProjectContext) -> [String] {
        var notes: [String] = []
        if has({ if case .projectServer = $0 { return true } else { return false } }) {
            notes.append(project.server.map { "Talks to this project's SimTool server at \($0.url)." }
                ?? "Talks to this project's SimTool server, which is not running: start it with server_start.")
        }
        if has({ if case .appLoggers = $0 { return true } else { return false } }) {
            notes.append(project.server.map { "The launch arms the app's SimTool network and state loggers to report to this project's server at \($0.url) — what network_events and mock_* need; pass `server: \"\"` to launch without them." }
                ?? "This project's SimTool server is not running, so the app's network and state loggers stay off: server_start first for network_events and mock_*.")
        }
        if spec.exitCodesAreVerdicts {
            notes.append("The JSON report's `verdict` is the answer — satisfied, unsatisfied, inconclusive or infra; a verdict other than satisfied is not a failed call.")
        }
        notes.append("Runs `simtool \(spec.path.joined(separator: " "))\(command.takesJSON ? " --json" : "")` in the project's directory.")
        return notes
    }

    private func parameter(_ parameter: CommandParameter) -> MCPParameter {
        var kind: MCPParameter.Kind
        switch parameter.valueType {
        case .string: kind = .string
        case .integer: kind = .integer
        case .number: kind = .number
        case .boolean: kind = .boolean
        }
        if parameter.isRepeating || parameter.kind == .postTerminator {
            kind = parameter.valueType == .number ? .numbers : .strings
        } else if kind == .string, ["body", "matchBody"].contains(parameter.name) {
            // A JSON body may come as JSON itself.
            kind = .json
        }
        var help = parameter.help
        if help.isEmpty, parameter.name == "device" {
            help = "Simulator UDID or name, or a physical iPhone or iPad's (devices lists them). Defaults to `simulator:` from .simtool/config.yml, else the booted simulator."
        }
        var defaultValue: JSONValue?
        if let given = spec.defaults[parameter.name] {
            defaultValue = given
        } else if let text = parameter.defaultValue, parameter.kind != .flag, !(parameter.isRepeating || parameter.kind == .postTerminator) {
            defaultValue = Self.typed(text, as: parameter.valueType)
        }
        let spec = self.spec
        let name = parameter.name
        let result = MCPParameter(
            name: name,
            kind: kind,
            help: help,
            required: !parameter.isOptional && !parameter.isRepeating && parameter.kind != .flag && spec.defaults[name] == nil,
            defaultValue: defaultValue,
            choices: parameter.allowedValues,
            projectHelp: { project in Self.projectHelp(for: name, spec: spec, project: project) },
            projectChoices: { project in
                guard name == "name", spec.extras.contains(where: { if case .deeplinkName = $0 { return true } else { return false } }),
                      let deeplinks = project.config?.deeplinks, !deeplinks.isEmpty else { return nil }
                return deeplinks.map(\.name)
            }
        )
        return result
    }

    /// What the project fills in when a call leaves `name` out, or offers, said in its description.
    private static func projectHelp(for name: String, spec: MCPCommandToolSpec, project: ProjectContext) -> String? {
        var parts: [String] = []
        let isDeeplink = spec.extras.contains(where: { if case .deeplinkName = $0 { return true } else { return false } })
        let isTests = spec.extras.contains(where: { if case .projectTests = $0 { return true } else { return false } })
        if let config = project.config {
            if name == "device" { parts.append("This project's: \(config.simulator).") }
            if name == "app", spec.extras.contains(where: { if case .projectApp = $0 { return true } else { return false } }) {
                parts.append("Defaults to this project's app, \(config.bundleId); pass \"\" for every process.")
            }
            if name == "server", spec.extras.contains(where: { if case .appLoggers = $0 { return true } else { return false } }) {
                parts.append(project.server.map { "Defaults to this project's running server, \($0.url); \"\" launches without the loggers." }
                    ?? "This project's server is not running: without one the loggers stay off.")
            }
        }
        if name == "name", isDeeplink {
            let deeplinks = project.config?.deeplinks ?? []
            parts.append(deeplinks.isEmpty
                ? "This project's config has no `deeplinks:`."
                : "This project's deeplinks: " + deeplinks.map { "\($0.name) — \($0.url)" }.joined(separator: "; ") + ".")
        }
        if name == "test", isTests, !project.tests.isEmpty {
            let shown = project.tests.prefix(40)
            parts.append("This project's tests: " + shown.joined(separator: ", ") + (project.tests.count > shown.count ? ", …" : "") + ".")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func profileHelp(_ profiles: [LaunchProfile]) -> String {
        guard !profiles.isEmpty else {
            return "A launch profile from `profiles:` in .simtool/config.yml — this project defines none."
        }
        let listed = profiles.map { profile in
            let arguments = profile.arguments.isEmpty ? "" : " " + profile.arguments.joined(separator: " ")
            let deeplink = profile.deeplink.map { ", then opens \($0)" } ?? ""
            return "\(profile.name):\(arguments.isEmpty ? " no arguments" : arguments)\(profile.environment.isEmpty ? "" : " + environment \(profile.environment.keys.sorted().joined(separator: ", "))")\(deeplink)"
        }
        return "A launch profile from .simtool/config.yml: its arguments go before `launchArguments`, its environment under `env`, its deeplink opens once the app runs. " + listed.joined(separator: "; ") + "."
    }

    static func typed(_ text: String, as type: CommandParameter.ValueType) -> JSONValue {
        switch type {
        case .integer, .number: return Double(text).map { .number($0) } ?? .string(text)
        case .boolean: return .bool(text == "true")
        case .string: return .string(text)
        }
    }

    // MARK: - Running

    private func run(_ arguments: MCPArguments, _ context: MCPToolContext) async throws -> MCPToolOutput {
        let invocation = try self.invocation(arguments.values, project: context.project)
        let finished = try await LegacyCommand.run(
            executable: context.operation.executable,
            arguments: invocation.arguments,
            directory: context.project.directory,
            progress: context.progress
        )
        let output = try Self.output(of: finished, verdicts: spec.exitCodesAreVerdicts)
        guard let deeplink = invocation.deeplinkAfterLaunch, finished.status == 0,
              case .payload(let payload, _, _) = output,
              let udid = (payload as? JSONValue)?.objectValue?["device"]?.objectValue?["udid"]?.stringValue else { return output }
        // The profile's deeplink, once the app runs.
        do {
            let opened = try await ProcessRunner.runXcrun(["simctl", "openurl", udid, deeplink])
            context.note(opened.status == 0 ? "Opened the profile's deeplink \(deeplink)." : "The profile's deeplink \(deeplink) did not open: \(opened.stderrString)")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            context.note("The profile's deeplink \(deeplink) did not open: \(error.localizedDescription)")
        }
        return output
    }

    // MARK: - Arguments

    /// A launch profile's deeplink, opened after the launch.
    struct Invocation: Equatable {
        var arguments: [String]
        var deeplinkAfterLaunch: String?
    }

    /// The argv a call becomes: `[path…, --option=value…, --json, --, positional…]`.
    /// Options go as `--name=value`, so a value that starts with a dash is
    /// not read as an option; positionals after `--` for the same reason.
    func invocation(_ given: [String: JSONValue], project: ProjectContext, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Invocation {
        let parameters = self.parameters
        var values: [String: JSONValue] = [:]
        var synthetic: [String: JSONValue] = [:]
        let syntheticNames: Set<String> = spec.extras.contains { if case .launchProfile = $0 { return true } else { return false } }
            ? ["profile", "vars", MCPToolDefinition.waitParameter] : [MCPToolDefinition.waitParameter]
        for (key, value) in given {
            if syntheticNames.contains(key) { synthetic[key] = value; continue }
            let name = CommandIntrospection.camelCase(key)
            guard parameters.contains(where: { $0.name == name }) else {
                let known = (parameters.map(\.name) + syntheticNames.filter { $0 != MCPToolDefinition.waitParameter || spec.mayRunLong }.sorted()).joined(separator: ", ")
                throw SimToolError("\(spec.name) has no parameter `\(key)`. It takes: \(known.isEmpty ? "nothing" : known).")
            }
            if case .null = value { continue }
            values[name] = value
        }
        for (name, value) in spec.defaults where values[name] == nil { values[name] = value }
        try injectProjectDefaults(into: &values, parameters: parameters, project: project)

        var deeplink: String?
        if let profileName = synthetic["profile"]?.stringValue, !profileName.isEmpty {
            guard let config = project.config else { throw SimToolError("No .simtool/config.yml here, so no launch profiles.") }
            let profile = try config.profile(named: profileName)
            var variables = environment
            for (key, value) in synthetic["vars"]?.objectValue ?? [:] { variables[key] = Self.plain(value) }
            let launch = try ResolvedLaunch(profile: profile.name, arguments: profile.arguments, environment: profile.environment, deeplink: profile.deeplink)
                .resolvingVariables(using: variables, context: "Launch profile '\(profile.name)'")
            let profileEnvironment = launch.environment.keys.sorted().map { JSONValue.string("\($0)=\(launch.environment[$0] ?? "")") }
            values["env"] = .array(profileEnvironment + Self.list(values["env"]))
            values["launchArguments"] = .array(launch.arguments.map { .string($0) } + Self.list(values["launchArguments"]))
            deeplink = launch.deeplink
        }

        var arguments = spec.path
        for parameter in parameters where parameter.kind == .flag || parameter.kind == .option {
            guard let value = values[parameter.name], let cliName = parameter.cliName else { continue }
            if parameter.kind == .flag {
                if try Self.bool(value, parameter: parameter) { arguments.append("--" + cliName) }
                continue
            }
            for item in try Self.items(value, parameter: parameter) {
                arguments.append("--\(cliName)=\(try Self.text(item, parameter: parameter))")
            }
        }
        if command.takesJSON { arguments.append("--json") }
        let positional = parameters.filter { $0.kind == .positional }
        let terminated = parameters.first { $0.kind == .postTerminator }
        var positionalValues: [String] = []
        for parameter in positional {
            guard let value = values[parameter.name] else { continue }
            for item in try Self.items(value, parameter: parameter) {
                positionalValues.append(try Self.text(item, parameter: parameter))
            }
        }
        if let terminated {
            arguments += positionalValues
            let rest = try values[terminated.name].map { try Self.items($0, parameter: terminated).map { try Self.text($0, parameter: terminated) } } ?? []
            if !rest.isEmpty { arguments += ["--"] + rest }
        } else if !positionalValues.isEmpty {
            arguments += ["--"] + positionalValues
        }
        return Invocation(arguments: arguments, deeplinkAfterLaunch: deeplink)
    }

    private func injectProjectDefaults(into values: inout [String: JSONValue], parameters: [CommandParameter], project: ProjectContext) throws {
        let names = Set(parameters.map(\.name))
        // A config named with --config is not where commands look for one:
        // what they would have read from it is passed to them.
        if project.explicitConfigPath != nil, let config = project.config {
            if names.contains("config"), values["config"] == nil { values["config"] = .string(config.sourcePath) }
            if names.contains("device"), values["device"] == nil { values["device"] = .string(config.simulator) }
        }
        for extra in spec.extras {
            switch extra {
            case .projectServer(let required):
                guard values["server"] == nil, values["host"] == nil, values["port"] == nil else { continue }
                if let server = project.server {
                    values["server"] = .string(server.url)
                } else if required, project.config != nil {
                    throw SimToolError("No SimTool server is running for this project: start it with server_start, or pass `server`.")
                } else if !required, names.contains("app"), values["app"] == nil, let config = project.config {
                    // No server: the app's own container still has what its logger wrote.
                    values["app"] = .string(config.bundleId)
                }
            case .projectApp:
                if values["app"] == nil, let config = project.config { values["app"] = .string(config.bundleId) }
                if values["app"]?.stringValue == "" { values.removeValue(forKey: "app") }
            case .appLoggers:
                if names.contains("server"), values["server"] == nil, let server = project.server {
                    values["server"] = .string(server.url)
                }
            default:
                break
            }
        }
    }

    private static func list(_ value: JSONValue?) -> [JSONValue] {
        guard let value else { return [] }
        return value.arrayValue ?? [value]
    }

    private static func items(_ value: JSONValue, parameter: CommandParameter) throws -> [JSONValue] {
        guard parameter.isRepeating || parameter.kind == .postTerminator else {
            if value.arrayValue != nil { throw SimToolError("`\(parameter.name)` takes one value, not a list.") }
            return [value]
        }
        if let array = value.arrayValue { return array }
        // KEY=VALUE options read naturally as an object.
        if let object = value.objectValue {
            return object.keys.sorted().map { .string("\($0)=\(object[$0].map(plain) ?? "")") }
        }
        return [value]
    }

    /// A scalar as a person would write it on the command line: 3, not 3.0.
    static func plain(_ value: JSONValue) -> String {
        if case .number(let number) = value, number.rounded() == number, abs(number) < 1e15 { return String(Int(number)) }
        return value.stringValue ?? ""
    }

    private static func bool(_ value: JSONValue, parameter: CommandParameter) throws -> Bool {
        if let bool = value.boolValue { return bool }
        if let text = value.stringValue?.lowercased(), ["true", "false"].contains(text) { return text == "true" }
        throw SimToolError("`\(parameter.name)` is true or false.")
    }

    private static func text(_ value: JSONValue, parameter: CommandParameter) throws -> String {
        switch (parameter.valueType, value) {
        case (.integer, .number(let number)):
            guard number.rounded() == number else { throw SimToolError("`\(parameter.name)` is a whole number, not \(number).") }
            return String(Int(number))
        case (.number, .number(let number)):
            return number.rounded() == number && abs(number) < 1e15 ? String(Int(number)) : String(number)
        case (.integer, .string(let text)), (.number, .string(let text)):
            guard Double(text) != nil else { throw SimToolError("`\(parameter.name)` is a number, not \"\(text)\".") }
            return text
        case (_, .string(let text)):
            return text
        case (_, .number(let number)):
            return number.rounded() == number && abs(number) < 1e15 ? String(Int(number)) : String(number)
        case (_, .bool(let bool)):
            return bool ? "true" : "false"
        case (_, .object), (_, .array):
            // A JSON body (`mock set --body`) may come as JSON itself.
            return String(decoding: (try? JSON.compactEncoder.encode(value)) ?? Data(), as: UTF8.self)
        case (_, .null):
            return ""
        }
    }

    // MARK: - Answers

    /// What a finished command answers: its JSON as the payload, the notes it
    /// wrote to stderr, and whether it failed.
    static func output(of finished: LegacyCommandOutput, verdicts: Bool) throws -> MCPToolOutput {
        let stdout = String(decoding: finished.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let status = finished.status
        let lines = finished.stderrLines
        let parsed = stdout.isEmpty ? nil : try? JSONDecoder().decode(JSONValue.self, from: Data(stdout.utf8))
        let failed = status != 0 && !(verdicts && (1 ... 3).contains(status) && parsed?.objectValue != nil)
        let command = "simtool " + finished.arguments.prefix { !$0.hasPrefix("-") }.joined(separator: " ")
        if let parsed {
            var notes = Array(lines.suffix(20))
            if status != 0 { notes.append("\(command) exited with status \(status).") }
            return .payload(JSONValue.object(parsed.objectValue ?? ["result": parsed]), notes: notes, isError: failed)
        }
        if failed {
            let detail = (lines.suffix(40) + (stdout.isEmpty ? [] : [stdout])).joined(separator: "\n")
            throw SimToolError("\(command) exited with status \(status).\(detail.isEmpty ? "" : "\n" + detail)")
        }
        let notes = lines.suffix(20).joined(separator: "\n")
        let text = stdout.isEmpty ? "ok" : stdout
        return .text(notes.isEmpty ? text : text + "\n" + notes)
    }
}

// MARK: - Running a command as a process

/// What a finished command left.
struct LegacyCommandOutput {
    var arguments: [String]
    var stdout: Data
    var stderrLines: [String]
    var status: Int32
}

/// `simtool <arguments> --json` as a process of its own — the CLI exactly as
/// a person runs it. Its stdout is the answer; its stderr, line by line, is
/// how it is going. Cancelling the task terminates it — SIGTERM, which a
/// SimTool command answers by stopping what it started, a build's xcodebuild
/// included — then SIGKILL after ten seconds.
enum LegacyCommand {
    static func run(
        executable: URL,
        arguments: [String],
        directory: URL?,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> LegacyCommandOutput {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        var environment = ProcessInfo.processInfo.environment
        environment["NO_COLOR"] = "1"
        process.environment = environment
        // The server's stdin is the client's channel: nothing it starts may read it.
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors

        let state = State(progress: progress)
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            state.appendOutput(data)
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            state.appendError(data)
        }
        process.terminationHandler = { process in
            state.exited(process.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            throw SimToolError("Could not start \(executable.path): \(error.localizedDescription)")
        }
        await withTaskCancellationHandler {
            while !state.isFinished {
                try? await Task.sleep(for: .milliseconds(50))
            }
        } onCancel: {
            terminate(process)
        }
        try Task.checkCancellation()
        return LegacyCommandOutput(arguments: arguments, stdout: state.stdout, stderrLines: state.stderrLines, status: state.status ?? -1)
    }

    /// Runs a command to the end — for the steps of a tool made here, which
    /// are short — and answers with its JSON.
    static func runToEnd(
        _ arguments: [String],
        context: MCPToolContext,
        timeout: TimeInterval
    ) async throws -> (json: JSONValue?, output: LegacyCommandOutput) {
        let executable = context.operation.executable
        let directory = context.project.directory
        let progress = context.progress
        let finished: LegacyCommandOutput? = try await withThrowingTaskGroup(of: LegacyCommandOutput?.self) { group in
            group.addTask { try await run(executable: executable, arguments: arguments, directory: directory, progress: progress) }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        guard let finished else { throw SimToolError("simtool \(arguments.joined(separator: " ")) did not finish in \(Int(timeout)) s.") }
        let text = String(decoding: finished.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (text.isEmpty ? nil : try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)), finished)
    }

    private static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    /// A line without the terminal's colours and cursor moves.
    static func plain(_ line: String) -> String {
        line.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private let progress: @Sendable (String) -> Void
        private var output = Data()
        private var errorLines: [String] = []
        private var partialError = Data()
        private var stdoutClosed = false
        private var stderrClosed = false
        private var exitStatus: Int32?
        private var exitedAt: Date?

        static let keptErrorLines = 400

        init(progress: @escaping @Sendable (String) -> Void) {
            self.progress = progress
        }

        var stdout: Data { lock.withLock { output } }
        var stderrLines: [String] { lock.withLock { errorLines } }
        var status: Int32? { lock.withLock { exitStatus } }

        /// Exited, and its output read to the end — or the end is two seconds
        /// late: something it started may hold the pipes open.
        var isFinished: Bool {
            lock.withLock {
                guard exitStatus != nil, let exitedAt else { return false }
                return (stdoutClosed && stderrClosed) || Date().timeIntervalSince(exitedAt) > 2
            }
        }

        func appendOutput(_ data: Data) {
            lock.withLock {
                if data.isEmpty { stdoutClosed = true } else { output.append(data) }
            }
        }

        func appendError(_ data: Data) {
            var complete: [String] = []
            lock.withLock {
                if data.isEmpty {
                    stderrClosed = true
                    if !partialError.isEmpty { complete.append(String(decoding: partialError, as: UTF8.self)) }
                    partialError.removeAll()
                } else {
                    partialError.append(data)
                    while let newline = partialError.firstIndex(of: UInt8(ascii: "\n")) {
                        complete.append(String(decoding: partialError[partialError.startIndex ..< newline], as: UTF8.self))
                        partialError.removeSubrange(partialError.startIndex ... newline)
                    }
                }
                complete = complete.map(LegacyCommand.plain).filter { !$0.isEmpty }
                errorLines.append(contentsOf: complete)
                if errorLines.count > Self.keptErrorLines { errorLines.removeFirst(errorLines.count - Self.keptErrorLines) }
            }
            complete.forEach(progress)
        }

        func exited(_ code: Int32) {
            lock.withLock {
                exitStatus = code
                exitedAt = Date()
            }
        }
    }
}

// MARK: - The tools made here that read the screen through the CLI

/// `ax_wait` and `tap_and_wait`: read the screen with `ax tree`, tap with
/// `input tap`, as processes. The screen area replaces them in-process.
enum LegacyScreenTools {
    static func definitions(waitBudget: TimeInterval) -> [MCPToolDefinition] {
        let target: [MCPParameter] = [
            .string("id", "Accessibility identifier."),
            .string("label", "Accessibility label."),
            .string("text", "Text in a label, value or title, case-insensitive."),
        ]
        let timeout = MCPParameter.number("timeout", "Seconds to wait (default 10, at most \(Int(waitBudget))).")
        return [
            MCPToolDefinition(
                name: "ax_wait",
                title: "Wait for an element",
                summary: "Waits until an element is on screen — or, with `gone`, until it is not — by reading the accessibility tree again and again. Name it by `id`, `label` or `text`. Answers with the element and its frame in screen points, or fails with what is on screen.",
                annotations: .reads,
                parameters: target + [.flag("gone", "Wait for the element to disappear instead."), timeout, .device],
                run: { arguments, context in
                    let target = Target(id: arguments.string("id"), label: arguments.string("label"), text: arguments.string("text"))
                    return try await waitFor(target, gone: arguments.bool("gone") ?? false, timeout: arguments.double("timeout"), device: arguments.string("device"), context: context)
                }
            ),
            MCPToolDefinition(
                name: "tap_and_wait",
                title: "Tap, then wait for an element",
                summary: "input_tap and then ax_wait in one call: tap an element (`id`, `label`) or a point (`x`, `y`), then wait for the element the tap should bring (`waitId`, `waitLabel`, `waitText`), or for one to go (`gone`). What already matched before the tap does not count — the wait is for something new; for an element that stays, ax_wait.",
                annotations: .acts,
                parameters: [
                    .string("id", "Accessibility identifier to tap."),
                    .string("label", "Accessibility label to tap."),
                    .number("x", "X to tap, in screen points."),
                    .number("y", "Y to tap, in screen points."),
                    .string("waitId", "Accessibility identifier to wait for."),
                    .string("waitLabel", "Accessibility label to wait for."),
                    .string("waitText", "Text to wait for in a label, value or title."),
                    .flag("gone", "Wait for that element to disappear instead."),
                    timeout,
                    .device,
                ],
                run: { arguments, context in try await tapAndWait(arguments, context: context) }
            ),
        ]
    }

    struct Target {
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
            let frame = node["frame"]?.arrayValue?.map(MCPArguments.plain).joined(separator: ",") ?? ""
            return (["id", "label", "value", "type"].map { node[$0].map(MCPArguments.plain) ?? "" } + [frame]).joined(separator: "|")
        }
    }

    /// What a read of the screen gave: the flat list of labeled nodes, or the
    /// failed command's answer to pass on.
    private enum ScreenRead {
        case nodes([[String: JSONValue]])
        case failed(MCPToolOutput)
    }

    private static func screenNodes(device: String?, timeout: TimeInterval, context: MCPToolContext) async throws -> ScreenRead {
        var command = ["ax", "tree", "--flat", "--labeled", "--json"]
        if let device = device ?? context.project.config?.simulator { command.append("--device=\(device)") }
        let (json, finished) = try await LegacyCommand.runToEnd(command, context: context, timeout: timeout)
        let output = try MCPCommandTool.output(of: finished, verdicts: false)
        if case .payload(_, _, true) = output { return .failed(output) }
        return .nodes((json?.objectValue?["nodes"]?.arrayValue ?? []).compactMap(\.objectValue))
    }

    private struct Waited {
        var structured: [String: JSONValue]
        var isError: Bool
    }

    private enum WaitOutcome {
        case waited(Waited)
        case failed(MCPToolOutput)
    }

    private static func waitFor(_ target: Target, gone: Bool, timeout: Double?, device: String?, seenBefore: Set<String> = [], context: MCPToolContext) async throws -> MCPToolOutput {
        switch try await wait(target, gone: gone, timeout: timeout, device: device, seenBefore: seenBefore, context: context) {
        case .failed(let output): return output
        case .waited(let waited): return .payload(JSONValue.object(waited.structured), isError: waited.isError)
        }
    }

    /// Waits for `target` — or for it to go. A node whose `Target.key` is in
    /// `seenBefore` does not count: it was there before the action waited on.
    private static func wait(_ target: Target, gone: Bool, timeout: Double?, device: String?, seenBefore: Set<String>, context: MCPToolContext) async throws -> WaitOutcome {
        guard !target.isEmpty else { throw SimToolError("Name the element: `id`, `label` or `text`.") }
        let limit = min(max(timeout ?? 10, 0), context.waitBudget)
        let started = Date()
        var last: [[String: JSONValue]] = []
        repeat {
            switch try await screenNodes(device: device, timeout: max(limit, 20), context: context) {
            case .failed(let output): return .failed(output)
            case .nodes(let nodes): last = nodes
            }
            let match = last.first { target.matches($0) && !seenBefore.contains(Target.key($0)) }
            let elapsed = Double(Int(Date().timeIntervalSince(started) * 10)) / 10
            if gone, last.first(where: target.matches) == nil {
                return .waited(Waited(structured: ["gone": .bool(true), "elapsedSeconds": .number(elapsed)], isError: false))
            }
            if !gone, let match {
                return .waited(Waited(structured: ["found": .bool(true), "node": .object(match), "elapsedSeconds": .number(elapsed)], isError: false))
            }
            try Task.checkCancellation()
            try? await Task.sleep(for: .milliseconds(300))
        } while Date().timeIntervalSince(started) < limit
        let onScreen = last.prefix(60).map { node in
            ["id", "label", "value"].compactMap { key in node[key]?.stringValue.map { "\(key)=\($0)" } }.joined(separator: " ")
        }
        var message = "\(target.description) is \(gone ? "still on screen" : "not on screen") after \(Int(limit)) s."
        if !gone, last.contains(where: target.matches) {
            message = "Only what was on screen before the tap matches \(target.description) — nothing new appeared in \(Int(limit)) s. The tap may not have changed the screen; to wait for an element that stays, ax_wait."
        }
        return .waited(Waited(structured: [
            gone ? "gone" : "found": .bool(false),
            "message": .string(message),
            "onScreen": .array(onScreen.map { .string($0) }),
        ], isError: true))
    }

    /// Taps, then waits for what the tap brings. What matched the wait before
    /// the tap is left out: a `waitText` of "Save" already on the screen being
    /// left would otherwise answer at once, before the next screen came.
    private static func tapAndWait(_ arguments: MCPArguments, context: MCPToolContext) async throws -> MCPToolOutput {
        let target = Target(id: arguments.string("waitId"), label: arguments.string("waitLabel"), text: arguments.string("waitText"))
        guard !target.isEmpty else { throw SimToolError("Name the element to wait for: `waitId`, `waitLabel` or `waitText`.") }
        let gone = arguments.bool("gone") ?? false
        var seenBefore: Set<String> = []
        if !gone {
            switch try await screenNodes(device: arguments.string("device"), timeout: 20, context: context) {
            case .failed(let output): return output
            case .nodes(let nodes): seenBefore = Set(nodes.filter(target.matches).map(Target.key))
            }
        }
        var tap = ["input", "tap", "--json"]
        for key in ["id", "label", "x", "y", "device"] {
            guard let value = arguments.values[key] else { continue }
            tap.append("--\(key)=\(MCPArguments.plain(value))")
        }
        if arguments.values["device"] == nil, let simulator = context.project.config?.simulator { tap.append("--device=\(simulator)") }
        let (tapped, tapFinished) = try await LegacyCommand.runToEnd(tap, context: context, timeout: context.waitBudget)
        let tapOutput = try MCPCommandTool.output(of: tapFinished, verdicts: false)
        if case .payload(_, _, true) = tapOutput { return tapOutput }
        let outcome = try await wait(target, gone: gone, timeout: arguments.double("timeout"), device: arguments.string("device"), seenBefore: seenBefore, context: context)
        switch outcome {
        case .failed(let output): return output
        case .waited(var waited):
            waited.structured["tap"] = tapped ?? .object([:])
            return .payload(JSONValue.object(waited.structured), isError: waited.isError)
        }
    }
}
