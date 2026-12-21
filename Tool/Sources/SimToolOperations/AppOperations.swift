import Foundation
import SimToolClient
import SimToolCore

/// A launch, asked for: the app the project's build system made, installed on
/// a simulator when it does not have that build yet, and started — with the
/// arguments and environment it is given, a launch profile's under them, and
/// the app's loggers armed to report to a server.
public struct AppLaunchRequest: Sendable, Equatable {
    public var device: String?
    /// The built `.app` to install, absolute; nil takes the config's `appPath`.
    public var appPath: String?
    /// Launch what the simulator has, without installing anything.
    public var noInstall: Bool
    /// The launch profile this starts from, its `${VAR}` already resolved.
    public var profile: ResolvedLaunch?
    /// `KEY=VALUE` entries the call gave; they win over the profile's and the loggers'.
    public var environment: [String]
    /// What the call gave, after the profile's arguments.
    public var launchArguments: [String]
    /// The server the app's network and state loggers report to; `""` or nil
    /// launches without them.
    public var loggerServer: String?

    public init(
        device: String? = nil,
        appPath: String? = nil,
        noInstall: Bool = false,
        profile: ResolvedLaunch? = nil,
        environment: [String] = [],
        launchArguments: [String] = [],
        loggerServer: String? = nil
    ) {
        self.device = device
        self.appPath = appPath
        self.noInstall = noInstall
        self.profile = profile
        self.environment = environment
        self.launchArguments = launchArguments
        self.loggerServer = loggerServer
    }

    /// The profile's environment, then the call's: a later entry of the same
    /// name wins, so the call overrides the profile.
    public var effectiveEnvironment: [String] {
        let fromProfile = (profile?.environment ?? [:]).keys.sorted().map { "\($0)=\(profile?.environment[$0] ?? "")" }
        return fromProfile + environment
    }

    /// The profile's arguments, then the call's.
    public var effectiveArguments: [String] {
        (profile?.arguments ?? []) + launchArguments
    }

    /// Opened once the app runs: the profile's deeplink.
    public var deeplinkAfterLaunch: String? { profile?.deeplink }
}

/// Installing and launching the project's app, and the app's card. SimTool
/// builds nothing: the app is the `.app` the project's build system made
/// (`SimulatorBuiltApp`).
public enum AppOperations {
    // MARK: - Launch

    /// Installs the built app when the simulator does not have that build yet,
    /// and launches it; with `noInstall`, launches what the simulator has.
    public static func launch(_ request: AppLaunchRequest, context: OperationContext) async throws -> SimulatorAppLaunchPayload {
        let given = try SimulatorAppLifecycleClient.parseLaunchEnvironment(request.effectiveEnvironment)
        let ownEnvironment = try SimulatorAppLifecycleClient.parseLaunchEnvironment(request.environment)
        // The app first: a launch with nothing to install fails before a
        // simulator is booted for it.
        let app = request.noInstall ? nil : try SimulatorBuiltApp.resolve(explicit: request.appPath, config: context.project.config)
        guard let bundleId = app?.bundleIdentifier ?? context.project.config?.bundleId else {
            throw SimToolError("With `noInstall`, the app to launch is the config's `bundleId`: run inside a project whose \(ProjectConfigLoader.displayPath) names it.")
        }
        let device = try await resolveDeviceToDrive(request.device, context: context)
        var launchEnvironment = try launchEnvironment(
            given: given,
            server: request.loggerServer,
            physicalDevice: device.isPhysical,
            config: context.project.config
        )
        context.progress("Launching on \(device.name)…")
        let arguments = request.effectiveArguments
        // In proxy mode the server's proxy logs and mocks the app's calls: the
        // launch goes through it, the app's own network logger off — as a test
        // run's and the viewer's launches do.
        let proxyAnswer = device.isPhysical ? nil : await proxyLaunch(bundleId: bundleId, udid: device.udid, server: request.loggerServer)
        let proxy = proxyAnswer?.intercepting == true ? proxyAnswer?.environment : nil
        launchEnvironment.merge(proxy ?? [:]) { _, proxy in proxy }
        let payload = try await SimulatorAppLifecycleClient.installAndLaunch(
            app: app,
            bundleIdentifier: bundleId,
            device: device,
            launchEnvironment: launchEnvironment,
            launchArguments: arguments,
            progress: { context.progress($0) }
        )
        if let app, let configured = context.project.config?.bundleId, configured != app.bundleIdentifier {
            context.note("\(URL(fileURLWithPath: app.path).lastPathComponent) is \(app.bundleIdentifier), not the config's bundleId \(configured): tests and tools that default to the config's app look for \(configured).")
        }
        // The launch, kept as the agent's in the project's history: the viewer's apps menu offers it
        // again with what the call added — never the profile's own values, which may carry an account.
        AppLaunchHistory(simtoolDirectory: context.project.simtoolDirectory, deviceUDID: device.udid).record(AppLaunchHistoryEntry(
            bundleId: bundleId,
            profile: request.profile?.profile,
            arguments: request.launchArguments,
            environment: ownEnvironment,
            by: .agent
        ))
        let reporter = ActivityReporter(device: device)
        let installAction = app == nil ? "as installed" : payload.installRan ? "installed" : "already installed"
        await reporter.done(kind: "launch", title: "Launch " + bundleId, detail: installAction)
        await reporter.launched(AppLaunchRecord(
            bundleId: bundleId,
            arguments: arguments,
            environment: launchEnvironment,
            pid: AppLaunchRecord.pid(fromLaunchOutput: payload.launch.stdout)
        ))
        if let reportsTo = launchEnvironment["SIMTOOL_SERVER_URL"], given["SIMTOOL_SERVER_URL"] == nil {
            let armed = [("network", "SIMTOOL_NETWORK_LOGGER"), ("state", "SIMTOOL_STATE_LOGGER")]
                .filter { launchEnvironment[$0.1] == "1" }.map(\.0)
            context.note("Loggers: \(armed.isEmpty ? "none" : armed.joined(separator: ", ")) → \(reportsTo)")
        }
        if proxy != nil {
            context.note("SimTool's proxy logs and mocks the app's calls (proxy mode): its own network logger is off.")
        } else if let reason = proxyAnswer?.reason {
            context.note("Launched without SimTool's proxy: \(reason). Only the app's own network logger, if it has one, reports its calls, and the proxy's mocks do not answer them.")
        }
        if let deeplink = request.deeplinkAfterLaunch {
            await openProfileDeeplink(deeplink, profile: request.profile?.profile, device: device, context: context)
        }
        return payload
    }

    /// The profile's deeplink, once the app runs; one that does not open is a note, not a failed launch.
    private static func openProfileDeeplink(_ url: String, profile: String?, device: SimulatorDevice, context: OperationContext) async {
        do {
            _ = try await SimulatorDeeplinkClient.open(name: profile ?? "profile", url: url, device: device)
            context.note("Opened the profile's deeplink \(url).")
        } catch is CancellationError {
            return
        } catch {
            context.note("The profile's deeplink \(url) did not open: \((error as? SimToolError)?.message ?? error.localizedDescription)")
        }
    }

    /// What a launch of `bundleId` on `udid` gets from the proxy of the
    /// server at `server` in proxy mode — its `SIMTOOL_PROXY_URL`, the network
    /// logger off — once the server gave its simulator the interception
    /// authority; a launch on another device, or on one that could not be
    /// given it, gets nothing and why. Nil without a server, or when it does
    /// not answer.
    static func proxyLaunch(bundleId: String, udid: String, server: String?) async -> ProxyLaunchEnvironmentPayload? {
        guard let server, !server.isEmpty, let url = URL(string: server) else { return nil }
        return try? await SimToolClient(baseURL: url).proxyLaunchEnvironment(app: bundleId, udid: udid)
    }

    /// The variables an app is launched with: what the call gave over the
    /// loggers `server` arms. A simulator posts to the Mac's loopback, where a
    /// server answers plain HTTP even when its door to the network is HTTPS; a
    /// physical device reaches it only as it was named. `networkLogger:` and
    /// `stateLogger:` in the config turn one off.
    public static func launchEnvironment(
        given: [String: String],
        server: String?,
        physicalDevice: Bool,
        config: ProjectConfig?
    ) throws -> [String: String] {
        guard let server, !server.isEmpty else { return given }
        let appFacing = try appFacingURL(server: server, physicalDevice: physicalDevice)
        let loggers = AppLoggers(network: config?.networkLogger ?? true, state: config?.stateLogger ?? true)
        return loggers.launchEnvironment(serverURL: appFacing).merging(given) { _, own in own }
    }

    /// Where an app reaches `server` from inside its device.
    public static func appFacingURL(server: String, physicalDevice: Bool) throws -> String {
        guard let url = URL(string: server), let host = url.host, !host.isEmpty else {
            throw SimToolError("Invalid server URL: \(server)")
        }
        guard !physicalDevice, let port = url.port.flatMap({ UInt16(exactly: $0) }) else { return server }
        return ProjectConfig.Server(host: host, port: port).appFacingURL
    }

    /// A launch profile of the config by name, its `${VAR}` resolved from `variables`, then from
    /// `environment`. A reference nothing defines fails before anything is launched.
    public static func resolveProfile(
        named name: String,
        variables: [String: String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        config: ProjectConfig?
    ) throws -> ResolvedLaunch {
        guard let config else { throw SimToolError("No .simtool/config.yml or config.local.yml here, so no launch profiles.") }
        let profile = try config.profile(named: name)
        let values = environment.merging(variables) { _, own in own }
        return try ResolvedLaunch(profile: profile.name, arguments: profile.arguments, environment: profile.environment, deeplink: profile.deeplink)
            .resolvingVariables(using: values, context: "Launch profile '\(profile.name)'")
    }

    // MARK: - Install and info

    /// Installs `path` — an .app, an .ipa or a tar of an .app — or, without
    /// one, the built app the config's `appPath` names. That one is a
    /// simulator build, so a physical device needs `path`.
    public static func install(path: String?, device: String?, context: OperationContext) async throws -> SimulatorAppInstaller.Installed {
        let explicit = ProjectContext.path(path, in: context.project.directory)
        let file: String
        if let explicit {
            file = explicit
        } else {
            // Said before the device is asked for consent — there is nothing to
            // allow — and before `appPath`, which could not help it either. A
            // device not found is reported by the resolution below.
            if let target = try? await SimulatorDeviceClient.resolve(device, configuredSimulator: context.project.config?.simulator), target.isPhysical {
                throw SimToolError("\(target.name) is a physical device: pass `path`, the .ipa or the device build's .app your build system made. `appPath` names a simulator build, which a device cannot run.")
            }
            file = try SimulatorBuiltApp.resolve(explicit: nil, config: context.project.config, parameter: "path", alternative: nil).path
        }
        let resolved = try await resolveDeviceToDrive(device, allowsPhysical: explicit != nil, context: context)
        context.progress("Installing on \(resolved.name)…")
        let installed = try await SimulatorAppInstaller.install(URL(fileURLWithPath: file), deviceUDID: resolved.udid)
        await ActivityReporter(device: resolved).done(kind: "install", title: "Install " + installed.name, detail: installed.bundleId)
        return installed
    }

    /// The app's card, or with `reveal` (`bundle` or `data`) the path it showed in the Finder.
    public static func info(app: String?, reveal: String?, device: String?, context: OperationContext) async throws -> any Encodable & Sendable {
        let resolved = try await resolveDeviceToDrive(device, context: context)
        guard let bundleId = (app.flatMap { $0.isEmpty ? nil : $0 }) ?? context.project.config?.bundleId else {
            throw SimToolError("Pass `app`, or run inside a project whose config names bundleId.")
        }
        if let reveal {
            let path = try await SimulatorAppInfoClient.reveal(reveal, bundleId: bundleId, deviceUDID: resolved.udid)
            return CommandResultPayload(ok: true, stdout: path, stderr: "")
        }
        return try await SimulatorAppInfoClient.read(bundleId: bundleId, deviceUDID: resolved.udid, permissions: true)
    }

    // MARK: - Deeplink

    /// Opens a deeplink of the config by name on the project's simulator.
    public static func openDeeplink(name: String, context: OperationContext) async throws -> SimulatorDeeplinkOpenPayload {
        guard let config = context.project.config else {
            throw SimToolError(context.project.configError ?? "No \(ProjectConfigLoader.displayPath) here, so no deeplinks.")
        }
        guard !config.deeplinks.isEmpty else {
            throw SimToolError("No deeplinks configured in \(config.sourcePath). Add a `deeplinks:` list to use deeplink_open.")
        }
        let deeplink = try config.deeplink(named: name)
        let device = try await resolveDeviceToDrive(nil, context: context)
        let payload = try await SimulatorDeeplinkClient.open(name: deeplink.name, url: deeplink.url, device: device)
        await ActivityReporter(device: device).done(kind: "deeplink", title: "Open deeplink “\(payload.name)”", detail: payload.url)
        return payload
    }
}
