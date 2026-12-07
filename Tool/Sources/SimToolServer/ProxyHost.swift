import Foundation
import SimToolCore
import SimToolNetworkLogger
import SimToolProxy

/// What SimTool's proxy decrypts for this server: the project's `network:`
/// and the interception authority made for it. `serve --no-intercept`, or a
/// config without `network.intercept`, gives none.
public struct ProxySettings: Sendable {
    public var network: ProjectNetworkConfig
    /// Signs the hosts' certificates; nil: nothing is decrypted.
    public var authority: InterceptionAuthority?

    public init(network: ProjectNetworkConfig, authority: InterceptionAuthority?) {
        self.network = network
        self.authority = authority
    }

    /// Whether apps go through the proxy and their calls are logged there:
    /// hosts to decrypt, and an authority to do it with.
    public var intercepts: Bool { authority != nil && !network.intercept.isEmpty }
}

/// The proxy as a server runs it (`ProxyServer`), for the apps it launches:
/// in the simulator directly on loopback, on a physical device through the
/// network door. In proxy mode an app is launched with
/// `SIMTOOL_PROXY_URL=http://<launch>:<token>@127.0.0.1:<port>` and
/// `SIMTOOL_NETWORK_LOGGER=0`: the proxy logs its calls, the logger in the
/// app stays off whatever its version. The user name is the launch — a label
/// the proxy hands back with each event, so the server knows the app and
/// its process without the app saying anything.
final class ProxyHost: @unchecked Sendable {
    let settings: ProxySettings?
    let token: String
    private(set) var engine: ProxyServer?
    /// The project's protobuf schemas, when `network.protobuf` names them.
    private(set) var schemaStore: SchemaStore?
    private let lock = NSLock()
    private var labels: [String: Launch] = [:]
    /// Processes launched in proxy mode: a logger in one of them that reports
    /// anyway is not heard twice.
    private var proxiedProcesses: Set<Int> = []
    private var droppedSaid = false
    /// Told when what `status()` says may have changed: a launch that has not
    /// connected for a while, or connects at last.
    var changed: (@Sendable () -> Void)?

    struct Launch {
        var bundleId: String
        var pid: Int?
        var launchedAt: Date
        var connections = 0
        /// Handed out before any launch (`serve --app` puts it in this
        /// process's environment for every simctl launch from here): a
        /// launch only once a process said it used it, or connected with it.
        var standing = false

        /// The latest launch that went quiet: past the grace, not one
        /// connection through the proxy. Only each app's latest launch speaks
        /// for it: an earlier one — a launch that failed before the app ran,
        /// a run since ended — is over once the app is launched again.
        static func quiet(_ launches: [Launch], now: Date = Date()) -> Launch? {
            let latest = Dictionary(grouping: launches.filter { !$0.standing }, by: \.bundleId)
                .compactMap { $0.value.max { $0.launchedAt < $1.launchedAt } }
            return latest
                .filter { now.timeIntervalSince($0.launchedAt) > 10 && $0.connections == 0 }
                .max { $0.launchedAt < $1.launchedAt }
        }
    }

    init(settings: ProxySettings?, token: String) {
        self.settings = settings
        self.token = token
    }

    var intercepts: Bool { settings?.intercepts ?? false }
    var port: UInt16? { engine?.port }

    static let proxyEnvironmentKey = "SIMTOOL_PROXY_URL"

    func start(
        previewBytes: Int?,
        projectRoot: URL?,
        mockRules: @escaping @Sendable () -> [MockRule],
        deliver: @escaping @Sendable ([ProxyRecord]) -> Void,
        degraded: @escaping @Sendable (String, String) -> Void
    ) throws {
        let network = settings?.network ?? ProjectNetworkConfig()
        var redaction = NetworkLoggerRedactionConfiguration()
        redaction.sensitiveKeys.formUnion(network.redact.keys)
        let bodies = ProxyBodies(
            previewBytes: previewBytes ?? network.previewBytes ?? 16 * 1024,
            redaction: redaction,
            redactBodies: network.redact.bodies,
            requireSchema: network.redact.requireSchema
        )
        let patterns = intercepts ? InterceptPatterns(network.intercept) : InterceptPatterns([])
        var configuration = ProxyConfiguration(patterns: patterns, token: token, authority: intercepts ? settings?.authority : nil, bodies: bodies)
        configuration.websocketDecoders = network.websocket
        let engine = ProxyServer(configuration: configuration, deliver: deliver)
        engine.connected = { [weak self] label, _ in self?.connected(label) }
        engine.degraded = { host, reason in degraded(host, reason) }
        if intercepts { engine.mocks = MockEngine(rules: mockRules) }
        try engine.start()
        engine.warmUp()
        self.engine = engine
        if intercepts, let protobuf = network.protobuf, let projectRoot {
            let store = SchemaStore(
                configuration: protobuf,
                sensitiveOptions: network.redact.sensitiveOptions,
                projectRoot: projectRoot,
                cacheDirectory: projectRoot.appendingPathComponent(".simtool/cache/protobuf", isDirectory: true)
            )
            store.changed = { [weak self] schemas, _ in
                bodies.schemas = schemas
                self?.changed?()
            }
            schemaStore = store
            store.start()
        }
    }

    func stop() {
        schemaStore?.stop()
        engine?.stop()
        engine = nil
    }

    /// Whether a mock rule posted can answer here, and what it should know.
    /// A rule written through the schemas, posted while the server is still
    /// reading them — a test run's, right after the server it started — waits
    /// for them (blocking the caller, at most `schemaWait` seconds) rather than
    /// be refused for their absence.
    func validate(_ draft: MockRuleDraft) -> MockValidation.Outcome? {
        guard intercepts, let engine else { return nil }
        if let schemaStore, MockValidation.needsSchemas(draft) {
            schemaStore.waitWhileBuilding(upTo: Self.schemaWait)
        }
        return MockValidation.check(
            draft,
            schemas: schemaStore?.schemas ?? engine.configuration.bodies.schemas,
            schemaReason: schemaStore.map { $0.status.reason ?? ($0.status.state == "building" ? "the schemas are still building after \(Int(Self.schemaWait)) s — post it again once `proxy` says they are ready" : nil) } ?? "no network.protobuf in the project config",
            intercept: engine.policy.patterns
        )
    }

    /// How long a rule posted as the server starts waits for its schemas.
    static let schemaWait: TimeInterval = 30

    // MARK: Launches

    /// A label for one launch of `bundleId`, or a standing one for launches
    /// to come.
    func label(for bundleId: String, standing: Bool = false) -> String {
        var bytes = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let label = "l-" + bytes.map { String(format: "%02x", $0) }.joined()
        lock.withLock { labels[label] = Launch(bundleId: bundleId, pid: nil, launchedAt: Date(), standing: standing) }
        guard !standing else { return label }
        // A launch quiet past the status's grace is said to the viewers.
        DispatchQueue.global().asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.intercepts, self.lock.withLock({ self.labels[label]?.connections == 0 }) else { return }
            self.changed?()
        }
        return label
    }

    /// What an app launched in the simulator gets in proxy mode: the proxy on
    /// loopback with a launch of its own, and its network logger off.
    func simulatorEnvironment(bundleId: String, standing: Bool = false) -> [String: String] {
        guard intercepts, let port = engine?.port else { return [:] }
        return [
            Self.proxyEnvironmentKey: "http://\(label(for: bundleId, standing: standing)):\(token)@127.0.0.1:\(port)",
            "SIMTOOL_NETWORK_LOGGER": "0",
        ]
    }

    /// The proxy URL an app on a physical device gets: the door's address,
    /// a launch of its own.
    func deviceProxyURL(base: String, bundleId: String) -> String? {
        guard var components = URLComponents(string: base) else { return nil }
        components.user = label(for: bundleId)
        components.password = token
        return components.string
    }

    /// The launch a `SIMTOOL_PROXY_URL` names, given its process once the
    /// launch said it.
    func launched(environment: [String: String], pid: Int?) {
        guard let raw = environment[Self.proxyEnvironmentKey], let label = URLComponents(string: raw)?.user else { return }
        lock.withLock {
            if let pid, labels[label] != nil {
                if labels[label]?.standing == true {
                    labels[label]?.standing = false
                    labels[label]?.launchedAt = Date()
                }
                labels[label]?.pid = pid
                proxiedProcesses.insert(pid)
            }
        }
    }

    func launch(for label: String?) -> Launch? {
        guard let label else { return nil }
        return lock.withLock { labels[label] }
    }

    private func connected(_ label: String?) {
        guard let label else { return }
        let first = lock.withLock { () -> Bool in
            labels[label]?.connections += 1
            labels[label]?.standing = false
            return labels[label]?.connections == 1
        }
        if first { changed?() }
    }

    /// Whether a logger batch from this process is to be dropped: it was
    /// launched in proxy mode, whose calls the proxy logs. Said once.
    func dropsLoggerBatch(pid: Int?) -> Bool {
        guard intercepts, let pid else { return false }
        let (drop, say) = lock.withLock { () -> (Bool, Bool) in
            guard proxiedProcesses.contains(pid) else { return (false, false) }
            defer { droppedSaid = true }
            return (true, !droppedSaid)
        }
        if say { DebugLog.info("proxy", "the app's own network logger reports though SimTool's proxy logs its calls: its events are dropped, not shown twice") }
        return drop
    }

    // MARK: Status

    func status() -> ProxyStatusPayload {
        let launches = lock.withLock { labels.values.filter { !$0.standing }.sorted { $0.launchedAt < $1.launchedAt } }
        let notThrough = Launch.quiet(launches)
        var warnings: [String] = []
        if intercepts, let quiet = notThrough {
            warnings.append("\(quiet.bundleId) did not connect through SimTool's proxy since it was launched: call SimToolProxy.routeConnections() at its start (SimToolNetworkLogger 1.3 or later), or start the server without the proxy (server_start's noIntercept, serve --no-intercept)")
        }
        let hosts = engine?.policy.states() ?? []
        for host in hosts where host.mode == .degraded {
            warnings.append("\(host.host) is not decrypted: \(host.reason ?? "the app refused the proxy's certificate")")
        }
        let schemas = schemaStore?.status
        if let schemas, schemas.state == "failed" || schemas.state == "stale" {
            warnings.append("protobuf schemas \(schemas.state == "stale" ? "are stale" : "did not build"): \(schemas.reason ?? "") — \(schemas.state == "stale" ? "an earlier set is in use" : "messages show as numbered fields")")
        }
        return ProxyStatusPayload(
            active: engine != nil,
            intercepting: intercepts,
            port: engine.map { Int($0.port) },
            intercept: intercepts ? (settings?.network.intercept ?? []) : [],
            authority: intercepts ? settings?.authority.map { ProxyAuthorityPayload(certificate: $0.certificateURL.path, fingerprint: $0.fingerprint(), constraints: $0.constraints) } : nil,
            hosts: hosts,
            launches: launches.suffix(10).map { ProxyLaunchPayload(bundleId: $0.bundleId, pid: $0.pid, connections: $0.connections) },
            warnings: warnings,
            schemas: schemas
        )
    }
}

/// `GET /api/v1/proxy`: what the proxy does and what went wrong.
public struct ProxyStatusPayload: Codable, Equatable, Sendable {
    public var active: Bool
    /// Decrypting the listed hosts (proxy mode); false: a tunnel only, or no proxy.
    public var intercepting: Bool
    public var port: Int?
    public var intercept: [String]
    public var authority: ProxyAuthorityPayload?
    public var hosts: [InterceptPolicy.HostState]
    public var launches: [ProxyLaunchPayload]
    public var warnings: [String]
    /// The project's protobuf schemas: `ready`, `stale`, `building`, `failed`; nil without `network.protobuf`.
    public var schemas: SchemaStore.Status?
}

public struct ProxyAuthorityPayload: Codable, Equatable, Sendable {
    public var certificate: String
    public var fingerprint: String?
    public var constraints: [String]
}

public struct ProxyLaunchPayload: Codable, Equatable, Sendable {
    public var bundleId: String
    public var pid: Int?
    public var connections: Int
}

