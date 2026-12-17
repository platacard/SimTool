import Foundation
import SimToolCore

/// What a tool knows of the project it serves, read again for every
/// `tools/list` and every call: the config only ever read, never written.
/// Operations take it as an argument instead of looking the config up from the
/// working directory — in one long-lived process, the working directory is
/// nobody's to change.
public struct ProjectContext: Sendable {
    public var config: ProjectConfig?
    /// Why the config found could not be read; nil when it loaded or there is none.
    public var configError: String?
    /// The `--config` the server was started with.
    public var explicitConfigPath: String?
    /// The project's root: relative paths in a call resolve here.
    public var directory: URL
    /// This project's running server, when there is one.
    public var server: SessionInfo?
    /// YAML tests under `.simtool/tests`, relative to `directory`.
    public var tests: [String]

    public init(
        config: ProjectConfig? = nil,
        configError: String? = nil,
        explicitConfigPath: String? = nil,
        directory: URL,
        server: SessionInfo? = nil,
        tests: [String] = []
    ) {
        self.config = config
        self.configError = configError
        self.explicitConfigPath = explicitConfigPath
        self.directory = directory
        self.server = server
        self.tests = tests
    }

    /// Where the project's `.simtool` directory is, with or without a config.
    public var simtoolDirectory: URL {
        config?.simtoolDirectory ?? SimToolDirectory.resolve(startDirectory: directory)
    }

    public static func load(explicitConfig: String?, directory: URL) -> ProjectContext {
        var config: ProjectConfig?
        var configError: String?
        do {
            config = try ProjectConfigLoader.loadIfPresent(explicitPath: explicitConfig, startDirectory: directory)
        } catch {
            configError = (error as? SimToolError)?.message ?? error.localizedDescription
        }
        let root = config.map { URL(fileURLWithPath: $0.projectRoot) } ?? directory
        let sessions = (try? SessionStore.shared.list()) ?? []
        let server = ProjectServers.reusableSession(from: sessions, projectRoot: config?.projectRoot)
        return ProjectContext(
            config: config,
            configError: configError,
            explicitConfigPath: explicitConfig,
            directory: root,
            server: config == nil && explicitConfig == nil ? nil : server,
            tests: config.map { tests(in: SimToolDirectory.testsDirectory(in: $0.simtoolDirectory), relativeTo: root) } ?? []
        )
    }

    /// A path of a call, absolute: a relative one is relative to the project,
    /// not to wherever this process happens to be. Blank is no path.
    public static func path(_ value: String?, in directory: URL) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let expanded = NSString(string: value).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        return directory.appendingPathComponent(expanded).standardizedFileURL.path
    }

    public static func tests(in directory: URL, relativeTo root: URL) -> [String] {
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

/// Which running server belongs to a project — the question a tool that needs
/// one asks before it starts a server of its own.
public enum ProjectServers {
    /// What to say before autostarting while somebody else's server is up.
    /// Nil when there is nothing to report.
    ///
    /// A server with no `projectRoot` — started before the field existed, or
    /// outside any project — is still worth mentioning: staying silent about it
    /// makes "no server for this project" read as a contradiction of
    /// `sessions`, which is listing one.
    public static func foreignServerNote(_ session: SessionInfo?) -> String? {
        guard let session else { return nil }
        let whose = session.projectRoot.map { "another project (\($0))" } ?? "another checkout"
        return "A SimTool server is running for \(whose) — starting one for this project instead."
    }

    /// The newest running server that serves `projectRoot`, if any. Compared
    /// as paths rather than by device or port: what makes a server the wrong
    /// one is the project it records sessions into. A session whose process
    /// is gone does not count as running — its file can outlive it — so the
    /// liveness check is as much a part of "reusable" as the project match.
    public static func reusableSession(
        from sessions: [SessionInfo],
        projectRoot: String?,
        isAlive: (Int32) -> Bool = { isProcessAlive($0) }
    ) -> SessionInfo? {
        sessions
            .filter { $0.projectRoot == projectRoot && isAlive($0.pid) }
            .max { $0.startedAt < $1.startedAt }
    }

    /// The newest session belonging to a different, still-running project —
    /// the one worth telling the caller about before autostarting a second
    /// server. Same notion of "running" as `reusableSession`: a dead
    /// session, ours or someone else's, names no server actually there, so
    /// a match here can only be a project other than ours that is genuinely
    /// up. (A session with no `projectRoot` at all — started outside any
    /// project — still produces no name to report; that gap predates this
    /// function and is not this fix's to close.)
    public static func foreignRunningSession(
        from sessions: [SessionInfo],
        projectRoot: String?,
        isAlive: (Int32) -> Bool = { isProcessAlive($0) }
    ) -> SessionInfo? {
        sessions.first { $0.projectRoot != projectRoot && isAlive($0.pid) }
    }
}
