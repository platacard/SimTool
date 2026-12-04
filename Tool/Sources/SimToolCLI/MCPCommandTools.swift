import Foundation
import SimToolCore

/// What `simtool mcp` knows of the project it serves, read again for every
/// `tools/list` and every call: the config only ever read, never written.
struct MCPProject {
    var config: ProjectConfig?
    /// Why the config found could not be read; nil when it loaded or there is none.
    var configError: String?
    /// The `--config` the server was started with, passed on to commands that take one.
    var explicitConfigPath: String?
    /// Where commands run: the project's root, so they find its config as a
    /// person running them there would.
    var directory: URL
    /// This project's running server, when there is one.
    var server: SessionInfo?
    /// YAML tests under `.simtool/tests`, relative to `directory`.
    var tests: [String]

    static func load(explicitConfig: String?, directory: URL) -> MCPProject {
        var config: ProjectConfig?
        var configError: String?
        do {
            config = try ProjectConfigLoader.loadIfPresent(explicitPath: explicitConfig, startDirectory: directory)
        } catch {
            configError = (error as? SimToolError)?.message ?? error.localizedDescription
        }
        let root = config.map { URL(fileURLWithPath: $0.projectRoot) } ?? directory
        let sessions = (try? SessionStore.shared.list()) ?? []
        let server = TestCommand.ServerOptions.reusableSession(from: sessions, projectRoot: config?.projectRoot)
        return MCPProject(
            config: config,
            configError: configError,
            explicitConfigPath: explicitConfig,
            directory: root,
            server: config == nil && explicitConfig == nil ? nil : server,
            tests: config.map { Self.tests(in: SimToolDirectory.testsDirectory(in: $0.simtoolDirectory), relativeTo: root) } ?? []
        )
    }

    static func tests(in directory: URL, relativeTo root: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return [] }
        let base = root.resolvingSymlinksInPath().path + "/"
        return walker.compactMap { $0 as? URL }
            .filter { ["yml", "yaml"].contains($0.pathExtension) }
            .map { url in
                let path = url.resolvingSymlinksInPath().path
                return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
            }
            .sorted()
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

    static let waitParameter = "waitSeconds"

    func tool(project: MCPProject, waitBudget: TimeInterval) -> MCPTool {
        var properties: [String: JSONValue] = [:]
        var required: [String] = []
        for parameter in parameters {
            properties[parameter.name] = schema(for: parameter, project: project)
            if !parameter.isOptional, !parameter.isRepeating, parameter.kind != .flag, !injected(parameter, project: project) {
                required.append(parameter.name)
            }
        }
        for extra in spec.extras {
            switch extra {
            case .launchProfile:
                let profiles = project.config?.profiles ?? []
                var profile: [String: JSONValue] = [
                    "type": .string("string"),
                    "description": .string(Self.profileHelp(profiles)),
                ]
                if !profiles.isEmpty { profile["enum"] = .array(profiles.map { .string($0.name) }) }
                properties["profile"] = .object(profile)
                properties["vars"] = .object([
                    "type": .string("object"),
                    "additionalProperties": .object(["type": .string("string")]),
                    "description": .string("Values for the ${VAR} references in the profile; the server's environment supplies the rest."),
                ])
            case .deeplinkName:
                // Without a name the CLI asks a person to pick one.
                if !required.contains("name") { required.append("name") }
            default:
                break
            }
        }
        if spec.mayRunLong {
            properties[Self.waitParameter] = .object([
                "type": .string("number"),
                "description": .string("Seconds this call waits for the command before it answers with a job to wait for with job_wait instead (default \(Int(waitBudget)))."),
            ])
        }
        var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties)]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        schema["additionalProperties"] = .bool(false)
        return MCPTool(
            name: spec.name,
            title: "simtool " + spec.path.joined(separator: " "),
            description: description(project: project, waitBudget: waitBudget),
            inputSchema: .object(schema),
            annotations: spec.annotations
        )
    }

    private func description(project: MCPProject, waitBudget: TimeInterval) -> String {
        var parts = [command.abstract]
        if !command.discussion.isEmpty { parts.append(command.discussion) }
        if spec.extras.contains(where: { if case .projectServer = $0 { return true } else { return false } }) {
            parts.append(project.server.map { "Talks to this project's SimTool server at \($0.url)." }
                ?? "Talks to this project's SimTool server, which is not running: start it with server_start.")
        }
        if spec.extras.contains(where: { if case .appLoggers = $0 { return true } else { return false } }) {
            parts.append(project.server.map { "The launch arms the app's SimTool network and state loggers to report to this project's server at \($0.url) — what network_events and mock_* need; pass `server: \"\"` to launch without them." }
                ?? "This project's SimTool server is not running, so the app's network and state loggers stay off: server_start first for network_events and mock_*.")
        }
        if spec.exitCodesAreVerdicts {
            parts.append("The JSON report's `verdict` is the answer — satisfied, unsatisfied, inconclusive or infra; a verdict other than satisfied is not a failed call.")
        }
        parts.append("Runs `simtool \(spec.path.joined(separator: " "))\(command.takesJSON ? " --json" : "")` in the project's directory; a run longer than \(Int(waitBudget)) s answers with a job id for job_wait.")
        return parts.joined(separator: "\n\n")
    }

    private func schema(for parameter: CommandParameter, project: MCPProject) -> JSONValue {
        var value: [String: JSONValue] = ["type": .string(parameter.valueType.rawValue)]
        if let allowed = parameter.allowedValues { value["enum"] = .array(allowed.map { .string($0) }) }
        var help = parameter.help
        if help.isEmpty, parameter.name == "device" {
            help = "Simulator UDID or name, or a physical iPhone or iPad's (devices lists them). Defaults to `simulator:` from .simtool/config.yml, else the booted simulator."
        }
        if let projectDefault = projectDefault(for: parameter, project: project) {
            help += (help.isEmpty ? "" : " ") + projectDefault
        }
        if parameter.name == "name", spec.extras.contains(where: { if case .deeplinkName = $0 { return true } else { return false } }) {
            let deeplinks = project.config?.deeplinks ?? []
            if deeplinks.isEmpty {
                help += " This project's config has no `deeplinks:`."
            } else {
                value["enum"] = .array(deeplinks.map { .string($0.name) })
                help += " This project's deeplinks: " + deeplinks.map { "\($0.name) — \($0.url)" }.joined(separator: "; ") + "."
            }
        }
        if parameter.name == "test", spec.extras.contains(where: { if case .projectTests = $0 { return true } else { return false } }), !project.tests.isEmpty {
            let shown = project.tests.prefix(40)
            help += " This project's tests: " + shown.joined(separator: ", ") + (project.tests.count > shown.count ? ", …" : "") + "."
        }
        if let given = spec.defaults[parameter.name] {
            value["default"] = given
        } else if let text = parameter.defaultValue, parameter.kind != .flag {
            value["default"] = Self.typed(text, as: parameter.valueType)
        }
        if parameter.isRepeating || parameter.kind == .postTerminator {
            var array: [String: JSONValue] = ["type": .string("array"), "items": .object(value.filter { $0.key == "type" || $0.key == "enum" })]
            if !help.isEmpty { array["description"] = .string(help) }
            return .object(array)
        }
        if !help.isEmpty { value["description"] = .string(help) }
        return .object(value)
    }

    /// What the project fills in when a call leaves `parameter` out, said in its description.
    private func projectDefault(for parameter: CommandParameter, project: MCPProject) -> String? {
        guard let config = project.config else { return nil }
        if parameter.name == "device" { return "This project's: \(config.simulator)." }
        if parameter.name == "app", spec.extras.contains(where: { if case .projectApp = $0 { return true } else { return false } }) {
            return "Defaults to this project's app, \(config.bundleId); pass \"\" for every process."
        }
        if parameter.name == "server", spec.extras.contains(where: { if case .appLoggers = $0 { return true } else { return false } }) {
            return project.server.map { "Defaults to this project's running server, \($0.url); \"\" launches without the loggers." }
                ?? "This project's server is not running: without one the loggers stay off."
        }
        return nil
    }

    private func injected(_ parameter: CommandParameter, project: MCPProject) -> Bool {
        spec.defaults[parameter.name] != nil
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

    // MARK: - Arguments

    /// A launch profile's deeplink, opened after the launch.
    struct Invocation: Equatable {
        var arguments: [String]
        var deeplinkAfterLaunch: String?
    }

    /// The argv a call becomes: `[path…, --option=value…, --json, --, positional…]`.
    /// Options go as `--name=value`, so a value that starts with a dash is
    /// not read as an option; positionals after `--` for the same reason.
    func invocation(_ given: [String: JSONValue], project: MCPProject, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Invocation {
        let parameters = self.parameters
        var values: [String: JSONValue] = [:]
        var synthetic: [String: JSONValue] = [:]
        let syntheticNames: Set<String> = spec.extras.contains { if case .launchProfile = $0 { return true } else { return false } }
            ? ["profile", "vars", Self.waitParameter] : [Self.waitParameter]
        for (key, value) in given {
            if syntheticNames.contains(key) { synthetic[key] = value; continue }
            let name = CommandIntrospection.camelCase(key)
            guard parameters.contains(where: { $0.name == name }) else {
                let known = (parameters.map(\.name) + syntheticNames.filter { $0 != Self.waitParameter || spec.mayRunLong }.sorted()).joined(separator: ", ")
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

    private func injectProjectDefaults(into values: inout [String: JSONValue], parameters: [CommandParameter], project: MCPProject) throws {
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

    /// What a finished command answers: its JSON as structured content, the
    /// notes it wrote to stderr, and whether it failed.
    func result(of job: MCPJob) -> MCPCallResult {
        Self.result(of: job, verdicts: spec.exitCodesAreVerdicts)
    }

    static func result(of job: MCPJob, verdicts: Bool) -> MCPCallResult {
        let stdout = String(decoding: job.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let status = job.exitStatus ?? -1
        let lines = job.stderrLines
        let parsed = stdout.isEmpty ? nil : try? JSONDecoder().decode(JSONValue.self, from: Data(stdout.utf8))
        let failed = status != 0 && !(verdicts && (1 ... 3).contains(status) && parsed?.objectValue != nil)
        let command = "simtool " + job.arguments.prefix { !$0.hasPrefix("-") }.joined(separator: " ")
        if let parsed {
            var notes = Array(lines.suffix(20))
            if status != 0 { notes.append("\(command) exited with status \(status).") }
            return .json(parsed.objectValue ?? ["result": parsed], notes: notes, isError: failed)
        }
        if failed {
            let detail = (lines.suffix(40) + (stdout.isEmpty ? [] : [stdout])).joined(separator: "\n")
            return .error("\(command) exited with status \(status).\(detail.isEmpty ? "" : "\n" + detail)")
        }
        let notes = lines.suffix(20).joined(separator: "\n")
        let text = stdout.isEmpty ? "ok" : stdout
        return .text(notes.isEmpty ? text : text + "\n" + notes)
    }

    /// The answer of a call that outlived its wait.
    static func pending(_ job: MCPJob) -> MCPCallResult {
        .json([
            "job": .string(job.id),
            "status": .string("running"),
            "tool": .string(job.tool),
            "elapsedSeconds": .number(Double(Int(job.elapsed))),
            "recent": .array(job.stderrLines.suffix(5).map { .string($0) }),
            "next": .string("Still running. Call job_wait with {\"job\": \"\(job.id)\"} for its answer, or job_cancel to stop it."),
        ])
    }
}
