import Foundation
import SimToolCore

/// What a build is asked to build: the parameters `app_build`, `app_launch`
/// and `app_test` share. Without a workspace or a project that is the
/// project's configured app; with one, that workspace or project.
public struct AppBuildRequest: Sendable, Equatable {
    public var workspace: String?
    public var project: String?
    public var scheme: String?
    public var configuration: String?
    public var derivedDataPath: String?
    /// `KEY=VALUE` entries, as given.
    public var buildSettings: [String]
    public var builder: SimulatorAppBuilder?
    /// Seconds, or with a unit — `45m`, `1.5h`; `0` for no limit.
    public var buildTimeout: String?
    public var force: Bool

    public init(
        workspace: String? = nil,
        project: String? = nil,
        scheme: String? = nil,
        configuration: String? = nil,
        derivedDataPath: String? = nil,
        buildSettings: [String] = [],
        builder: SimulatorAppBuilder? = nil,
        buildTimeout: String? = nil,
        force: Bool = false
    ) {
        self.workspace = workspace
        self.project = project
        self.scheme = scheme
        self.configuration = configuration
        self.derivedDataPath = derivedDataPath
        self.buildSettings = buildSettings
        self.builder = builder
        self.buildTimeout = buildTimeout
        self.force = force
    }

    /// The build selection this asks for. Without `workspace` or `project`
    /// that is the project config's `build:` block — the app `app_launch`
    /// builds — with each parameter over its key. With one, it is that
    /// workspace or project, with the config's `build.settings`,
    /// `build.builder` and `build.derivedDataPath` when it describes the same
    /// one, and the parameters on top (`ProjectConfig.Build.explicitSelection`).
    ///
    /// `test` selects for `xcodebuild test`, which runs the tests whatever
    /// `build.builder` says.
    public func selection(project context: ProjectContext, test: Bool = false) throws -> SimulatorAppBuildSelection {
        let directory = context.directory
        let workspacePath = Self.path(workspace, in: directory)
        let projectPath = Self.path(project, in: directory)
        if workspacePath != nil, projectPath != nil {
            throw SimToolError("Pass `workspace` or `project`, not both.")
        }
        let derivedData = Self.path(derivedDataPath, in: directory)
        let explicit = try SimulatorAppBuildSelection.parseBuildSettings(buildSettings)
        let timeout = try buildTimeout.map(SimulatorAppBuildSelection.parseTimeout)
        let builder: SimulatorAppBuilder? = test ? .xcodebuild : self.builder
        let configBuild = context.config?.build
        if workspacePath == nil, projectPath == nil {
            guard let configBuild else {
                throw SimToolError("Pass `workspace` or `project`, or run inside a project whose \(ProjectConfigLoader.displayPath) has a `build:` block.")
            }
            return try configBuild.selection(
                builder: builder,
                scheme: scheme,
                configuration: configuration,
                derivedDataPath: derivedData,
                settings: explicit,
                timeout: timeout
            )
        }
        return try ProjectConfig.Build.explicitSelection(
            configured: configBuild,
            workspace: workspacePath,
            project: projectPath,
            scheme: scheme,
            configuration: configuration,
            derivedDataPath: derivedData,
            settings: explicit,
            builder: builder,
            timeout: timeout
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
}
