import Foundation
import SimToolCore
import SimToolOperations

/// The app tools: installing and launching the project's app. SimTool builds
/// nothing: the app is the `.app` the project's build system made.
enum AppTools {
    static let all: [MCPToolDefinition] = [appLaunch, appInstall, appInfo, deeplinkOpen]

    /// What a call names the built app by, and what it falls back to.
    static let appPathParameter = MCPParameter(
        name: "appPath",
        kind: .string,
        help: "The .app your build system made for the iOS simulator, absolute or relative to the project; it is installed when the simulator does not have this very build yet. Defaults to `appPath:` from .simtool/config.yml. SimTool does not build apps: build it first.",
        projectHelp: { project in
            guard let config = project.config else { return nil }
            return config.appPath.map { "This project's: \($0)." } ?? "This project's config names no `appPath:`: pass one, or `noInstall`."
        }
    )

    // MARK: - app_launch

    static let appLaunch = MCPToolDefinition(
        name: "app_launch",
        title: "Install and launch the app",
        summary: "Install the app your build system made when the simulator does not have that build yet, and launch it.",
        details: "SimTool does not build apps: build the app for the iOS simulator with the project's build system first. The .app is `appPath`, else `appPath:` from .simtool/config.yml; with neither, or with nothing at that path, the call fails and says where it looked. The simulator's installed bundle is compared with the .app file by file: an unchanged build is not installed again. `noInstall` launches the config's `bundleId` as the simulator has it.",
        annotations: .acts,
        longRunning: true,
        parameters: [
            MCPParameter(
                name: "device",
                kind: .string,
                help: "Simulator UDID or name to launch on. Defaults to `simulator:` from .simtool/config.yml, else the booted simulator.",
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
            appPathParameter,
            .flag("noInstall", "Launch the config's `bundleId` as the simulator has it: install nothing."),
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
            appPath: ProjectContext.path(arguments.string("appPath"), in: project.directory),
            noInstall: arguments.bool("noInstall") ?? false,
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

    // MARK: - app_install

    static let appInstall = MCPToolDefinition(
        name: "app_install",
        title: "Install a built app",
        summary: "Install a built app on the simulator: a .app bundle, an .ipa, or a tar of a .app — by default the one `appPath:` in .simtool/config.yml names.",
        details: "SimTool does not build apps: the .app comes from the project's build system. On a physical iPhone or iPad (`device`) through devicectl: a build for iphoneos, signed with a profile that names the device.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: false),
        exposure: .extended,
        longRunning: true,
        parameters: [
            MCPParameter(
                name: "path",
                kind: .string,
                help: "The .app, .ipa or .tar, absolute or relative to the project. Defaults to `appPath:` from .simtool/config.yml — a simulator build, so a physical device needs `path`.",
                projectHelp: { project in project.config?.appPath.map { "This project's: \($0)." } }
            ),
            .device,
        ],
        run: { arguments, context in
            let installed = try await AppOperations.install(
                path: arguments.string("path"),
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
            explicitConfig: ProjectContext.path(path, in: operation.project.directory),
            directory: operation.project.directory
        )
        guard resolved.config != nil else {
            throw SimToolError(resolved.configError ?? "No project config at \(path).")
        }
        operation.project = resolved
        return operation
    }
}
