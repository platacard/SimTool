import Darwin
import Foundation
import SimToolClient
import SimToolCore
import SimToolNetworkLogger
import SimToolOperations
import SimToolServer
import SimToolStream

/// The simulator-stream viewer bootstrap of `serve`: start the server (reclaiming the port if needed), persist the session,
/// install signal handlers, report it, optionally open the browser, and block
/// in the foreground until interrupted.
func runViewer(
    device: SimulatorDevice,
    host: String,
    port: UInt16,
    network: Bool = false,
    defaultLogApp: String?,
    testSessionsRoot: URL,
    testsRoot: URL,
    printSessionJSON: Bool,
    openBrowser: Bool,
    sessionId: String?,
    reclaimPort: Bool = true,
    projectConfig: ProjectConfig? = nil,
    idleTimeout: TimeInterval? = nil,
    idleTimeoutSource: (@Sendable () throws -> TimeInterval?)? = nil,
    startAsleep: Bool = false,
    allowedOrigins: [String] = [],
    installSources: [BuildURLPrefix] = [],
    streamSettings: StreamSettings = .standard,
    appLoggers: AppLoggers = AppLoggers(),
    intercept: Bool = true,
    logMuteSource: (@Sendable () -> [LogMuteRule]?)? = nil
) async throws {
    let id = sessionId ?? UUID().uuidString
    // SimTool holds the simulator it serves from here on, whoever booted it:
    // the server stops and shuts it down once nothing uses it. Taken before
    // the sweep below, which leaves a held simulator to its lease. One that
    // starts asleep is off: there is nothing to hold until it is started.
    // A physical device is nobody's to hold.
    let bootPID = startAsleep || device.isPhysical ? nil : await SimulatorHold.adopt(device, idleTimeout: idleTimeout).bootPID
    // Power down simulators left booted by earlier SimTool runs that were
    // SIGKILLed or crashed before they could clean up after themselves.
    await reapDeadSessions()
    // Open to the network, the server's own address is loopback: the network
    // has a door of its own.
    let exposure = network ? try await prepareNetworkExposure(tls: projectConfig?.server.tls) : nil
    let proxy = await prepareProxySettings(config: projectConfig, intercept: intercept)
    let config = StreamServerConfig(
        host: network ? "127.0.0.1" : host,
        port: port,
        device: device,
        captureEnabled: true,
        defaultLogApp: defaultLogApp,
        testSessionsRoot: testSessionsRoot,
        testsRoot: testsRoot,
        // Web-triggered runs stage a scenario exactly like the MCP tools do, so the
        // server needs the same launch profiles and logger wiring.
        profiles: projectConfig?.profiles ?? [],
        appFacingServerURL: projectConfig?.appFacingServerURL,
        projectRoot: projectConfig?.simtoolDirectory.deletingLastPathComponent(),
        network: exposure,
        allowedOrigins: allowedOrigins,
        installSources: installSources,
        streamSettings: streamSettings,
        appLoggers: appLoggers,
        proxy: proxy,
        logMutes: projectConfig?.logMutes ?? [],
        logMuteSource: logMuteSource
    )
    let server = try await startStreamServer(config: config, reclaimPort: reclaimPort, asleep: startAsleep ? ServerPower.asleepNotice(device) : nil)
    var session = SessionInfo(
        sessionId: id,
        pid: getpid(),
        device: device,
        url: server.baseURL,
        api: server.apiURL,
        startedAt: Date(),
        bootedDevices: [],
        projectRoot: projectConfig?.projectRoot,
        networkURLs: exposure == nil ? nil : server.networkURLs
    )
    session.asleep = startAsleep
    try SessionStore.shared.write(session)
    installSignalTrap(sessionId: id, server: server)
    let networkLines = (exposure.map { networkSummary($0, server: server) } ?? []) + proxySummary(proxy)
    if printSessionJSON {
        try printJSON(session)
        for line in networkLines { FileHandle.standardError.write(Data((line + "\n").utf8)) }
    } else {
        // Plain text, whatever the stdout: a script that pipes `serve` needs the
        // viewer URL to open it, and a terminal reads it just as well.
        let lines = ["SimTool server started", "Open \(server.baseURL)", "Device: \(deviceLine(device))"] + networkLines
        FileHandle.standardOutput.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }
    if openBrowser {
        _ = try? await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/open"), arguments: [server.baseURL])
    }
    if device.isPhysical {
        // A physical device stays as it is: nothing to power down while idle.
        // The server runs until it is stopped (`installSignalTrap`).
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        exit(0)
    }
    // The server stays up until it is stopped; its simulator is off while
    // nobody uses it, and on again when someone does.
    // Read again as the server runs: an edited `idleTimeout:` applies.
    let power = ServerPower(server: server, device: device, bootPID: bootPID, idleTimeout: idleTimeout, effects: .live(
        session: session,
        idleTimeout: idleTimeoutSource ?? { idleTimeout }
    ))
    server.onWake { try await power.start() }
    await power.run()
    await gracefulShutdown(sessionId: id, server: server, notice: ServerStopNotice(
        reason: "stopped",
        title: "The SimTool server stopped",
        detail: "Start the server again — this page reconnects by itself."
    ))
    exit(0)
}

/// SimTool's proxy for the project, when `network.intercept` names hosts and
/// `--no-intercept` was not given: its interception authority made (or the
/// one on disk taken) before the server starts. A failure leaves the proxy
/// decrypting nothing, said on stderr, rather than failing the server.
func prepareProxySettings(config: ProjectConfig?, intercept: Bool) async -> ProxySettings? {
    guard let network = config?.network else { return nil }
    guard intercept, !network.intercept.isEmpty else { return ProxySettings(network: network, authority: nil) }
    do {
        let authority = try await InterceptionAuthority.loadOrCreate(patterns: network.intercept, label: MacNetworkAddresses.currentName() ?? "this Mac")
        return ProxySettings(network: network, authority: authority)
    } catch {
        FileHandle.standardError.write(Data("SimTool's proxy decrypts nothing: its interception authority could not be made: \(error.localizedDescription)\n".utf8))
        return ProxySettings(network: network, authority: nil)
    }
}

/// The line `serve` prints for the proxy in proxy mode.
func proxySummary(_ proxy: ProxySettings?) -> [String] {
    guard let proxy, proxy.intercepts else { return [] }
    return ["Proxy: decrypting \(proxy.network.intercept.joined(separator: ", ")) for the apps SimTool launches — the `proxy` tool (`simtool mcp --all-tools`) shows what it sees"]
}

/// What opening the server to the network takes: a certificate for this
/// Mac's names and addresses — issued by SimTool's local authority, or the one
/// `server.tls` names.
func prepareNetworkExposure(tls: ProjectConfig.Server.TLS?) async throws -> NetworkExposure {
    let home = LocalNetworkHome.directory()
    let addresses = MacNetworkAddresses.current()
    let identity: NetworkServerIdentity
    if let tls {
        identity = try await NetworkServerIdentity.load(certificate: URL(fileURLWithPath: tls.certificate), key: URL(fileURLWithPath: tls.key))
    } else {
        let label = addresses.name ?? "this Mac"
        let authority = try await LocalCertificateAuthority.loadOrCreate(in: home, label: label)
        identity = try await authority.issue(
            names: [addresses.localHostName, "localhost"].compactMap { $0 },
            addresses: addresses.ipv4 + ["127.0.0.1"]
        )
    }
    return NetworkExposure(identity: identity, localHostName: addresses.localHostName)
}

/// The lines `serve` prints for the network: where other devices open it,
/// the first-time certificate step, and the firewall when it is in
/// the way.
func networkSummary(_ exposure: NetworkExposure, server: StreamServer) -> [String] {
    let urls = server.networkURLs
    var lines = urls.isEmpty
        ? ["On the network: no address of this Mac to offer — is it on Wi-Fi?"]
        : ["On the network: " + urls.joined(separator: "  ·  ")]
    if let fingerprint = exposure.identity.authorityFingerprint, let first = urls.first {
        lines.append("First time on a device: open \(first.replacingOccurrences(of: "https://", with: "http://")) to install SimTool's certificate")
        lines.append("Its SHA-256 fingerprint, to compare on the device before trusting it: \(fingerprint)")
    }
    if let warning = FirewallCheck.warning(for: SelfExecutable.url) {
        lines.append(warning)
    }
    return lines
}

/// The macOS application firewall turns away connections to a program it was
/// not told to allow — in stealth mode without a word, so a device on the
/// network just waits. SimTool is not signed by a known developer, so macOS
/// asks once per build; this says so when the firewall is on and has no rule
/// for this executable yet.
enum FirewallCheck {
    static let tool = URL(fileURLWithPath: "/usr/libexec/ApplicationFirewall/socketfilterfw")

    static func warning(for executable: URL) -> String? {
        guard let state = run(["--getglobalstate"]), state.contains("enabled") else { return nil }
        let path = executable.resolvingSymlinksInPath().path
        return allows(path, listing: run(["--listapps"]) ?? "") ? nil
            : "macOS Firewall is on: allow incoming connections for simtool when macOS asks, or add \(path) in System Settings → Network → Firewall → Options."
    }

    /// Whether `socketfilterfw --listapps` allows `path` — written with
    /// `/private` or without it, as macOS spells /tmp and /var.
    static func allows(_ path: String, listing: String) -> Bool {
        let bare = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
        let lines = listing.components(separatedBy: "\n")
        guard let index = lines.firstIndex(where: { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            return text.hasSuffix(" " + bare) || text.hasSuffix(" /private" + bare)
        }) else { return false }
        return index + 1 < lines.count && lines[index + 1].contains("Allow")
    }

    private static func run(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

func startStreamServer(config: StreamServerConfig, reclaimPort: Bool = true, asleep: ServerPowerPayload? = nil) async throws -> StreamServer {
    if reclaimPort, let pids = try? await PortReclaimer.listeningPIDs(port: config.port), !pids.isEmpty {
        emitPortReclaimMessage(port: config.port, pids: pids)
        let result = try await PortReclaimer.reclaim(port: config.port)
        cleanupSessions(for: result.pids)
    }

    do {
        let server = StreamServer(config: config, processes: .standard)
        try server.start(asleep: asleep)
        return server
    } catch {
        // Killing the listener is a thing a user asked for by naming a port; it
        // is not a thing to do on someone's behalf, so a caller that opted out
        // gets the bind error and can pick another port.
        guard reclaimPort, PortReclaimer.isAddressInUse(error) else { throw error }
        let pids = (try? await PortReclaimer.listeningPIDs(port: config.port)) ?? []
        emitPortReclaimMessage(port: config.port, pids: pids)
        let result = try await PortReclaimer.reclaim(port: config.port)
        cleanupSessions(for: result.pids)
        guard !result.pids.isEmpty else {
            throw SimToolError("Port \(config.port) is already in use, but no listening process could be found to stop.")
        }
        let server = StreamServer(config: config, processes: .standard)
        try server.start(asleep: asleep)
        return server
    }
}

func emitPortReclaimMessage(port: UInt16, pids: [Int32]) {
    let detail = pids.isEmpty ? "unknown listener" : "PID(s) \(pids.map(String.init).joined(separator: ", "))"
    let message = "Port \(port) is already in use; stopping \(detail) and retrying."
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func cleanupSessions(for pids: [Int32]) {
    guard !pids.isEmpty, let sessions = try? SessionStore.shared.list() else { return }
    for session in sessions where pids.contains(session.pid) {
        SessionStore.shared.remove(session.sessionId)
    }
}

func installSignalTrap(sessionId: String, server: StreamServer) {
    SignalTrap.shared.installCleanup {
        await gracefulShutdown(sessionId: sessionId, server: server, notice: ServerStopNotice(
            reason: "stopped",
            title: "The SimTool server stopped",
            detail: "It was stopped and let go of the simulator. Start the server again — this page reconnects by itself."
        ))
    }
}

/// Tears the session down in dependency order: tell the viewers why, stop the
/// server (which kills the log-stream/recorder children it spawned), let go of
/// the simulator — shut down unless another SimTool server or an `xcodebuild`
/// is still on it — then drop the session file. A server with its simulator
/// off holds none: whatever boot of it runs now is someone else's. Safe to
/// call more than once.
func gracefulShutdown(sessionId: String, server: StreamServer, notice: ServerStopNotice) async {
    let holds = server.powerState.state != .off && !server.config.device.isPhysical
    server.announceStop(notice)
    // A moment for the event to reach the pages before their streams close.
    try? await Task.sleep(for: .milliseconds(300))
    server.stop()
    if holds, let outcome = await SimulatorLeaseSweep().release(udid: server.config.device.udid, leaving: getpid()) {
        DebugLog.write("lease", LeaseReaper.describe(outcome))
    }
    // A simulator left held — still in use — is the reaper's from here.
    LeaseReaper.ensureRunning()
    SessionStore.shared.remove(sessionId)
}
