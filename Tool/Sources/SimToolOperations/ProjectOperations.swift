import Foundation
import SimToolCore

/// Whose skills layout `project_init` writes.
public enum SkillAgentChoice: String, CaseIterable, Sendable {
    case claude, codex, both

    public var agents: [AgentSkillInstaller.Agent] {
        switch self {
        case .claude: [.claude]
        case .codex: [.codex]
        case .both: [.claude, .codex]
        }
    }
}

/// `project_init` as asked: it never prompts, so what a person would have been
/// asked is a parameter with its default — and the one scope that writes
/// outside the project, `global`, is only ever what the call said.
public struct ProjectInitRequest: Sendable, Equatable {
    public var force: Bool
    public var skill: AgentSkillInstaller.Scope
    public var skillAgent: SkillAgentChoice

    public init(force: Bool = false, skill: AgentSkillInstaller.Scope = .none, skillAgent: SkillAgentChoice = .claude) {
        self.force = force
        self.skill = skill
        self.skillAgent = skillAgent
    }
}

/// What `project_init` answers.
public struct ProjectInitResult: Encodable, Sendable {
    public var configPath: String
    public var workspace: String?
    public var project: String?
    public var scheme: String?
    public var created: Bool
    public var skills: [AgentSkillInstaller.Installation]
}

public enum ProjectOperations {
    /// Scaffolds a starter `.simtool/config.yml` in the project's directory,
    /// detecting the workspace and scheme where possible, and installs the agent
    /// skills when asked to.
    public static func initialize(_ request: ProjectInitRequest, context: OperationContext) throws -> ProjectInitResult {
        let directory = context.project.directory
        let simtoolDirectory = directory.appendingPathComponent(SimToolDirectory.directoryName, isDirectory: true)
        let configURL = simtoolDirectory.appendingPathComponent(SimToolDirectory.configFileName)
        let alreadyExists = FileManager.default.fileExists(atPath: configURL.path)
        // Running it again just to install the skill is legitimate, so an
        // existing config only stops the call when there is nothing else to do.
        let writesConfig = !alreadyExists || request.force
        if !writesConfig, request.skill == .none {
            throw SimToolError("\(ProjectConfigLoader.displayPath) already exists. Edit it, pass `force` to overwrite, or pass `skill` (local or global) to just install the agent skills.")
        }

        let detected = ProjectConfigTemplate.detect(in: directory)
        if writesConfig {
            // Creates `.simtool/` and its self-ignoring `.gitignore` (never clobbered).
            try SimToolDirectory.ensure(simtoolDirectory)
            try Data(ProjectConfigTemplate.render(detected).utf8).write(to: configURL, options: [.atomic])
        }

        let installations = try AgentSkillInstaller.install(
            agents: request.skill == .none ? [] : request.skillAgent.agents,
            scope: request.skill,
            projectDirectory: directory,
            force: request.force
        )
        if writesConfig {
            context.note("Set `bundleId` in \(ProjectConfigLoader.displayPath) to the app's bundle identifier.")
            if detected.scheme == nil { context.note("Set `build.scheme` to the app scheme.") }
            if detected.workspace == nil && detected.project == nil {
                context.note("Set `build.workspace` or `build.project`.")
            }
        }
        if installations.contains(where: { $0.skill == AgentSkill.simtool.name && ($0.outcome == .created || $0.outcome == .updated) }) {
            context.note("Fill in the skill's project options and launch-argument catalog for this app.")
        }
        if installations.contains(where: { $0.outcome == .conflict }) {
            context.note("A skill you edited was kept as it is: pass `force` to replace it.")
        }
        return ProjectInitResult(
            // Normalized the same way the skill paths are, so one list does
            // not hold `/tmp/x` next to `/private/tmp/y`.
            configPath: FilePathDisplay.normalized(configURL),
            workspace: detected.workspace,
            project: detected.project,
            scheme: detected.scheme,
            created: writesConfig && !alreadyExists,
            skills: installations
        )
    }
}
