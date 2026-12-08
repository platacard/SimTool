import Foundation
import SimToolClient
import SimToolCore

/// A launch, asked for: the app built from the project (or from a named
/// workspace), installed and started on a simulator — with the arguments and
/// environment it is given, a launch profile's under them, and the app's
/// loggers armed to report to a server.
public struct AppLaunchRequest: Sendable, Equatable {
    public var device: String?
    public var build: AppBuildRequest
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
        build: AppBuildRequest = AppBuildRequest(),
        profile: ResolvedLaunch? = nil,
        environment: [String] = [],
        launchArguments: [String] = [],
        loggerServer: String? = nil
    ) {
        self.device = device
        self.build = build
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

/// Building, installing and launching the project's app, and the app's card.
public enum AppOperations {
    public static func buildCache(_ context: OperationContext) -> SimulatorAppBuildCache {
        SimulatorAppBuildCache(simtoolDirectory: context.project.simtoolDirectory)
    }

    // MARK: - Build

    /// The checksum-cached build. With `device`, it builds for that simulator
    /// alone — its architecture only, which is faster; without, for any.
    public static func build(_ request: AppBuildRequest, device: String?, context: OperationContext) async throws -> SimulatorAppBuildPayload {
        var selection = try request.selection(project: context.project)
        if let device, !device.isEmpty {
            selection.deviceUDID = try await SimulatorDeviceClient.resolve(device, configuredSimulator: context.project.config?.simulator).udid
        }
        let cache = buildCache(context)
        // Fingerprinting the sources is a step of its own: on a large project
        // it would read as a stalled build otherwise.
        context.progress("Checking sources…")
        let plan = try SimulatorAppLifecycleClient.plan(selection: selection, force: request.force, cache: cache)
        let stage = stageName(for: selection)
        context.progress(plan.isCacheHit ? "Reusing cached build" : stage)
        let relay = ProgressStatusRelay(prefix: stage, update: context.progress)
        return try await SimulatorAppLifecycleClient.build(plan: plan, cache: cache, progress: { relay.send($0) })
    }

    static func stageName(for selection: SimulatorAppBuildSelection) -> String {
        let builtBy = selection.builder == .xcodeMCP ? " in Xcode" : ""
        return "Building \(selection.identity.scheme) (\(selection.identity.configuration))\(builtBy)"
    }

    // MARK: - Launch

    /// Builds if the sources changed, installs if the build did, and launches.
    public static func launch(_ request: AppLaunchRequest, context: OperationContext) async throws -> SimulatorAppLaunchPayload {
        let given = try SimulatorAppLifecycleClient.parseLaunchEnvironment(request.effectiveEnvironment)
        let ownEnvironment = try SimulatorAppLifecycleClient.parseLaunchEnvironment(request.environment)
        let selection = try request.build.selection(project: context.project)
        let cache = buildCache(context)
        let device = try await resolveDeviceToDrive(request.device, context: context)
        var launchEnvironment = try launchEnvironment(
            given: given,
            server: request.loggerServer,
            physicalDevice: device.isPhysical,
            config: context.project.config
        )
        // A build for this simulator, in Xcode above all, says nothing to the
        // lease that is keeping it: renew it until the launch is over.
        let heartbeat = SimulatorHold.keepAlive(device.udid)
        defer { heartbeat.cancel() }
        let stage = stageName(for: selection.targeting(device))
        let relay = ProgressStatusRelay(prefix: stage, update: context.progress)
        context.progress("Launching on \(device.name)…")
        let arguments = request.effectiveArguments
        let built = try await SimulatorAppLifecycleClient.build(
            selection: selection.targeting(device),
            force: request.build.force,
            cache: cache,
            progress: { relay.send($0) }
        )
        // In proxy mode the server's proxy logs and mocks the app's calls: the
        // launch goes through it, the app's own network logger off — as a test
        // run's and the viewer's launches do.
        let proxyAnswer = device.isPhysical ? nil : await proxyLaunch(bundleId: built.bundleIdentifier, udid: device.udid, server: request.loggerServer)
        let proxy = proxyAnswer?.intercepting == true ? proxyAnswer?.environment : nil
        launchEnvironment.merge(proxy ?? [:]) { _, proxy in proxy }
        let payload = try await SimulatorAppLifecycleClient.installAndLaunch(
            build: built,
            device: device,
            launchEnvironment: launchEnvironment,
            launchArguments: arguments,
            force: request.build.force,
            cache: cache,
            progress: { context.progress($0) }
        )
        let bundleId = payload.build.bundleIdentifier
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
        let buildAction = payload.build.xcodebuildRan ? "built" : "reused"
        let installAction = payload.installRan ? "installed" : "already installed"
        await reporter.done(kind: "launch", title: "Launch " + bundleId, detail: buildAction + ", " + installAction)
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

    // MARK: - Test

    /// `xcodebuild test` of the scheme on a simulator. Tests that fail are an answer (`passed: false`).
    public static func test(_ request: AppBuildRequest, device: String?, context: OperationContext) async throws -> SimulatorAppTestPayload {
        let selection = try request.selection(project: context.project, test: true)
        let resolved = try await resolveDeviceToDrive(device, context: context)
        context.progress("Testing \(selection.identity.scheme) on \(resolved.name)…")
        return try await SimulatorAppLifecycleClient.test(selection: selection, device: resolved, cache: buildCache(context))
    }

    // MARK: - Install and info

    public static func install(path: String, device: String?, context: OperationContext) async throws -> SimulatorAppInstaller.Installed {
        let resolved = try await resolveDeviceToDrive(device, allowsPhysical: true, context: context)
        guard let file = AppBuildRequest.path(path, in: context.project.directory) else {
            throw SimToolError("`path` is required: the .app, .ipa or .tar to install.")
        }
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

    // MARK: - Cache

    /// Prunes SimTool's managed DerivedData; a dry run unless `delete`.
    public static func pruneCache(olderThan: Int?, all: Bool, delete: Bool, context: OperationContext) throws -> SimulatorAppBuildCachePrunePayload {
        if let olderThan, olderThan < 0 { throw SimToolError("`olderThan` takes a number of days, 0 or more.") }
        return SimulatorAppBuildCachePruner.prune(cache: buildCache(context), olderThanDays: olderThan, all: all, delete: delete)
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
