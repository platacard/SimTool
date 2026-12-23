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
    /// The shared `config.yml`.
    public var configPath: String
    /// The personal `config.local.yml` beside it.
    public var localConfigPath: String
    /// Whether the shared `config.yml` is new.
    public var created: Bool
    /// Whether the personal `config.local.yml` is new.
    public var localCreated: Bool
    public var skills: [AgentSkillInstaller.Installation]
}

public enum ProjectOperations {
    /// Scaffolds a starter config in the project's directory — the shared
    /// `.simtool/config.yml` and the personal `config.local.yml` beside it,
    /// whichever is missing — and installs the agent skill when asked to.
    public static func initialize(_ request: ProjectInitRequest, context: OperationContext) throws -> ProjectInitResult {
        let directory = context.project.directory
        let simtoolDirectory = directory.appendingPathComponent(SimToolDirectory.directoryName, isDirectory: true)
        let configURL = simtoolDirectory.appendingPathComponent(SimToolDirectory.configFileName)
        let localURL = simtoolDirectory.appendingPathComponent(SimToolDirectory.localConfigFileName)
        let sharedExists = FileManager.default.fileExists(atPath: configURL.path)
        let localExists = FileManager.default.fileExists(atPath: localURL.path)
        // A project that commits its config.yml leaves the personal file to
        // each checkout: init writes what is missing. Running it again just
        // to install the skill is legitimate, so existing files only stop the
        // call when there is nothing else to do.
        let writesShared = !sharedExists || request.force
        let writesLocal = !localExists || request.force
        if !writesShared, !writesLocal, request.skill == .none {
            throw SimToolError("\(ProjectConfigLoader.displayPath) and \(SimToolDirectory.localConfigFileName) already exist. Edit them, pass `force` to overwrite both, or pass `skill` (local or global) to just install the agent skill.")
        }

        let legacyGitignore = SimToolDirectory.hasLegacyGitignore(simtoolDirectory)
        if writesShared || writesLocal {
            // Creates `.simtool/` and its `.gitignore` (never clobbered).
            try SimToolDirectory.ensure(simtoolDirectory)
        }
        if writesShared {
            try Data(ProjectConfigTemplate.render().utf8).write(to: configURL, options: [.atomic])
        }
        if writesLocal {
            // A simulator the project's config.yml names stays its own: a
            // line in the personal file would replace it.
            let sharedSetsSimulator = !writesShared && ProjectConfigTemplate.namesSimulator(configURL)
            try Data(ProjectConfigTemplate.renderLocal(sharedSetsSimulator: sharedSetsSimulator).utf8).write(to: localURL, options: [.atomic])
        }

        let installations = try AgentSkillInstaller.install(
            agents: request.skill == .none ? [] : request.skillAgent.agents,
            scope: request.skill,
            projectDirectory: directory,
            force: request.force
        )
        if writesShared {
            context.note("Set `bundleId` in \(ProjectConfigLoader.displayPath) to the app's bundle identifier.")
            context.note("SimTool does not build the app: set `appPath` to the .app your build system makes for the iOS simulator — in \(ProjectConfigLoader.displayPath) when the path is the same for everyone, in \(ProjectConfigLoader.localDisplayPath) when it is this machine's.")
            context.note("Commit \(ProjectConfigLoader.displayPath) (and .simtool/.gitignore) to share it; \(ProjectConfigLoader.localDisplayPath) is this machine's and stays out of git.")
        } else if writesLocal {
            context.note("Wrote \(ProjectConfigLoader.localDisplayPath) for this machine; the project's \(ProjectConfigLoader.displayPath) was left as it is.")
        }
        if legacyGitignore {
            context.note("\(SimToolDirectory.directoryName)/.gitignore is an older SimTool's and keeps config.yml out of git too; to commit config.yml, replace its `*` with:\n\(SimToolDirectory.gitignoreContents)")
        }
        if installations.contains(where: { $0.outcome == .conflict }) {
            context.note("An installed skill that differs from this SimTool's — you edited it, or an older SimTool wrote it — was kept as it is: pass `force` to replace it.")
        }
        for installed in installations where installed.agent == AgentSkillInstaller.Agent.claude.rawValue {
            context.note("SimTool's MCP server serves this skill too. If Claude Code lists both `\(installed.skill)` and `simtool:\(installed.skill)`, the file is not needed: delete \(installed.path). The served one always matches the SimTool that runs.")
        }
        return ProjectInitResult(
            // Normalized the same way the skill paths are, so one list does
            // not hold `/tmp/x` next to `/private/tmp/y`.
            configPath: FilePathDisplay.normalized(configURL),
            localConfigPath: FilePathDisplay.normalized(localURL),
            created: writesShared && !sharedExists,
            localCreated: writesLocal && !localExists,
            skills: installations
        )
    }
}
