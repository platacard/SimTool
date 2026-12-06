import Foundation

/// One launch of an app through SimTool: the profile it started from and what was added on top of it —
/// never the profile's own values, which may carry an account or a passcode (`${VAR}`).
public struct AppLaunchHistoryEntry: Codable, Equatable, Sendable {
    public var bundleId: String
    public var profile: String?
    public var arguments: [String]
    public var environment: [String: String]
    public var launchedAt: Double
    /// Who launched it: `agent` — the `app_launch` tool, or the API without the viewer — `viewer`, `test`.
    /// Nil in a history kept before SimTool noted it.
    public var by: DeviceActivityActor?

    public init(bundleId: String, profile: String? = nil, arguments: [String] = [], environment: [String: String] = [:],
                by: DeviceActivityActor? = nil, launchedAt: Double = Date().timeIntervalSince1970) {
        self.bundleId = bundleId
        self.profile = profile
        self.arguments = arguments
        self.environment = environment
        self.by = by
        self.launchedAt = launchedAt
    }

    /// Two launches the same way are one way to launch.
    var sameWay: [String] {
        [profile ?? ""] + arguments + ["\u{1F}"] + environment.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }
    }
}

/// The apps launched through SimTool on one device, newest first — kept across servers, so the apps
/// menu puts what was used last on top and offers again the arguments it was started with.
public final class AppLaunchHistory: @unchecked Sendable {
    public static let capacity = 200
    public let file: URL
    private let lock = NSLock()

    public init(file: URL) {
        self.file = file
    }

    /// The history of `deviceUDID` in a project's `.simtool` directory — where its servers keep it, and
    /// where the `app_launch` tool adds the agent's launches to it.
    public convenience init(simtoolDirectory: URL, deviceUDID: String) {
        self.init(file: SimToolDirectory.launchHistoryFile(in: simtoolDirectory, deviceUDID: deviceUDID))
    }

    public var entries: [AppLaunchHistoryEntry] {
        lock.withLock { read() }
    }

    public func record(_ entry: AppLaunchHistoryEntry) {
        lock.withLock {
            let kept = Array(([entry] + read()).prefix(Self.capacity))
            guard let data = try? JSON.data(kept, pretty: false) else { return }
            // A `.simtool` made for it ignores itself in git: the history holds environment values.
            try? SimToolDirectory.ensureEnclosing(file.deletingLastPathComponent())
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    /// When each app was last launched through SimTool.
    public func lastLaunched() -> [String: Double] {
        var last: [String: Double] = [:]
        for entry in entries where (last[entry.bundleId] ?? -.infinity) < entry.launchedAt {
            last[entry.bundleId] = entry.launchedAt
        }
        return last
    }

    /// The ways `bundleId` was launched, newest first, each way once — by the agent only (`byAgent: true`),
    /// by anyone else (`false`), or by anyone (nil).
    public func recent(for bundleId: String, limit: Int = 5, byAgent: Bool? = nil) -> [AppLaunchHistoryEntry] {
        var seen = Set<[String]>()
        var recent: [AppLaunchHistoryEntry] = []
        for entry in entries.sorted(by: { $0.launchedAt > $1.launchedAt }) where entry.bundleId == bundleId {
            if let byAgent, (entry.by == .agent) != byAgent { continue }
            guard seen.insert(entry.sameWay).inserted else { continue }
            recent.append(entry)
            if recent.count == limit { break }
        }
        return recent
    }

    private func read() -> [AppLaunchHistoryEntry] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSON.decoder.decode([AppLaunchHistoryEntry].self, from: data)) ?? []
    }
}

/// An app installed on the device, as the apps menu shows it.
public struct InstalledApp: Codable, Equatable, Sendable {
    /// A launch the menu offers again: its profile and what was added on top.
    public struct Recent: Codable, Equatable, Sendable {
        public var profile: String?
        public var arguments: [String]
        public var environment: [String: String]
        public var launchedAt: Double
    }

    public var bundleId: String
    public var name: String
    public var version: String?
    public var running: Bool
    public var lastLaunchedAt: Double?
    /// Its last ways of launching by a person — the viewer — or a test run.
    public var recent: [Recent]
    /// Its last ways of launching by the agent: the `app_launch` tool, or the API without the viewer.
    public var agentLaunches: [Recent]

    public init(bundleId: String, name: String, version: String? = nil, running: Bool = false,
                lastLaunchedAt: Double? = nil, recent: [Recent] = [], agentLaunches: [Recent] = []) {
        self.bundleId = bundleId
        self.name = name
        self.version = version
        self.running = running
        self.lastLaunchedAt = lastLaunchedAt
        self.recent = recent
        self.agentLaunches = agentLaunches
    }
}

/// The apps a person installed on a device — a simulator's user apps, a physical device's — and which
/// of them run.
public enum InstalledApps {
    /// What is installed, running or not, read from `simctl` or `devicectl`; the history orders it.
    public static func list(device: SimulatorDevice, history: AppLaunchHistory) async throws -> [InstalledApp] {
        let apps: [InstalledApp]
        if device.isPhysical {
            async let installed = run(["devicectl", "device", "info", "apps", "--device", device.udid, "--timeout", "20", "-q", "-j", "-"])
            async let processes = run(["devicectl", "device", "info", "processes", "--device", device.udid, "--timeout", "20", "-q", "-j", "-"])
            let listed = try parseDevicectlApps(try await installed)
            let running = (try? await processes).map { runningOnDevice(processesJSON: $0, apps: listed) } ?? []
            apps = listed.map { var app = $0.app; app.running = running.contains(app.bundleId); return app }
        } else {
            async let installed = run(["simctl", "listapps", device.udid])
            async let services = run(["simctl", "spawn", device.udid, "launchctl", "list"])
            let running = (try? await services).map { runningOnSimulator(launchctl: String(decoding: $0, as: UTF8.self)) } ?? []
            apps = try parseSimctlListapps(try await installed).map { var app = $0; app.running = running.contains(app.bundleId); return app }
        }
        return ordered(apps, history: history)
    }

    /// Launched through SimTool most recently first, then the ones that run, then by name.
    public static func ordered(_ apps: [InstalledApp], history: AppLaunchHistory) -> [InstalledApp] {
        let last = history.lastLaunched()
        let annotated = apps.map { app -> InstalledApp in
            var app = app
            app.lastLaunchedAt = last[app.bundleId]
            let offered = { (entry: AppLaunchHistoryEntry) -> InstalledApp.Recent in
                .init(profile: entry.profile, arguments: entry.arguments, environment: entry.environment, launchedAt: entry.launchedAt)
            }
            app.recent = history.recent(for: app.bundleId, byAgent: false).map(offered)
            app.agentLaunches = history.recent(for: app.bundleId, byAgent: true).map(offered)
            return app
        }
        return annotated.sorted { a, b in
            switch (a.lastLaunchedAt, b.lastLaunchedAt) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
            if a.running != b.running { return a.running }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// `devicectl device info apps --json-output`: the apps a person installed, and where each lives.
    public static func parseDevicectlApps(_ data: Data) throws -> [(app: InstalledApp, path: String?)] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any], let apps = result["apps"] as? [[String: Any]] else {
            throw SimToolError("devicectl did not list the device's apps")
        }
        return apps.compactMap { app in
            guard let bundleId = app["bundleIdentifier"] as? String, app["hidden"] as? Bool != true,
                  app["appClip"] as? Bool != true else { return nil }
            let version = [app["version"] as? String, (app["bundleVersion"] as? String).map { "(\($0))" }]
                .compactMap { $0 }.joined(separator: " ")
            let path = (app["url"] as? String).flatMap { URL(string: $0)?.path }
            return (InstalledApp(bundleId: bundleId, name: app["name"] as? String ?? bundleId,
                                 version: version.isEmpty ? nil : version), path)
        }
    }

    /// `devicectl device info processes`: the apps whose executable runs.
    public static func runningOnDevice(processesJSON data: Data, apps: [(app: InstalledApp, path: String?)]) -> Set<String> {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let processes = result["runningProcesses"] as? [[String: Any]] else { return [] }
        let executables = processes.compactMap { ($0["executable"] as? String).flatMap { URL(string: $0)?.path } }
        var running = Set<String>()
        for (app, path) in apps {
            guard let path else { continue }
            let folder = path.hasSuffix("/") ? path : path + "/"
            if executables.contains(where: { $0.hasPrefix(folder) }) { running.insert(app.bundleId) }
        }
        return running
    }

    /// `simctl listapps` (an old-style property list): the user's apps — not the system's.
    public static func parseSimctlListapps(_ data: Data) throws -> [InstalledApp] {
        guard let apps = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw SimToolError("simctl did not list the simulator's apps")
        }
        return apps.compactMap { bundleId, value in
            guard let info = value as? [String: Any], info["ApplicationType"] as? String == "User" else { return nil }
            let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? bundleId
            let version = [info["CFBundleShortVersionString"] as? String, (info["CFBundleVersion"] as? String).map { "(\($0))" }]
                .compactMap { $0 }.joined(separator: " ")
            return InstalledApp(bundleId: bundleId, name: name, version: version.isEmpty ? nil : version)
        }
    }

    /// `launchctl list` in a simulator: `UIKitApplication:<bundle id>[…]` for each app that runs.
    public static func runningOnSimulator(launchctl text: String) -> Set<String> {
        var running = Set<String>()
        for line in text.split(separator: "\n") {
            guard let start = line.range(of: "UIKitApplication:") else { continue }
            let rest = line[start.upperBound...]
            let id = rest.prefix { $0 != "[" && !$0.isWhitespace }
            if !id.isEmpty { running.insert(String(id)) }
        }
        return running
    }

    private static func run(_ arguments: [String]) async throws -> Data {
        let output = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments,
                                                 timeoutSeconds: 30)
        guard output.status == 0 else {
            throw SimToolError("xcrun \(arguments.prefix(4).joined(separator: " ")) failed: \(output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return output.stdout
    }
}
