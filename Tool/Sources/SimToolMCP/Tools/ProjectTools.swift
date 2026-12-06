import Foundation
import SimToolCore
import SimToolOperations

/// The project tools: what SimTool knows of the project it serves.
enum ProjectTools {
    static let all: [MCPToolDefinition] = [projectStatus, projectInit]

    static let projectStatus = MCPToolDefinition(
        name: "project_status",
        title: "The project SimTool serves",
        summary: "This project as SimTool sees it: its .simtool/config.yml (simulator, app bundle id, launch profiles, deeplinks, server port), its YAML tests, its running SimTool server, the simulator's state, and this session's jobs. Reads only.",
        annotations: .reads,
        run: { _, context in
            let simulator = await resolveSimulator(for: context.project)
            return .payload(JSONValue.object(status(project: context.project, simulator: simulator, jobs: context.jobs())))
        }
    )

    static let projectInit = MCPToolDefinition(
        name: "project_init",
        title: "Set SimTool up in this project",
        summary: "Scaffold a starter .simtool/config.yml in the project's directory, detecting the workspace and scheme where possible, and optionally install SimTool's agent skill, `simtool-test` (writing a YAML test that proves a bug or a feature, and the red-to-green loop with it). It never asks: what a person would be asked is a parameter.",
        details: "The config's `# TODO` fields — the app's bundle id above all — are for the project to fill in; the answer's notes say which. An existing config is not overwritten without `force`; with `skill` set it is left alone and only the skill is installed. `skill: global` writes under the home directory, outside the project, so it is only ever what the call asked for.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: false),
        parameters: [
            .flag("force", "Overwrite an existing .simtool/config.yml (and a modified installed skill)."),
            .choice(
                "skill",
                "Install the agent skill: `local` (this project), `global` (all projects, under the home directory), or `none`.",
                ["local", "global", "none"],
                default: "none"
            ),
            .choice(
                "skillAgent",
                "Whose skills layout to write: `claude` (.claude/skills), `codex` (.codex/skills), or `both`. Only used when the skill is installed.",
                SkillAgentChoice.allCases.map(\.rawValue),
                default: SkillAgentChoice.claude.rawValue
            ),
        ],
        run: { arguments, context in
            let result = try ProjectOperations.initialize(try initRequest(arguments), context: context.operation)
            return .payload(result)
        }
    )

    /// A call read into what it asks for; `skill` is `none` unless the call said otherwise.
    static func initRequest(_ arguments: MCPArguments) throws -> ProjectInitRequest {
        let skill = arguments.string("skill") ?? "none"
        let agent = arguments.string("skillAgent") ?? "claude"
        guard let scope = AgentSkillInstaller.Scope(rawValue: skill) else {
            throw SimToolError("`skill` is one of: local, global, none — not \"\(skill)\".")
        }
        guard let agents = SkillAgentChoice(rawValue: agent) else {
            throw SimToolError("`skillAgent` is one of: claude, codex, both — not \"\(agent)\".")
        }
        return ProjectInitRequest(force: arguments.bool("force") ?? false, skill: scope, skillAgent: agents)
    }

    /// The project's simulator as it is now; nil when there is no config or
    /// no such simulator.
    static func resolveSimulator(for project: ProjectContext) async -> SimulatorDevice? {
        guard let config = project.config else { return nil }
        return try? await SimulatorDeviceClient.resolve(config.simulator)
    }

    /// The answer, from what was read: pure, so a test needs no simulator.
    static func status(project: ProjectContext, simulator: SimulatorDevice?, jobs: [MCPJobSummary]) -> [String: JSONValue] {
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
            if let device = simulator {
                status["simulator"] = .object([
                    "name": .string(device.name),
                    "udid": .string(device.udid),
                    "state": .string(device.state),
                    "runtime": .string(device.runtime),
                ])
            }
        } else if project.configError == nil {
            status["config"] = .null
            status["note"] = .string("No .simtool/config.yml here or above: tools take `device`, and default to the booted simulator.")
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
        status["jobs"] = .array(jobs.map { job in
            .object([
                "job": .string(job.id),
                "tool": .string(job.tool),
                "running": .bool(job.running),
                "elapsedSeconds": .number(Double(job.elapsedSeconds)),
            ])
        })
        return status
    }
}
