import Foundation
import SimToolCore

/// Starts a server for a command that needs one and was not given one.
///
/// Deliberately unlike `simtool serve`: it never reclaims a port. A user who
/// types `serve --port 3200` has said which port they want; a test run that
/// needs *some* server has not, and killing whoever is on 3200 to get one would
/// be a surprise the caller never asked for.
public enum ServerAutostart {
    /// How many ports upward from the configured one to consider.
    public static let portSearchLimit = 10

    /// Said when a run starts its own server. Scoped to the project on purpose:
    /// "No SimTool server running" was false whenever one was up for another
    /// checkout — the common case in a pool of slots — and a caller who can see
    /// that server in the `sessions` tool was being told it did not exist.
    public static func startedNote(url: String) -> String {
        "No SimTool server for this project — started one on \(url)"
    }

    /// Said when the run leaves its server up. It stays because the viewer is
    /// served by it: stopping it the moment the run ends kills the page someone
    /// opened to watch that run, right when there is finally something to read.
    /// Its simulator not for good, though: once nothing uses it for
    /// `idleTimeout`, the server shuts it down and stays up to start it again.
    public static func keptNote(url: String, sessionId: String, idleTimeout: TimeInterval? = nil) -> String {
        let timeout = idleTimeout ?? SimulatorIdleTimeout.defaultSeconds
        let unused = timeout > 0
            ? " Left unused for \(SimulatorIdleTimeout.describe(timeout)), it shuts the simulator down and starts it again when it is used."
            : ""
        return "The server it started is still running on \(url) — open it, "
            + "or stop it with `server_stop` (or `kill` with `sessionId` \(sessionId.prefix(8))).\(unused) `--stop-server` stops it automatically."
    }

    public static func freePort(
        startingAt start: UInt16,
        limit: Int = portSearchLimit,
        probe: (UInt16) async throws -> [Int32] = { try await PortReclaimer.listeningPIDs(port: $0) }
    ) async throws -> UInt16 {
        var candidates: [UInt16] = []
        for offset in 0..<max(1, limit) {
            guard let port = UInt16(exactly: Int(start) + offset) else { break }
            candidates.append(port)
        }
        for port in candidates where ((try? await probe(port)) ?? [1]).isEmpty {
            return port
        }
        throw SimToolError("""
            No free port in \(start)–\(candidates.last ?? start) to start a server on. \
            Start one yourself (`simtool serve --port <free>`) and pass `server`.
            """)
    }

    /// Whether a failed spawn is worth another port. Only a port somebody has
    /// taken since the probe is: the child boots the simulator before it binds,
    /// so that window is wide enough to lose. Every other failure — no booted
    /// simulator, bad parameters — fails the same way on the next port.
    ///
    /// Note the inverted logic versus `freePort`: there, a probe that cannot answer
    /// counts as occupied (be pessimistic before taking a port); here, a probe that
    /// cannot answer counts as *not* a collision, so the real error surfaces instead
    /// of being buried under two more spawns.
    public static func lostThePort(
        _ port: UInt16,
        probe: (UInt16) async throws -> [Int32] = { try await PortReclaimer.listeningPIDs(port: $0) }
    ) async -> Bool {
        !((try? await probe(port)) ?? []).isEmpty
    }

    /// The session of a server started here, on a port nobody was listening on,
    /// and the note to say so. Retries on the next port only when the port was
    /// taken in a race between the probe and the spawn. The child boots the
    /// simulator before it binds, making that window real and worth recovering
    /// from. Other failures — no booted simulator, bad parameters — fail the
    /// same way on the next port, so they are not retried.
    public static func start(
        parameters: ServeParameters,
        config: String?,
        app: String? = nil,
        asleep: Bool = false,
        noIntercept: Bool = false,
        executable: URL = SelfExecutable.url
    ) async throws -> (session: SessionInfo, note: String) {
        var attempt = parameters
        var lastError: Error?
        for _ in 0..<3 {
            attempt.port = try await freePort(startingAt: attempt.port)
            do {
                let session = try await launchDetachedServer(
                    parameters: attempt,
                    app: app,
                    verbose: false,
                    reclaimPort: false,
                    noIntercept: noIntercept,
                    config: config,
                    asleep: asleep,
                    executable: executable
                )
                return (session, startedNote(url: session.url))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                guard await lostThePort(attempt.port), attempt.port < UInt16.max else { throw error }
                attempt.port += 1
            }
        }
        throw lastError ?? SimToolError("Could not start a SimTool server.")
    }
}

/// The effective `serve` target: explicit flags win, then `.simtool/config.yml`
/// (`simulator:`, `server.host`, `server.port`, `server.network`), then
/// built-in defaults. A host other devices reach opens the network door: the
/// server is never on the network without HTTPS.
public struct ServeParameters: Equatable {
    public var device: String?
    public var host: String
    public var port: UInt16
    public var network: Bool = false

    public init(device: String? = nil, host: String, port: UInt16, network: Bool = false) {
        self.device = device
        self.host = host
        self.port = port
        self.network = network
    }

    public static func resolve(device: String?, host: String?, port: UInt16?, network: Bool = false, config: ProjectConfig?) -> ServeParameters {
        let host = host ?? config?.server.host ?? "127.0.0.1"
        return ServeParameters(
            device: device ?? config?.simulator,
            host: host,
            port: port ?? config?.server.port ?? 3200,
            network: network || config?.server.network == true || !ProjectConfig.Server.isLoopback(host)
        )
    }
}

/// The child `serve --detached-child` invocation's argv. Factored out of
/// `launchDetachedServer` so what gets spawned is exactly what a test can
/// assert about — a `Process`'s arguments are not otherwise observable
/// without actually running it.
///
/// Without `--config`, the child derives its sessions root from its own
/// working directory rather than the config the caller resolved everything
/// else from, and the two disagree about where a run's evidence lives.
public func detachedServerArguments(
    parameters: ServeParameters,
    sessionId: String,
    app: String?,
    verbose: Bool,
    reclaimPort: Bool,
    noNetwork: Bool = false,
    noState: Bool = false,
    noIntercept: Bool = false,
    config: String?,
    idleTimeout: String? = nil,
    asleep: Bool = false,
    allowedOrigins: [String] = [],
    installSources: [String] = [],
    stream: StreamFlags = StreamFlags(),
    slim: SlimFlags = SlimFlags()
) -> [String] {
    var args = ["serve", "--port", "\(parameters.port)", "--host", parameters.host, "--session-id", sessionId, "--detached-child"]
    if parameters.network { args.append("--network") }
    if let device = parameters.device { args += ["--device", device] }
    if let app, !app.isEmpty { args += ["--app", app] }
    if verbose { args += ["--verbose"] }
    if !reclaimPort { args.append("--no-reclaim") }
    if noNetwork { args.append("--no-network") }
    if noState { args.append("--no-state") }
    if noIntercept { args.append("--no-intercept") }
    if let config, !config.isEmpty { args += ["--config", config] }
    if let idleTimeout, !idleTimeout.isEmpty { args += ["--idle-timeout", idleTimeout] }
    if asleep { args.append("--asleep") }
    for origin in allowedOrigins { args += ["--allow-origin", origin] }
    for prefix in installSources { args += ["--install-from", prefix] }
    args += stream.arguments
    args += slim.arguments
    return args
}

/// `serve`'s slimming options as given: whether to turn the simulator's
/// background services off before it boots (`--slim`), keeping more on
/// (`--slim-keep`, which implies `--slim`) or the whole catalog off
/// (`--slim-all`, which implies it too). A detached child gets exactly the
/// flags its parent was given.
public struct SlimFlags: Equatable, Sendable {
    public var slim: Bool
    public var keep: [String]
    public var all: Bool

    public init(slim: Bool = false, keep: [String] = [], all: Bool = false) {
        self.slim = slim
        self.keep = keep
        self.all = all
    }

    /// Whether any of the three was given.
    public var isRequested: Bool { slim || all || !keep.isEmpty }

    /// What to ask slimming for, or nil when the options were not given.
    public func request() throws -> SimulatorSlimRequest? {
        guard isRequested else { return nil }
        // Fails here, before anything boots, on a service or category that does not exist.
        _ = try SimulatorSlimming.labelsToTurnOff(all: all, keep: keep)
        return SimulatorSlimRequest(keep: keep, all: all)
    }

    public var arguments: [String] {
        var args: [String] = []
        if slim { args.append("--slim") }
        for value in keep { args += ["--slim-keep", value] }
        if all { args.append("--slim-all") }
        return args
    }
}

/// `serve`'s stream flags as given — the ones left out take the defaults —
/// so a detached child gets exactly the flags its parent was given.
public struct StreamFlags: Equatable {
    public var fps: Int?
    public var bitrate: String?
    public var maxSize: Int?

    public init(fps: Int? = nil, bitrate: String? = nil, maxSize: Int? = nil) {
        self.fps = fps
        self.bitrate = bitrate
        self.maxSize = maxSize
    }

    /// The settings these flags make, or what is wrong with one of them.
    public func settings() throws -> StreamSettings {
        var settings = StreamSettings.standard
        if let fps {
            guard StreamSettings.fpsRange.contains(fps) else {
                throw SimToolError("--stream-fps \(fps): frames a second go from \(StreamSettings.fpsRange.lowerBound) to \(StreamSettings.fpsRange.upperBound)")
            }
            settings.fps = fps
        }
        if let bitrate {
            guard let bits = StreamSettings.parseBitrate(bitrate), StreamSettings.bitrateRange.contains(bits) else {
                throw SimToolError("--stream-bitrate \(bitrate): write it as 6M, 1.5M, 800k or bits a second, from 100k to 50M")
            }
            settings.bitrate = bits
        }
        if let maxSize {
            guard StreamSettings.maxDimensionRange.contains(maxSize) else {
                throw SimToolError("--stream-max-size \(maxSize): the picture's longest side goes from \(StreamSettings.maxDimensionRange.lowerBound) to \(StreamSettings.maxDimensionRange.upperBound) pixels")
            }
            settings.maxDimension = maxSize
        }
        return settings
    }

    public var arguments: [String] {
        var args: [String] = []
        if let fps { args += ["--stream-fps", "\(fps)"] }
        if let bitrate { args += ["--stream-bitrate", bitrate] }
        if let maxSize { args += ["--stream-max-size", "\(maxSize)"] }
        return args
    }
}

/// Spawns a background `serve --detached-child` process (inheriting this
/// process's environment, including the `SIMCTL_CHILD_` logger exports) and
/// waits for it to report a session. The wait honours cancellation: a caller
/// that is cancelled stops the child it started, as on the timeout.
///
/// `reclaimPort: false` forwards `--no-reclaim`, so the child fails instead of
/// killing whoever holds the port. Anything starting a server implicitly must
/// pass that: the port belongs to whoever is already on it.
public func launchDetachedServer(
    parameters: ServeParameters,
    app: String?,
    verbose: Bool,
    reclaimPort: Bool = true,
    noNetwork: Bool = false,
    noState: Bool = false,
    noIntercept: Bool = false,
    config: String? = nil,
    idleTimeout: String? = nil,
    asleep: Bool = false,
    allowedOrigins: [String] = [],
    installSources: [String] = [],
    stream: StreamFlags = StreamFlags(),
    slim: SlimFlags = SlimFlags(),
    executable: URL = SelfExecutable.url
) async throws -> SessionInfo {
    let id = UUID().uuidString
    try SessionStore.shared.ensureRoot()
    let logPath = SessionStore.shared.logPath(for: id)
    let process = Process()
    process.executableURL = executable
    process.arguments = detachedServerArguments(
        parameters: parameters,
        sessionId: id,
        app: app,
        verbose: verbose,
        reclaimPort: reclaimPort,
        noNetwork: noNetwork,
        noState: noState,
        noIntercept: noIntercept,
        config: config,
        idleTimeout: idleTimeout,
        asleep: asleep,
        allowedOrigins: allowedOrigins,
        installSources: installSources,
        stream: stream,
        slim: slim
    )
    let log = try FileHandle(forWritingTo: logPath.creatingFileIfNeeded())
    process.standardOutput = log
    process.standardError = log
    // The child outlives this process and must not hold its input: a tool
    // server's is the client's channel.
    process.standardInput = FileHandle.nullDevice
    try process.run()

    // The child may have to boot the simulator first (up to ensureBooted's
    // 300-second budget), so poll generously but fail as soon as it dies.
    let deadline = Date().addingTimeInterval(330)
    while Date() < deadline {
        if let session = try SessionStore.shared.session(id: id) { return session }
        if !process.isRunning {
            throw SimToolError("Detached server exited before reporting a session. See \(logPath.path)")
        }
        do {
            try await Task.sleep(for: .milliseconds(100))
        } catch {
            process.terminate()
            throw error
        }
    }
    // Giving up on the child is not the same as it giving up on itself: left
    // running, it (and whatever simulator it booted) would outlive a caller
    // that has already stopped waiting for it. Terminate lets it run its own
    // signal-triggered shutdown rather than leaving an orphan behind.
    process.terminate()
    throw SimToolError("Detached server did not report a session within 330 seconds. See \(logPath.path)")
}

private extension URL {
    func creatingFileIfNeeded() throws -> URL {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        return self
    }
}
