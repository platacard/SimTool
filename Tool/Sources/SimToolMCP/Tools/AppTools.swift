import Foundation
import SimToolCore
import SimToolOperations

/// The app tools: building, installing and launching the project's app.
enum AppTools {
    static let all: [MCPToolDefinition] = [appBuild, appLaunch, appTest, appInstall, appInfo, appCachePrune, deeplinkOpen]

    // MARK: - Parameters

    private static let buildSettingHelp = "xcodebuild build setting, KEY=VALUE (e.g. MACOSX_DEPLOYMENT_TARGET=15.0); a list. Adds to `build.settings` from .simtool/config.yml, which applies on its own whenever this builds the configured workspace or project; an entry here wins over the config for the same key."
    private static let buildTimeoutHelp = "Stop the build once it runs this long: seconds, or with a unit — 45m, 1.5h. 0 for no limit. Defaults to `build.timeout` from .simtool/config.yml when building the configured workspace or project, else no limit."
    private static let builderHelp = "What builds the app: xcodebuild, or xcode-mcp — Xcode itself, over its MCP tools (`xcrun mcpbridge`). Defaults to `build.builder` from .simtool/config.yml, else xcodebuild. Xcode keeps the workspace loaded and builds where a build from its UI would, often much faster than a cold xcodebuild; it builds the scheme's Run configuration with the project's own settings into the DerivedData its own settings name, so `derivedDataPath` and `buildSetting` do not apply. Xcode asks to approve SimTool on first use."

    /// The parameters of every tool that builds: which project, scheme and
    /// settings. `test` leaves out what `xcodebuild test` has no use for.
    private static func buildParameters(schemeVerb: String = "build", test: Bool = false) -> [MCPParameter] {
        var parameters: [MCPParameter] = [
            .string("workspace", "Xcode workspace path. Mutually exclusive with `project`. Without either, builds the configured app: the `build:` block of .simtool/config.yml, with these parameters over its keys."),
            .string("project", "Xcode project path. Mutually exclusive with `workspace`. Without either, builds the configured app (see `workspace`)."),
            .string("scheme", "Xcode scheme to \(schemeVerb). Defaults to `build.scheme` for the configured app."),
            .string("configuration", "Build configuration. Defaults to `build.configuration` for the configured app, else Debug."),
            .string("derivedDataPath", "DerivedData path for xcodebuild products. Defaults to `build.derivedDataPath` when building the configured workspace or project."),
            .strings("buildSetting", buildSettingHelp),
        ]
        if !test {
            parameters.append(.choice("builder", builderHelp, SimulatorAppBuilder.allCases.map(\.rawValue)))
        }
        parameters.append(.string("buildTimeout", buildTimeoutHelp))
        if !test {
            parameters.append(.flag("force", "Force a new build even when the checksum cache is valid."))
        }
        return parameters
    }

    // MARK: - app_build

    static let appBuild = MCPToolDefinition(
        name: "app_build",
        title: "Build the app",
        summary: "Build an iOS simulator app with checksum caching: the project's configured app, or the `workspace` / `project` given. A build whose sources did not change is answered from the cache.",
        details: "A failed build names its full log (`Full log: .simtool/build/<key>.log`): read it rather than rerunning xcodebuild by hand, and put a setting the project needs under `build.settings` in .simtool/config.yml (or `buildSetting`) instead of building around SimTool. A second build of the same project waits for the first. With a generated project (Tuist, XcodeGen, …) a branch switch can leave it stale: a build failing on a missing input file wants the project regenerated first. With `builder: xcode-mcp`, an error saying Xcode waits for approval is for the person at the Mac — ask them to approve SimTool in Xcode, then build again; do not fall back to xcodebuild without saying so.",
        annotations: .acts,
        longRunning: true,
        parameters: [
            MCPParameter(
                name: "device",
                kind: .string,
                help: "Simulator UDID or name to build for — its architecture only, which is faster. Defaults to any iOS simulator; app_launch and test_run always build for the simulator they launch on."
            ),
        ] + buildParameters(),
        run: { arguments, context in
            let request = try buildRequest(arguments, project: context.project)
            let payload = try await AppOperations.build(request, device: arguments.string("device"), context: context.operation)
            return .payload(payload)
        }
    )

    /// The build a call asks for: the parameters every build shares.
    static func buildRequest(_ arguments: MCPArguments, project: ProjectContext) throws -> AppBuildRequest {
        AppBuildRequest(
            workspace: arguments.string("workspace"),
            project: arguments.string("project"),
            scheme: arguments.string("scheme"),
            configuration: arguments.string("configuration"),
            derivedDataPath: arguments.string("derivedDataPath"),
            buildSettings: arguments.strings("buildSetting"),
            builder: try arguments.string("builder").map(builder),
            buildTimeout: arguments.string("buildTimeout"),
            force: arguments.bool("force") ?? false
        )
    }

    private static func builder(_ name: String) throws -> SimulatorAppBuilder {
        guard let builder = SimulatorAppBuilder(rawValue: name) else {
            throw SimToolError("`builder` is one of: \(SimulatorAppBuilder.allCases.map(\.rawValue).joined(separator: ", ")) — not \"\(name)\".")
        }
        return builder
    }

    // MARK: - app_launch

    static let appLaunch = MCPToolDefinition(
        name: "app_launch",
        title: "Build, install and launch the app",
        summary: "Build if needed, install if needed, and launch an app on a simulator.",
        annotations: .acts,
        longRunning: true,
        parameters: [
            MCPParameter(
                name: "device",
                kind: .string,
                help: "Simulator UDID or name to launch on; the build targets it alone. Defaults to `simulator:` from .simtool/config.yml, else the booted simulator.",
                projectHelp: { project in project.config.map { "This project's: \($0.simulator)." } }
            ),
            .strings("env", "Runtime environment entry for the app process, in KEY=VALUE format; a list."),
            MCPParameter(
                name: "server",
                kind: .string,
                help: "SimTool server URL, for example http://127.0.0.1:3200: arms the app's SimTool network and state loggers to report to it, as test_run does — the calls network_events and mock_* need, the state the viewer shows. `networkLogger:` / `stateLogger:` in the config turn one off; an `env` entry of the same name wins. In proxy mode (the project's `network.intercept`) the app goes through the server's proxy instead, its network logger off: the proxy's SIMTOOL_PROXY_URL and SIMTOOL_NETWORK_LOGGER=0 win over `env` — on the server's own simulator; on another device the app is launched without the proxy, and the answer says so.",
                projectHelp: { project in
                    project.server.map { "Defaults to this project's running server, \($0.url); \"\" launches without the loggers." }
                        ?? "This project's server is not running: without one the loggers stay off."
                }
            ),
            .strings("launchArguments", "Launch arguments forwarded verbatim to the app after the bundle id. Reach the app via CommandLine.arguments, e.g. [\"-DebugFlag\", \"1234\"]."),
        ] + buildParameters() + [
            MCPParameter(
                name: "profile",
                kind: .string,
                help: "",
                projectHelp: { profileHelp($0.config?.profiles ?? []) },
                projectChoices: { $0.config?.profiles.map(\.name) }
            ),
            .keyValues("vars", "Values for the ${VAR} references in the profile; the server's environment supplies the rest."),
        ],
        projectNotes: { project in
            [project.server.map { "The launch arms the app's SimTool network and state loggers to report to this project's server at \($0.url) — what network_events and mock_* need; pass `server: \"\"` to launch without them." }
                ?? "This project's SimTool server is not running, so the app's network and state loggers stay off: server_start first for network_events and mock_*."]
        },
        run: { arguments, context in
            let request = try launchRequest(arguments, project: context.project)
            let payload = try await AppOperations.launch(request, context: context.operation)
            return .payload(payload)
        }
    )

    /// A launch call read into what it asks for: the profile expanded into
    /// the arguments and environment it adds, and the app's loggers armed to the
    /// project's running server unless the call names another or `""`.
    static func launchRequest(
        _ arguments: MCPArguments,
        project: ProjectContext,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> AppLaunchRequest {
        var profile: ResolvedLaunch?
        if let name = arguments.string("profile"), !name.isEmpty {
            profile = try AppOperations.resolveProfile(
                named: name,
                variables: arguments.keyValues("vars"),
                environment: environment,
                config: project.config
            )
        }
        return AppLaunchRequest(
            device: arguments.string("device"),
            build: try buildRequest(arguments, project: project),
            profile: profile,
            environment: arguments.strings("env"),
            launchArguments: arguments.strings("launchArguments"),
            loggerServer: arguments.string("server") ?? project.server?.url
        )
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

    // MARK: - app_test

    static let appTest = MCPToolDefinition(
        name: "app_test",
        title: "Run XCTest schemes",
        summary: "Run XCTest or UI test schemes on a simulator. Failing tests are an answer (`passed: false`), not a failed call.",
        annotations: .acts,
        exposure: .extended,
        longRunning: true,
        parameters: [.device] + buildParameters(schemeVerb: "test", test: true),
        run: { arguments, context in
            let request = try buildRequest(arguments, project: context.project)
            let payload = try await AppOperations.test(request, device: arguments.string("device"), context: context.operation)
            return .payload(payload)
        }
    )

    // MARK: - app_install

    static let appInstall = MCPToolDefinition(
        name: "app_install",
        title: "Install a built app",
        summary: "Install a built app on the simulator: a .app bundle, an .ipa, or a tar of a .app.",
        details: "On a physical iPhone or iPad (`device`) through devicectl: a build for iphoneos, signed with a profile that names the device.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: false),
        exposure: .extended,
        longRunning: true,
        parameters: [
            .string("path", "The .app, .ipa or .tar.", required: true),
            .device,
        ],
        run: { arguments, context in
            let installed = try await AppOperations.install(
                path: try arguments.requiredString("path"),
                device: arguments.string("device"),
                context: context.operation
            )
            return .payload(installed)
        }
    )

    // MARK: - app_info

    static let appInfo = MCPToolDefinition(
        name: "app_info",
        title: "The app's card",
        summary: "An installed app's card: version and build, minimum iOS, whether it runs, where its bundle and its data live, its permissions.",
        details: "`reveal` bundle or data shows the bundle or the data container in the Finder.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: false),
        exposure: .extended,
        parameters: [
            .app(default: .projectBundleId, help: "The app's bundle identifier."),
            .choice("reveal", "Show the bundle or the data container in the Finder.", ["bundle", "data"]),
            .device,
        ],
        run: { arguments, context in
            let answer = try await AppOperations.info(
                app: arguments.string("app"),
                reveal: arguments.string("reveal"),
                device: arguments.string("device"),
                context: context.operation
            )
            return .payload(answer)
        }
    )

    // MARK: - app_cache_prune

    static let appCachePrune = MCPToolDefinition(
        name: "app_cache_prune",
        title: "Prune the build cache",
        summary: "Remove the cached DerivedData of workspaces that are gone, or of builds unused for a while. A dry run unless `delete`.",
        details: "Each build identity without a configured derivedDataPath keeps its own DerivedData in ~/Library/Caches/SimTool/app-builds/DerivedData, gigabytes each, and no build removes it. An entry goes when the workspace or project it was built from no longer exists — a removed worktree, a deleted checkout — when no build has used it for `olderThan` days, or with `all`. An entry a running build uses stays. Without `delete` nothing is removed: the answer lists what would go and the space it would free. A DerivedData path a project's config sets is the project's own and never touched.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: true, openWorld: false),
        exposure: .extended,
        parameters: [
            .integer("olderThan", "Also remove entries no build has used for this many days."),
            .flag("all", "Remove every entry, not only stale ones."),
            .flag("delete", "Remove them. Without it, only list what would go."),
        ],
        run: { arguments, context in
            let payload = try AppOperations.pruneCache(
                olderThan: try arguments.int("olderThan"),
                all: arguments.bool("all") ?? false,
                delete: arguments.bool("delete") ?? false,
                context: context.operation
            )
            return .payload(payload)
        }
    )

    // MARK: - deeplink_open

    static let deeplinkOpen = MCPToolDefinition(
        name: "deeplink_open",
        title: "Open a deeplink",
        summary: "Open a configured deeplink on the simulator.",
        annotations: .acts,
        parameters: [
            MCPParameter(
                name: "name",
                kind: .string,
                help: "Name of the deeplink to open.",
                required: true,
                projectHelp: { project in
                    let deeplinks = project.config?.deeplinks ?? []
                    guard project.config != nil else { return nil }
                    return deeplinks.isEmpty
                        ? "This project's config has no `deeplinks:`."
                        : "This project's deeplinks: " + deeplinks.map { "\($0.name) — \($0.url)" }.joined(separator: "; ") + "."
                },
                projectChoices: { $0.config?.deeplinks.map(\.name) }
            ),
            .string("config", "Path to the project config, in place of this project's own."),
        ],
        run: { arguments, context in
            let operation = try withConfig(arguments.string("config"), context.operation)
            let payload = try await AppOperations.openDeeplink(name: try arguments.requiredString("name"), context: operation)
            return .payload(payload)
        }
    )

    /// The context with the project a call's `config` names, in place of the
    /// server's own; a config that does not load is an error, not a silent
    /// fall back to no config.
    static func withConfig(_ path: String?, _ operation: OperationContext) throws -> OperationContext {
        guard let path, !path.isEmpty else { return operation }
        var operation = operation
        let resolved = ProjectContext.load(
            explicitConfig: AppBuildRequest.path(path, in: operation.project.directory),
            directory: operation.project.directory
        )
        guard resolved.config != nil else {
            throw SimToolError(resolved.configError ?? "No project config at \(path).")
        }
        operation.project = resolved
        return operation
    }
}
