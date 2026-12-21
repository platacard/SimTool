import Foundation
import Yams

/// A per-project config describing a single app profile: which simulator to
/// drive, which app to launch and where its build system puts the built
/// `.app`, optional viewer settings, and a named list of deeplinks. SimTool
/// builds nothing. Read from two files: the shared
/// `.simtool/config.yml` a project commits, and the personal
/// `.simtool/config.local.yml` beside it, which wins.
public struct ProjectConfig: Codable, Equatable, Sendable {
    public struct Server: Codable, Equatable, Sendable {
        public var host: String
        public var port: UInt16
        /// Open to the network (`server.network: true`): HTTPS on every
        /// interface for other devices, plain HTTP for this Mac alone.
        public var network: Bool
        /// A certificate someone else issued for the network door, instead of
        /// SimTool's own (`server.tls.certificate` / `server.tls.key`, PEM).
        public var tls: TLS?

        public struct TLS: Codable, Equatable, Sendable {
            public var certificate: String
            public var key: String

            public init(certificate: String, key: String) {
                self.certificate = certificate
                self.key = key
            }
        }

        public init(host: String = "127.0.0.1", port: UInt16 = 3200, network: Bool = false, tls: TLS? = nil) {
            self.host = host
            self.port = port
            self.network = network
            self.tls = tls
        }

        /// The base URL an app in the simulator reaches this server at (the
        /// simulator shares host loopback). A server open to the network
        /// answers plain HTTP on loopback alone.
        public var appFacingURL: String {
            let host = (host.isEmpty || host == "0.0.0.0" || opensNetwork) ? "127.0.0.1" : host
            return "http://\(host):\(port)"
        }

        /// Whether `serve` opens the network door: asked for, or a host other
        /// devices would reach — a server is never on the network without
        /// HTTPS. The door then listens on every interface, whatever the host.
        public var opensNetwork: Bool { network || !Self.isLoopback(host) }

        public static func isLoopback(_ host: String) -> Bool {
            let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return name.isEmpty || name == "localhost" || name == "::1" || name.hasPrefix("127.")
        }
    }

    public struct Deeplink: Codable, Equatable, Sendable, CustomStringConvertible {
        public var name: String
        public var url: String

        public init(name: String, url: String) {
            self.name = name
            self.url = url
        }

        public var description: String { "\(name)  —  \(url)" }
    }

    public var simulator: String
    public var bundleId: String
    /// The `.app` the project's build system makes for the simulator
    /// (`appPath:`), absolute — what `app_launch`, `app_install` and
    /// `test_run` install. Nil without one: SimTool builds nothing.
    public var appPath: String?
    public var server: Server
    public var deeplinks: [Deeplink]
    /// Named launch recipes (`profiles:`) a test refers to by name, sorted by
    /// name. They keep app-specific argv — accounts, environment switches, an
    /// app's UI-testing master switch — out of the tests themselves.
    public var profiles: [LaunchProfile]
    /// Whether `app_launch` enables the SimTool network logger for the launched
    /// app (`SIMTOOL_NETWORK_LOGGER` + `SIMTOOL_SERVER_URL`). Defaults to true;
    /// inert for apps that do not link SimToolNetworkLogger.
    public var networkLogger: Bool
    /// Whether `app_launch` enables the SimTool state logger for the launched
    /// app (`SIMTOOL_STATE_LOGGER` + `SIMTOOL_SERVER_URL`). Defaults to true;
    /// inert for apps that do not link SimToolStateLogger.
    public var stateLogger: Bool
    /// How long a simulator SimTool holds may go unused before it is shut down
    /// (`idleTimeout:`, as in `15m`; `off` is 0, never). Nil for the default.
    public var idleTimeout: TimeInterval?
    /// What SimTool's proxy decrypts and logs (`network:`); empty without it.
    public var network: ProjectNetworkConfig
    /// Log lines the server's capture does not keep (`logs.mute`).
    public var logMutes: [LogMuteRule] = []
    /// Absolute path of the loaded config file — the shared one, or the
    /// personal one when it is alone. Populated by the loader; not part of the
    /// YAML schema. Passing it as `--config` loads the same config again: its
    /// personal file is picked up beside it.
    public var sourcePath: String
    /// The files the config was read from and what the personal one changed.
    /// Populated by the loader; not part of the YAML schema.
    public var files: ProjectConfigFiles = ProjectConfigFiles()
    /// The file `appPath` came from, for messages. Populated by the loader.
    public var appPathFile: String?
    /// The files that still have a `build:` block, which SimTool no longer
    /// reads (it builds nothing since 1.5.0). Populated by the loader.
    public var ignoredBuild: [String] = []

    private enum CodingKeys: String, CodingKey {
        case simulator, bundleId, appPath, server, deeplinks, profiles, networkLogger, stateLogger, idleTimeout, network
    }

    public init(
        simulator: String,
        bundleId: String,
        appPath: String? = nil,
        server: Server = Server(),
        deeplinks: [Deeplink] = [],
        profiles: [LaunchProfile] = [],
        networkLogger: Bool = true,
        stateLogger: Bool = true,
        idleTimeout: TimeInterval? = nil,
        network: ProjectNetworkConfig = ProjectNetworkConfig(),
        sourcePath: String = ""
    ) {
        self.simulator = simulator
        self.bundleId = bundleId
        self.appPath = appPath
        self.server = server
        self.deeplinks = deeplinks
        self.profiles = profiles
        self.networkLogger = networkLogger
        self.stateLogger = stateLogger
        self.idleTimeout = idleTimeout
        self.network = network
        self.sourcePath = sourcePath
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        simulator = try container.decode(String.self, forKey: .simulator)
        bundleId = try container.decode(String.self, forKey: .bundleId)
        appPath = try container.decodeIfPresent(String.self, forKey: .appPath)
        server = try container.decodeIfPresent(Server.self, forKey: .server) ?? Server()
        deeplinks = try container.decodeIfPresent([Deeplink].self, forKey: .deeplinks) ?? []
        profiles = try container.decodeIfPresent([LaunchProfile].self, forKey: .profiles) ?? []
        networkLogger = try container.decodeIfPresent(Bool.self, forKey: .networkLogger) ?? true
        stateLogger = try container.decodeIfPresent(Bool.self, forKey: .stateLogger) ?? true
        idleTimeout = try container.decodeIfPresent(TimeInterval.self, forKey: .idleTimeout)
        network = try container.decodeIfPresent(ProjectNetworkConfig.self, forKey: .network) ?? ProjectNetworkConfig()
        sourcePath = ""
    }

    /// The base URL the launched app should post network events to: the run
    /// server, addressed from inside the simulator (which shares host loopback).
    public var appFacingServerURL: String { server.appFacingURL }

    /// The directory the config was loaded from — the project's `.simtool`
    /// directory. Everything else project-scoped (test sessions, launch
    /// history) anchors here. For an explicit `--config <path>`, the
    /// file's parent directory plays this role.
    public var simtoolDirectory: URL {
        URL(fileURLWithPath: sourcePath).deletingLastPathComponent()
    }

    /// The project checkout's own path, for comparing "is this the same
    /// project" across a session file, a freshly loaded config, and a
    /// recorded test run — computed once here so the three call sites cannot
    /// drift into comparing different strings for the same directory.
    ///
    /// Resolves symlinks rather than merely standardizing: on macOS `/tmp` is
    /// itself a symlink to `/private/tmp`, so a checkout reached through one
    /// spelling must still match a session recorded through the other.
    /// Resolving both sides of a comparison can only turn a false "foreign
    /// project" into a correct match — it cannot break a match that already
    /// held.
    public var projectRoot: String {
        simtoolDirectory.deletingLastPathComponent().resolvingSymlinksInPath().path
    }

    /// Looks up a configured launch profile by name, throwing a clear error that
    /// lists the available names on a miss — a test naming a profile that does
    /// not exist must say so, not launch with no arguments at all.
    public func profile(named name: String) throws -> LaunchProfile {
        guard let match = profiles.first(where: { $0.name == name }) else {
            throw SimToolError(ProjectConfig.unknownProfileMessage(name: name, profiles: profiles))
        }
        return match
    }

    /// The "unknown launch profile" wording, factored out so a pre-flight check
    /// that only has a profile list (not a full `ProjectConfig`) — a test's
    /// `launch.profile` checked before the simulator is touched — reports the
    /// same message as this lookup would, rather than a second phrasing of the
    /// same fact.
    public static func unknownProfileMessage(name: String, profiles: [LaunchProfile]) -> String {
        let available = profiles.map(\.name).joined(separator: ", ")
        let hint = available.isEmpty
            ? " No `profiles:` are defined in \(ProjectConfigLoader.displayPath)."
            : " Available: \(available)."
        return "Unknown launch profile '\(name)'.\(hint)"
    }

    /// Looks up a configured deeplink by name, throwing a clear error that lists
    /// the available names on a miss.
    public func deeplink(named name: String) throws -> Deeplink {
        guard let match = deeplinks.first(where: { $0.name == name }) else {
            let available = deeplinks.map(\.name).joined(separator: ", ")
            let hint = available.isEmpty ? "" : " Available: \(available)."
            throw SimToolError("Unknown deeplink '\(name)'.\(hint)")
        }
        return match
    }
}

/// Scaffolds a starter config: the shared `.simtool/config.yml` — the app,
/// and where its build lands — and the personal `config.local.yml` beside it —
/// this machine's simulator. Renders annotated templates the user finishes by
/// filling in the `# TODO` fields.
public enum ProjectConfigTemplate {
    /// The shared `config.yml`: nothing in it is one machine's, so it can be
    /// committed as it is.
    public static func render() -> String {
        """
        # .simtool/config.yml — this project's SimTool config, the same for everyone: commit it.
        # Your own settings (the simulator, a server port…) go in config.local.yml beside it,
        # which SimTool reads over this file and git never sees. See
        # https://github.com/platacard/SimTool/blob/main/docs/project-config.md.

        version: \(ProjectConfigFormat.current)                        # the config format; SimTool says when it needs updating

        bundleId: com.example.app         # TODO: the launched app's bundle identifier

        # SimTool does not build the app: your build system does. appPath is the .app it makes
        # for the iOS simulator — app_launch and test_run install it when the simulator does
        # not have that build yet. Relative to the project; set it in config.local.yml instead
        # when the path is this machine's own.
        # appPath: DerivedData/Build/Products/Debug-iphonesimulator/MyApp.app   # TODO

        # deeplinks:                      # optional; open by name with `deeplink_open {"name": …}`
        #   - name: Home
        #     url: myapp://home

        # profiles:                       # optional; named launch recipes a test refers to
        #   staging-account1:             #   by name (`launch: {profile: staging-account1}`)
        #     arguments: [-Environment, staging, -AutoLogin, "${ACCOUNT1}"]
        #     env: { SOME_FLAG: "1" }     #   exported to the app as SIMCTL_CHILD_*
        #     # deeplink: myapp://home    #   opened once the app is running
        #                                 # ${VAR} is read from your shell, so accounts and
        #                                 # secrets stay out of the file.

        """
    }

    /// Whether the config file at `url` names a simulator.
    public static func namesSimulator(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              case .mapping(let root)? = try? Yams.compose(yaml: text, Resolver.basic.appending(.merge)),
              let value = root["simulator"], !ProjectConfigLayers.isNull(value) else { return false }
        return !(value.string ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The personal `config.local.yml`: this machine's simulator, and the
    /// settings people tend to change for themselves, commented out.
    /// `simulator` is commented out too when the shared file names one — a
    /// line here would replace it.
    public static func renderLocal(sharedSetsSimulator: Bool = false) -> String {
        let simulator = "simulator: booted                 # UDID, name, or `booted` for the first booted simulator"
        return """
        # .simtool/config.local.yml — your own SimTool settings for this checkout, never
        # committed. SimTool reads them over config.yml beside it: a key here replaces the
        # same key there, mappings (server:, profiles:…) merge key by key, lists are
        # replaced whole, and `key: null` removes a key of config.yml.

        \(sharedSetsSimulator ? "# " + simulator : simulator)

        # server:
        #   port: 3200                    # this checkout's viewer port, when several run at once
        # idleTimeout: 15m                # shut the simulator down after this long unused
        #                                 #   (default 15m; off: never). The server stays up and
        #                                 #   starts it again; a running one picks up a change.
        # appPath: /path/to/MyApp.app     # the .app your build system makes, when it lands
        #                                 #   somewhere of this machine's own

        """
    }
}

public enum ProjectConfigLoader {
    /// Project-relative location of the shared config file, for messages.
    public static let displayPath = "\(SimToolDirectory.directoryName)/\(SimToolDirectory.configFileName)"
    /// Project-relative location of the personal config file, for messages.
    public static let localDisplayPath = "\(SimToolDirectory.directoryName)/\(SimToolDirectory.localConfigFileName)"

    /// The two files of one config: the shared one and the personal one
    /// beside it. Either may be missing, not both.
    struct Files {
        let shared: URL
        let local: URL

        /// The `.simtool` directory's parent: relative paths in either file
        /// resolve against it.
        var projectRoot: URL { shared.deletingLastPathComponent().deletingLastPathComponent() }
    }

    /// Loads and validates the project config: the shared file and the
    /// personal one beside it, merged (`ProjectConfigLayers`). When
    /// `explicitPath` is provided it is the shared file (no upward search),
    /// and its `.local` pair beside it is read too; otherwise the loader walks
    /// up from `startDirectory` to the nearest `.simtool` holding
    /// `config.yml` or `config.local.yml`.
    public static func load(
        explicitPath: String? = nil,
        startDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) throws -> ProjectConfig {
        let files = try locate(explicitPath: explicitPath, startDirectory: startDirectory)
        LocalConfigCopy.copyIfNeeded(shared: files.shared, local: files.local)
        let fileManager = FileManager.default
        let shared = fileManager.fileExists(atPath: files.shared.path) ? try ProjectConfigLayers.read(files.shared) : nil
        let local = fileManager.fileExists(atPath: files.local.path) ? try ProjectConfigLayers.read(files.local, overlay: true) : nil
        let version = try ProjectConfigLayers.version(shared: shared, local: local)

        let merged: Node.Mapping
        var overlay = ProjectConfigFiles.Overlay()
        switch (shared, local) {
        case let (shared?, local?):
            merged = ProjectConfigLayers.merge(shared.root, local.root)
            overlay = ProjectConfigLayers.overlay(shared: shared.root, local: local.root)
        case let (shared?, nil): merged = shared.root
        case let (nil, local?): merged = ProjectConfigLayers.withoutNulls(local.root)
        case (nil, nil): throw SimToolError("Project config not found at \(files.shared.path).")
        }
        let raw: RawProjectConfig
        do {
            raw = try YAMLDecoder().decode(RawProjectConfig.self, from: Node.mapping(merged))
        } catch {
            let names = [shared, local].compactMap { $0?.url.path }.joined(separator: " and ")
            throw SimToolError("Failed to read \(names) together: \(ProjectConfigLayers.describe(error))")
        }
        var config = try make(from: raw, files: Naming(shared: shared, local: local), projectRoot: files.projectRoot)
        config.ignoredBuild = LegacyBuildBlock.files(shared: shared, local: local)
        var notes = LocalConfigCopy.note(for: files.local.deletingLastPathComponent()).map { [$0] } ?? []
        if !config.ignoredBuild.isEmpty {
            let note = LegacyBuildBlock.note(files: config.ignoredBuild)
            LegacyBuildBlock.logOnce(note, for: files.shared.deletingLastPathComponent().path)
            notes.append(note)
        }
        config.files = ProjectConfigFiles(
            shared: shared?.url.path,
            local: local?.url.path,
            version: version,
            overlay: overlay,
            notes: notes
        )
        return config
    }

    /// Loads the project config when one is available. An absent config is not
    /// an error here (returns nil) so commands that merely default from the
    /// config can use it opportunistically — but a config that exists and fails
    /// to parse or validate still throws, and an explicit path must exist.
    public static func loadIfPresent(
        explicitPath: String? = nil,
        startDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) throws -> ProjectConfig? {
        if let explicitPath, !explicitPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try load(explicitPath: explicitPath, startDirectory: startDirectory)
        }
        guard search(startDirectory: startDirectory) != nil else { return nil }
        return try load(startDirectory: startDirectory)
    }

    static func locate(explicitPath: String?, startDirectory: URL) throws -> Files {
        if let explicitPath, !explicitPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = NSString(string: explicitPath).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            let files = Files(shared: url, local: SimToolDirectory.localConfig(pairedWith: url))
            guard FileManager.default.fileExists(atPath: url.path) || FileManager.default.fileExists(atPath: files.local.path) else {
                throw SimToolError("Project config not found at \(url.path).")
            }
            return files
        }
        if let found = search(startDirectory: startDirectory) { return found }
        throw SimToolError("No \(displayPath) or \(SimToolDirectory.localConfigFileName) found in the current directory or any parent. Create one (project_init) or pass --config <path>.")
    }

    /// The nearest `.simtool` up the tree holding either config file.
    static func search(startDirectory: URL) -> Files? {
        // Walk up using filesystem path strings rather than `URL` path manipulation: `NSString`'s
        // `deletingLastPathComponent` converges deterministically at the root ("/" -> "/"), whereas
        // `URL.deletingLastPathComponent()` does not reach a `.path` fixed point on newer Foundation
        // `URL` backends, which would loop forever.
        var directory = startDirectory.standardizedFileURL.path
        while true {
            let simtool = (directory as NSString).appendingPathComponent(SimToolDirectory.directoryName) as NSString
            let shared = simtool.appendingPathComponent(SimToolDirectory.configFileName)
            let local = simtool.appendingPathComponent(SimToolDirectory.localConfigFileName)
            if FileManager.default.fileExists(atPath: shared) || FileManager.default.fileExists(atPath: local) {
                return Files(
                    shared: URL(fileURLWithPath: shared).standardizedFileURL,
                    local: URL(fileURLWithPath: local).standardizedFileURL
                )
            }
            let parent = (directory as NSString).deletingLastPathComponent
            if parent == directory { break }
            directory = parent
        }
        return nil
    }

    /// Names the file a value came from, for messages: the one the key is
    /// in, or both when the two files make it up together.
    struct Naming {
        let shared: ProjectConfigLayers.Layer?
        let local: ProjectConfigLayers.Layer?

        /// The file read first: the shared one, or the personal one alone.
        var primary: URL { (shared ?? local)!.url }

        func file(_ path: [String]) -> String {
            switch ProjectConfigLayers.source(of: path, shared: shared?.root, local: local?.root) {
            case .shared: return (shared ?? local)!.name
            case .local: return (local ?? shared)!.name
            case .both: return [shared, local].compactMap { $0?.name }.joined(separator: " and ")
            }
        }

        /// A required key neither file sets, and which file it belongs in.
        func missing(_ field: String, belongsInLocal: Bool = false) -> SimToolError {
            let read = [shared, local].compactMap { $0?.name }
            let subject = read.count == 2 ? "Neither \(read[0]) nor \(read[1]) sets" : "\(read[0]) is missing"
            var message = "\(subject) required field `\(field)`."
            if belongsInLocal {
                message += " It is this machine's, so it belongs in \(SimToolDirectory.localConfigFileName): a UDID, a name, or `booted` (project_init writes one)."
            } else if read.count == 1, local != nil, shared == nil {
                message += " It is the project's: \(SimToolDirectory.configFileName) beside it is where it belongs."
            }
            return SimToolError(message)
        }
    }

    /// Validates the merged config. `files` names the file each value came
    /// from in a message; `projectRoot` is where relative paths resolve —
    /// the `.simtool` directory's parent, the same for both files.
    static func make(from raw: RawProjectConfig, files: Naming, projectRoot: URL) throws -> ProjectConfig {
        guard let simulator = raw.simulator?.trimmed, !simulator.isEmpty else {
            throw files.missing("simulator", belongsInLocal: true)
        }
        guard let bundleId = raw.bundleId?.trimmed, !bundleId.isEmpty else {
            throw files.missing("bundleId")
        }
        var seenNames = Set<String>()
        var deeplinks: [ProjectConfig.Deeplink] = []
        for (index, rawLink) in (raw.deeplinks ?? []).enumerated() {
            guard let name = rawLink.name?.trimmed, !name.isEmpty else {
                throw SimToolError("Deeplink at index \(index) in \(files.file(["deeplinks"])) is missing `name`.")
            }
            guard let url = rawLink.url?.trimmed, !url.isEmpty else {
                throw SimToolError("Deeplink '\(name)' in \(files.file(["deeplinks"])) is missing `url`.")
            }
            guard seenNames.insert(name).inserted else {
                throw SimToolError("Duplicate deeplink name '\(name)' in \(files.file(["deeplinks"])). Deeplink names must be unique.")
            }
            deeplinks.append(ProjectConfig.Deeplink(name: name, url: url))
        }

        // Profiles arrive as a YAML mapping, whose order is not preserved by
        // decoding; sort by name so listings and error hints are stable.
        var profiles: [LaunchProfile] = []
        for (name, rawProfile) in (raw.profiles ?? [:]).sorted(by: { $0.key < $1.key }) {
            let trimmedName = name.trimmed
            guard !trimmedName.isEmpty else {
                throw SimToolError("A launch profile in \(files.file(["profiles", name])) has an empty name.")
            }
            let deeplink = rawProfile.deeplink?.trimmed
            let profile = LaunchProfile(
                name: trimmedName,
                arguments: (rawProfile.arguments ?? []).map(\.text),
                environment: (rawProfile.env ?? [:]).reduce(into: [:]) { $0[$1.key] = $1.value.text },
                deeplink: deeplink?.isEmpty == false ? deeplink : nil
            )
            for key in profile.environment.keys where !SimulatorAppLifecycleClient.isValidEnvironmentKey(key) {
                throw SimToolError("Launch profile '\(trimmedName)' in \(files.file(["profiles", name, "env", key])) has an invalid `env` key '\(key)'. Keys may contain only letters, numbers and underscores.")
            }
            profiles.append(profile)
        }

        let host = raw.server?.host?.trimmed
        var tls: ProjectConfig.Server.TLS?
        if let rawTLS = raw.server?.tls {
            guard let certificate = resolvePath(rawTLS.certificate, relativeTo: projectRoot),
                  let key = resolvePath(rawTLS.key, relativeTo: projectRoot) else {
                throw SimToolError("`server.tls` in \(files.file(["server", "tls"])) needs both `certificate` and `key` (PEM files).")
            }
            tls = ProjectConfig.Server.TLS(certificate: certificate, key: key)
        }
        let server = ProjectConfig.Server(
            host: (host?.isEmpty == false ? host! : "127.0.0.1"),
            port: raw.server?.port.map { UInt16(clamping: $0) } ?? 3200,
            network: raw.server?.network ?? false,
            tls: tls
        )

        var logMutes: [LogMuteRule] = []
        for (index, rawMute) in (raw.logs?.mute ?? []).enumerated() {
            let rule = LogMuteRule(subsystem: rawMute.subsystem?.text, category: rawMute.category?.text, contains: rawMute.contains?.text)
            guard !rule.isEmpty else {
                throw SimToolError("Mute \(index + 1) of `logs.mute` in \(files.file(["logs", "mute"])) names nothing: give it a `subsystem`, a `category` or text the message `contains`.")
            }
            logMutes.append(rule)
        }

        var config = ProjectConfig(
            simulator: simulator,
            bundleId: bundleId,
            appPath: resolvePath(raw.appPath, relativeTo: projectRoot),
            server: server,
            deeplinks: deeplinks,
            profiles: profiles,
            networkLogger: raw.networkLogger ?? true,
            stateLogger: raw.stateLogger ?? true,
            idleTimeout: try raw.idleTimeout.map { raw in
                do {
                    return try SimulatorIdleTimeout.parse(raw.text)
                } catch {
                    throw SimToolError("Invalid `idleTimeout` '\(raw.text)' in \(files.file(["idleTimeout"])): use seconds or a number with s, m or h, as in 900, 15m or 1h; off to never shut the simulator down.")
                }
            },
            network: try raw.network?.validated(fileName: { files.file(["network"] + $0) }) { resolvePath($0, relativeTo: projectRoot) } ?? ProjectNetworkConfig(),
            sourcePath: files.primary.path
        )
        config.logMutes = logMutes
        if config.appPath != nil { config.appPathFile = files.file(["appPath"]) }
        return config
    }

    private static func resolvePath(_ value: String?, relativeTo base: URL) -> String? {
        guard let trimmed = value?.trimmed, !trimmed.isEmpty else { return nil }
        let expanded = NSString(string: trimmed).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        return base.appendingPathComponent(expanded).standardizedFileURL.path
    }
}

/// Permissive decoding shape: every field is optional so the loader can raise
/// precise, field-named validation errors rather than opaque decode failures.
struct RawProjectConfig: Decodable {
    var simulator: String?
    var bundleId: String?
    /// The built `.app`, relative to the project root. `build:` — what SimTool
    /// 1.4 and older built the app from — is not read (`LegacyBuildBlock`).
    var appPath: String?
    var server: RawServer?
    var deeplinks: [RawDeeplink]?
    var profiles: [String: RawLaunchProfile]?
    var networkLogger: Bool?
    var stateLogger: Bool?
    /// `900`, `15m`, `off`: text, so a unit can follow the number.
    var idleTimeout: YAMLScalarText?
    var network: RawProjectNetworkConfig?
    var logs: RawLogs?

    struct RawLogs: Decodable {
        var mute: [RawLogMute]?
    }

    struct RawLogMute: Decodable {
        var subsystem: YAMLScalarText?
        var category: YAMLScalarText?
        var contains: YAMLScalarText?
    }

    struct RawServer: Decodable {
        var host: String?
        var port: Int?
        var network: Bool?
        var tls: RawTLS?
    }

    struct RawTLS: Decodable {
        var certificate: String?
        var key: String?
    }

    struct RawDeeplink: Decodable {
        var name: String?
        var url: String?
    }

    /// `arguments` and `env` values decode through `YAMLScalarText` because argv
    /// is text: `-RemoteConfig some_flag true` must not lose `true` to YAML's
    /// Bool typing.
    struct RawLaunchProfile: Decodable {
        var arguments: [YAMLScalarText]?
        var env: [String: YAMLScalarText]?
        var deeplink: String?
    }
}

/// The `build:` block SimTool 1.4 and older built the app from. SimTool builds
/// nothing now, so the block is not read. A config that still has one loads
/// as before — the same committed file may still be read by an older SimTool,
/// which needs it — and says so: on stderr once per process, and in
/// `project_status` and `doctor` for as long as the block is there.
enum LegacyBuildBlock {
    /// The files that have a `build:` block (`build: null` in the personal
    /// file removes the shared one; it is no block of its own).
    static func files(shared: ProjectConfigLayers.Layer?, local: ProjectConfigLayers.Layer?) -> [String] {
        [shared, local].compactMap { layer in
            guard let layer, let node = layer.root["build"], !ProjectConfigLayers.isNull(node) else { return nil }
            return layer.name
        }
    }

    static func note(files: [String]) -> String {
        "`build:` in \(files.joined(separator: " and ")) is no longer read: SimTool does not build apps since 1.5.0. Build the app with your build system and set `appPath:` to the .app it makes for the simulator; app_launch and test_run install it from there. Delete the block once nobody reads this config with SimTool 1.4 or older, which still needs it."
    }

    /// Says `note` on stderr — `simtool mcp` and `serve` keep their log
    /// there — the first time this process reads the config in `directory`.
    static func logOnce(
        _ note: String,
        for directory: String,
        log: (String) -> Void = { FileHandle.standardError.write(Data("simtool: \($0)\n".utf8)) }
    ) {
        guard said.insert(directory) else { return }
        log(note)
    }

    private static let said = SaidOnce()

    private final class SaidOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var directories: Set<String> = []

        /// True the first time `directory` is inserted.
        func insert(_ directory: String) -> Bool {
            lock.withLock { directories.insert(directory).inserted }
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
