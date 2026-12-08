import ArgumentParser
import Darwin
import Foundation
import SimToolClient
import SimToolCore
import SimToolNetworkLogger
import SimToolOperations
import SimToolServer
import SimToolStream

/// `--json`, as `serve` is the one command left that prints it.
struct CommonJSON: ParsableArguments {
    @Flag(name: .long, help: "Print machine-readable JSON to stdout.")
    var json = false
}

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start the viewer server: the simulator in a browser, and the HTTP API.")

    @Option(name: .shortAndLong, help: "Simulator UDID or name — or a physical iPhone or iPad's (the `devices` tool lists them; needs AXe 2). Defaults to `simulator:` from .simtool/config.yml, else the first booted simulator.")
    var device: String?

    @Option(help: "App bundle id to scope log capture to by default (enables stdout/print capture, restarts the app).")
    var app: String?

    @Option(name: .shortAndLong, help: "HTTP port. Defaults to `server.port` from .simtool/config.yml, else 3200.")
    var port: UInt16?

    @Option(help: "Host to bind. Defaults to `server.host` from .simtool/config.yml, else 127.0.0.1. A host other devices reach (0.0.0.0, a LAN address) opens the server to the network, as --network does.")
    var host: String?

    @Flag(help: "Open the server to the local network: an iPhone, an iPad or another Mac opens the viewer over HTTPS at the address printed on start; this Mac keeps plain HTTP on 127.0.0.1. Defaults to `server.network` from .simtool/config.yml.")
    var network = false

    @Option(help: "Path to the project config supplying the defaults above; its .local pair beside it (foo.yml → foo.local.yml) is read over it. Defaults to .simtool/config.yml and config.local.yml discovered from the working directory upward; serve also works without one.")
    var config: String?

    @Flag(help: "Start in the background and print session details.")
    var detach = false

    @Flag(help: "Open the browser viewer automatically. The server always starts and prints its URL.")
    var web = false

    /// Kept so a LaunchAgent plist or a script that still passes it parses.
    @Flag(help: .hidden)
    var noOpen = false

    @Flag(name: .long, help: "Print verbose diagnostic output to stderr.")
    var verbose = false

    @Option(help: .hidden)
    var sessionId: String?

    @Flag(help: .hidden)
    var detachedChild = false

    @Flag(name: .long, help: .hidden)
    var noReclaim = false

    @Flag(name: .long, help: "Do not arm the SimTool network logger in the app the server launches — the --app one, or a build installed from a URL and launched (armed by default, as `app_launch` does).")
    var noNetwork = false

    @Flag(name: .long, help: "Do not arm the SimTool state logger in the app the server launches — the --app one, or a build installed from a URL and launched (armed by default, as `app_launch` does).")
    var noState = false

    @Flag(name: .long, help: "Do not decrypt the hosts `network.intercept` in .simtool/config.yml names: apps go to their backends as they did without SimTool's proxy, and their own network logger reports their calls.")
    var noIntercept = false

    @Option(name: .customLong("idle-timeout"), help: idleTimeoutHelp)
    var idleTimeout: String?

    @Flag(name: .long, help: "Start with the simulator off: the server answers at once and boots it when it is first used — the viewer's Start, a request that needs the device. A simulator already on is taken on as usual. For several servers on one Mac, so they do not all boot at once.")
    var asleep = false

    @Option(name: .customLong("allow-origin"), help: "A site whose pages may show the viewer in a frame, read GET /api/v1/status and start the simulator (POST /api/v1/device/wake) — `https://site.example`, as browsers write an origin. Repeat for several. Nothing else is opened to them, but what --install-from adds.")
    var allowOrigin: [String] = []

    @Option(name: .customLong("install-from"), help: "A folder at a URL builds may be installed from when the network (--network) or an --allow-origin site's page asks — `https://builds.example/simulator/`. POST /api/v1/app/install with a URL under it is then accepted from them, without `headers`, and no redirect leaves it; the site's pages may also follow the install (GET /api/v1/app/install). Repeat for several. Without it, a build from a URL is installed only when asked for on the Mac itself.")
    var installFrom: [String] = []

    @Option(name: .customLong("stream-fps"), help: "Frames a second each viewer's stream is encoded at, 1–60 (60 by default). A viewer may choose its own in the Device tab. A link that cannot carry them gets fewer frames, each of them fresh — never a smaller or blurrier picture.")
    var streamFPS: Int?

    @Option(name: .customLong("stream-bitrate"), help: "The bitrate each viewer's stream aims at: 6M, 1.5M, 800k or bits a second, from 100k to 50M (6M by default).")
    var streamBitrate: String?

    @Option(name: .customLong("stream-max-size"), help: "The longest side of the streamed picture in pixels, 240–4096 (1280 by default); a smaller screen is sent as it is.")
    var streamMaxSize: Int?

    @Flag(name: .long, help: "Turn off the background services an app under test does not need — widgets, Siri, Spotlight, iCloud, photo analysis… — before the simulator boots: about 4 GB of memory down to under 1. Push notifications, universal links, StoreKit testing, the photo picker, Contacts and Calendar stay on. A simulator that is already on is not rebooted: it is slim from its next boot. iOS 18.5 and later.")
    var slim = false

    @Option(name: .customLong("slim-keep"), help: "With --slim, a category or a service to leave on as well (widgets, siri, search, icloud, store, pim, web, family, health, photos, apps, messaging, connectivity, telemetry, mdm, other). Repeat, or comma-separate. Implies --slim.")
    var slimKeep: [String] = []

    @Flag(name: .customLong("slim-all"), help: "Turn off the whole catalog, push, universal links, StoreKit, the photo picker, Contacts and Calendar included. Implies --slim.")
    var slimAll = false

    @OptionGroup var common: CommonJSON

    var streamFlags: StreamFlags { StreamFlags(fps: streamFPS, bitrate: streamBitrate, maxSize: streamMaxSize) }
    var slimFlags: SlimFlags { SlimFlags(slim: slim, keep: slimKeep, all: slimAll) }

    /// Slims the simulator before the server boots or adopts it. A simulator
    /// that is on and differs is not rebooted — the server owns its stream —
    /// and the note says it is slim from its next boot.
    func applySlim(to device: SimulatorDevice) async throws {
        guard let request = try slimFlags.request() else { return }
        let payload = try await SimulatorSlimming.apply(request, device: device, reboot: false) { note in
            FileHandle.standardError.write(Data((note + "\n").utf8))
        }
        FileHandle.standardError.write(Data("\(payload.name): \(payload.servicesOff) background services off\(payload.verified == nil ? ", from its next boot" : "").\n".utf8))
    }

    func run() async throws {
        DebugLog.isEnabled = verbose
        let parameters = try resolveParameters()
        let allowedOrigins = try allowOrigin.map { value in
            guard let origin = StreamServerConfig.normalizedOrigin(value) else {
                throw SimToolError("--allow-origin \(value) is not an origin: write it as https://site.example (a port if it has one, no path)")
            }
            return origin
        }
        let installSources = try installFrom.map { value in
            guard let prefix = BuildURLPrefix(value) else {
                throw SimToolError("--install-from \(value) is not a folder at a URL: write it as https://builds.example/simulator/ (no query, no credentials, no `..`, `;` or `%`)")
            }
            return prefix
        }
        let streamSettings = try streamFlags.settings()
        // A service that is not in the catalog fails here, before a simulator boots.
        _ = try slimFlags.request()
        // Read before anything starts, so a bad value fails here. A config
        // that does not parse does not fail an explicit invocation.
        let idleTimeoutValue = try SimulatorHold.idleTimeout(flag: idleTimeout, config: try? ProjectConfigLoader.loadIfPresent(explicitPath: config))
        if detach {
            try await runDetached(parameters)
            return
        }
        // Boot via simctl when needed: the web viewer streams the framebuffer
        // directly, so serving never requires the Simulator.app window.
        let booted: SimulatorDevice
        var startAsleep = false
        if let physical = try await SimulatorDeviceClient.physicalDevice(parameters.device) {
            // A physical iPhone or iPad: driven through AXe, its screen not shown, never
            // booted or shut down by SimTool — `--asleep` and `--idle-timeout`
            // have nothing to do for it.
            if slimFlags.isRequested { throw SimToolError("--slim, --slim-keep and --slim-all slim a simulator; \(physical.name) is a physical device.") }
            try await AxeClient.requireSupported(for: "Serving a physical iPhone or iPad")
            // A person's own device: asked for on the Mac's screen, every time.
            try await PhysicalDeviceConsent.requireForServer(physical)
            if !parameters.network, !(app ?? "").isEmpty {
                FileHandle.standardError.write(Data("An app on a physical device reaches this server over the network only: without --network its network calls and state are not seen, and it gets no proxy to the Mac's VPN.\n".utf8))
            }
            booted = physical
        } else if asleep, case let resolved = try await SimulatorDeviceClient.resolve(parameters.device), resolved.state == "Shutdown" {
            // Off it stays, until it is used.
            try await applySlim(to: resolved)
            booted = resolved
            startAsleep = true
        } else {
            let resolved = try await SimulatorDeviceClient.resolve(parameters.device)
            try await applySlim(to: resolved)
            if !common.json && !detachedChild {
                FileHandle.standardError.write(Data("Booting \(resolved.name)\n".utf8))
            }
            booted = try await SimulatorHold.boot(resolved, idleTimeout: idleTimeoutValue)
        }
        // Re-read rather than thread through ServeParameters: the viewer needs
        // the launch profiles, which are not part of the serve target.
        //
        // Anchored on the config's own directory, not `SimToolDirectory.resolve()`
        // (which walks up from the process's working directory): a detached
        // child inherits its parent's cwd, not the directory `--config` named,
        // so deriving the sessions root from cwd here is what let a run's
        // evidence land in a project this invocation never named.
        let projectConfig = try? ProjectConfigLoader.loadIfPresent(explicitPath: config)
        let simtoolDirectory = projectConfig?.simtoolDirectory ?? SimToolDirectory.resolve()
        // Before the server starts: its stdout-capture relaunch of the app is
        // the first launch that must carry them.
        for (key, value) in appLoggers(host: parameters.host, port: parameters.port, network: parameters.network, config: projectConfig) { setenv(key, value, 1) }
        try await runViewer(
            device: booted,
            host: parameters.host,
            port: parameters.port,
            network: parameters.network,
            defaultLogApp: app.flatMap { $0.isEmpty ? nil : $0 },
            testSessionsRoot: SimToolDirectory.testSessionsDirectory(in: simtoolDirectory),
            testsRoot: SimToolDirectory.testsDirectory(in: simtoolDirectory),
            printSessionJSON: common.json || detachedChild,
            openBrowser: shouldOpenBrowser(webRequested: web, json: common.json, detachedChild: detachedChild),
            sessionId: sessionId,
            reclaimPort: !noReclaim,
            projectConfig: projectConfig,
            idleTimeout: idleTimeoutValue,
            idleTimeoutSource: { [idleTimeout, config] in
                try SimulatorHold.idleTimeout(flag: idleTimeout, config: ProjectConfigLoader.loadIfPresent(explicitPath: config))
            },
            startAsleep: startAsleep,
            allowedOrigins: allowedOrigins,
            installSources: installSources,
            streamSettings: streamSettings,
            appLoggers: armedLoggers(config: projectConfig),
            intercept: !noIntercept,
            // `logs.mute` applies while the server runs: an edit of the config
            // is read again. No config means no mutes; one that does not read
            // keeps the rules it had.
            logMuteSource: { [config] in
                do { return try ProjectConfigLoader.loadIfPresent(explicitPath: config)?.logMutes ?? [] } catch { return nil }
            }
        )
    }

    /// The network and state loggers as `app_launch` arms them, unless a flag
    /// or the config's `networkLogger:` / `stateLogger:` turns one off.
    func armedLoggers(config: ProjectConfig?) -> AppLoggers {
        AppLoggers(network: !noNetwork && (config?.networkLogger ?? true), state: !noState && (config?.stateLogger ?? true))
    }

    /// What arms the app-side loggers in the app this server launches — its
    /// stdout-capture relaunch and the viewer's Launch/Relaunch — to report to
    /// it: with `--app`, `armedLoggers` in every launch from this process.
    /// Without `--app` the server has no app of its own until a build
    /// installed from a URL and launched becomes it, and then arms that
    /// one's itself (`StreamServerConfig.appLoggers`).
    func appLoggers(host: String, port: UInt16, network: Bool = false, config: ProjectConfig?) -> [String: String] {
        guard let app, !app.isEmpty else { return [:] }
        let loggers = armedLoggers(config: config)
        return appLoggerEnvironment(network: loggers.network, state: loggers.state, serverURL: ProjectConfig.Server(host: host, port: port, network: network).appFacingURL)
    }

    private func resolveParameters() throws -> ServeParameters {
        // Load the config only when a flag is missing (or --config was given):
        // a fully explicit invocation must not fail on an unrelated broken config.
        let projectConfig: ProjectConfig?
        if config != nil || device == nil || host == nil || port == nil {
            projectConfig = try ProjectConfigLoader.loadIfPresent(explicitPath: config)
        } else {
            projectConfig = nil
        }
        return ServeParameters.resolve(device: device, host: host, port: port, network: network, config: projectConfig)
    }

    private func runDetached(_ parameters: ServeParameters) async throws {
        let session = try await launchDetachedServer(
            parameters: parameters,
            app: app,
            verbose: verbose,
            reclaimPort: !noReclaim,
            noNetwork: noNetwork,
            noState: noState,
            noIntercept: noIntercept,
            config: config,
            idleTimeout: idleTimeout,
            asleep: asleep,
            allowedOrigins: allowOrigin,
            installSources: installFrom,
            stream: streamFlags,
            slim: slimFlags
        )
        try reportDetachedSession(session, json: common.json)
    }
}

let idleTimeoutHelp: ArgumentHelp = "How long the simulator may go unused before SimTool shuts it down — the server stays up and starts it again once it is used: seconds, or a number with s, m or h (15m); `off` to keep it up. Defaults to SIMTOOL_IDLE_TIMEOUT, then `idleTimeout:` from .simtool/config.yml — which a running server reads again, so an edit applies — then 15m."

/// Reports a session started by `launchDetachedServer`: its JSON, or where to open it.
func reportDetachedSession(_ session: SessionInfo, json: Bool) throws {
    if json {
        try printJSON(session)
        return
    }
    var lines = ["SimTool server started", "Open \(session.url)"]
    if let urls = session.networkURLs {
        lines.append("On the network: \(urls.isEmpty ? "no address of this Mac to offer" : urls.joined(separator: "  ·  "))")
        if let warning = FirewallCheck.warning(for: SelfExecutable.url) {
            lines.append(warning)
        }
    }
    FileHandle.standardOutput.write(Data((lines.joined(separator: "\n") + "\n").utf8))
}

/// The device as `serve` names it: a physical one says so, with its model.
func deviceLine(_ device: SimulatorDevice) -> String {
    guard device.isPhysical else { return device.name }
    let model = device.model.map { $0 == device.name ? "" : " · \($0)" } ?? ""
    return "\(device.name)\(model) — a physical device, through AXe: touches, typing, keys, buttons, the accessibility tree and a screenshot when asked — its screen is not streamed; what only a simulator does is refused"
}

/// The browser viewer is opt-in: it opens only when the user passes `--web`, and
/// never for machine-facing invocations (JSON output, detached children). The
/// server starts and prints its URL regardless.
func shouldOpenBrowser(webRequested: Bool, json: Bool, detachedChild: Bool) -> Bool {
    webRequested && !json && !detachedChild
}

/// The exports that arm the app-side SimTool network and state loggers to
/// report to `serverURL`. Set on this process with the SIMCTL_CHILD_ prefix,
/// simctl forwards them to every app it launches from here. They are inert for
/// apps that do not link the logger packages, and compiled out of Release builds.
func appLoggerEnvironment(network: Bool, state: Bool, serverURL: String) -> [String: String] {
    let armed = AppLoggers(network: network, state: state).launchEnvironment(serverURL: serverURL)
    return Dictionary(uniqueKeysWithValues: armed.map { ("SIMCTL_CHILD_" + $0.key, $0.value) })
}
