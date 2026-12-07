import CryptoKit
import Foundation
import SimToolCore

/// The project's protobuf schemas for the proxy (`network.protobuf`): a
/// FileDescriptorSet a command of the project's builds, cached by the key
/// another command prints — the same key, the same set, no rebuild — and any
/// ready-made sets it names. SimTool knows nothing of where the `.proto`
/// files are; the commands do.
///
/// A build runs in the background as the server starts and again on
/// `refresh()`. When it fails the last set that built stays in use, said as
/// stale; without one the proxy shows messages as numbered fields and mocks
/// of gRPC bodies are refused with the reason.
public final class SchemaStore: @unchecked Sendable {
    /// What the store holds, as `GET /api/v1/proxy` and `doctor` say it.
    public struct Status: Codable, Equatable, Sendable {
        /// `ready`; `stale` (an earlier set, the last build failed);
        /// `building`; `failed` (no set: numbered fields); `none` (no schemas
        /// configured).
        public var state: String
        public var key: String?
        public var reason: String?
        public var messages: Int
        public var methods: Int
        public var warnings: [String]

        public static let none = Status(state: "none", key: nil, reason: nil, messages: 0, methods: 0, warnings: [])
    }

    let configuration: ProjectNetworkConfig.Protobuf?
    let sensitiveOptions: [String]
    let projectRoot: URL
    let cacheDirectory: URL
    /// Where a build's output goes in SimTool's own log.
    let log: @Sendable (String) -> Void
    /// Told each time the schemas in use or the status change.
    public var changed: (@Sendable (ProxySchemas?, Status) -> Void)?

    private let lock = NSLock()
    private var _schemas: ProxySchemas?
    private var _status = Status.none
    private var building = false
    private var watched: [String: Date] = [:]
    private var watcher: DispatchSourceTimer?

    static let keyTimeout: TimeInterval = 30
    static let buildTimeout: TimeInterval = 600

    public init(configuration: ProjectNetworkConfig.Protobuf?, sensitiveOptions: [String], projectRoot: URL, cacheDirectory: URL,
                log: @escaping @Sendable (String) -> Void = { DebugLog.info("protobuf", $0) }) {
        self.configuration = configuration
        self.sensitiveOptions = sensitiveOptions
        self.projectRoot = projectRoot
        self.cacheDirectory = cacheDirectory
        self.log = log
    }

    public var schemas: ProxySchemas? { lock.withLock { _schemas } }
    public var status: Status { lock.withLock { _status } }
    public var isConfigured: Bool {
        guard let configuration else { return false }
        return configuration.generate != nil || !configuration.descriptorSets.isEmpty
    }

    /// Loads the cached set at once and builds in the background; watches the
    /// ready-made sets for a change.
    public func start() {
        guard isConfigured else { return }
        // `building` from the first moment, not once the task runs: a rule
        // posted meanwhile waits for the set instead of being refused.
        if schemas == nil { set(nil, Status(state: "building", key: nil, reason: nil, messages: 0, methods: 0, warnings: [])) }
        Task { await self.load(forcingBuild: false) }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.checkFiles() }
        timer.resume()
        lock.withLock { watcher = timer }
    }

    public func stop() {
        lock.withLock {
            watcher?.cancel()
            watcher = nil
        }
    }

    /// Blocks the caller while the first set is being read or built — as the
    /// server starts — for at most `timeout` seconds. A refresh with a set in
    /// use does not count: that set answers meanwhile.
    public func waitWhileBuilding(upTo timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while status.state == "building", Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// Builds again whatever the key says, then loads.
    @discardableResult
    public func refresh() async -> Status {
        await load(forcingBuild: true)
        return status
    }

    // MARK: - Loading

    private func set(_ schemas: ProxySchemas?, _ status: Status) {
        lock.withLock {
            _schemas = schemas
            _status = status
        }
        changed?(schemas, status)
    }

    func load(forcingBuild: Bool) async {
        guard let configuration else { return }
        let begin: Bool = lock.withLock {
            guard !building else { return false }
            building = true
            return true
        }
        guard begin else { return }
        defer { lock.withLock { building = false } }
        if schemas == nil { set(nil, Status(state: "building", key: nil, reason: nil, messages: 0, methods: 0, warnings: [])) }

        var sets: [(name: String, data: Data)] = []
        var problems: [String] = []
        for path in configuration.descriptorSets {
            do {
                sets.append((path, try Data(contentsOf: URL(fileURLWithPath: path))))
                rememberFile(path)
            } catch {
                problems.append("\(path) does not read: \(error.localizedDescription)")
            }
        }
        var key: String?
        var stale = false
        if let generate = configuration.generate {
            do {
                key = try await cacheKey(configuration.cacheKey)
                let file = try await built(generate: generate, key: key, forcingBuild: forcingBuild)
                sets.insert((file.lastPathComponent, try Data(contentsOf: file)), at: 0)
            } catch {
                problems.append("the schemas did not build: \(Self.describe(error))")
                if let last = lastGood() {
                    sets.insert((last.file.lastPathComponent, last.data), at: 0)
                    key = last.key
                    stale = true
                }
            }
        }
        guard !sets.isEmpty else {
            let reason = problems.joined(separator: "; ")
            log("no protobuf schemas: \(reason) — messages show as numbered fields")
            set(nil, Status(state: "failed", key: key, reason: reason, messages: 0, methods: 0, warnings: []))
            return
        }
        do {
            let pool = try DescriptorPool(descriptorSets: sets.map(\.data))
            let sensitive = sensitiveOptions.isEmpty ? nil : SensitiveOptions(extensionNames: sensitiveOptions, pool: pool)
            let warnings = pool.warnings + (sensitive?.warnings ?? [])
            let state = stale ? "stale" : "ready"
            let reason = problems.isEmpty ? nil : (stale ? "schemas from \(key ?? "an earlier build"); " : "") + problems.joined(separator: "; ")
            log("protobuf schemas \(state): \(pool.messageCount) messages, \(pool.methodCount) methods\(key.map { " (\($0))" } ?? "")\(reason.map { " — " + $0 } ?? "")")
            set(ProxySchemas(pool: pool, sensitive: sensitive, key: key),
                Status(state: state, key: key, reason: reason, messages: pool.messageCount, methods: pool.methodCount, warnings: warnings))
        } catch {
            let reason = "the descriptor sets do not read: \(Self.describe(error))"
            log("no protobuf schemas: \(reason)")
            set(nil, Status(state: "failed", key: key, reason: reason, messages: 0, methods: 0, warnings: []))
        }
    }

    static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    // MARK: - The commands

    /// The project's shell command, in the project's directory, with the
    /// user's PATH (and Homebrew's, which a server started by a GUI lacks).
    func shell(_ command: String, timeout: TimeInterval) async throws -> ProcessOutput {
        var environment = ProcessInfo.processInfo.environment
        let path = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = (["/opt/homebrew/bin", "/usr/local/bin"].filter { !path.contains($0) } + [path]).joined(separator: ":")
        return try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", command],
            environment: environment,
            currentDirectory: projectRoot,
            timeoutSeconds: timeout
        )
    }

    private func cacheKey(_ command: String?) async throws -> String? {
        guard let command else { return nil }
        let output = try await shell(command, timeout: Self.keyTimeout)
        guard output.status == 0 else {
            throw SimToolError("`cacheKey` exited \(output.status): \(output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))")
        }
        let key = output.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw SimToolError("`cacheKey` printed nothing") }
        return key
    }

    /// Where the set for this key and command is kept.
    func cacheFile(generate: String, key: String?) -> URL {
        let digest = SHA256.hash(data: Data(((key ?? "") + "\n" + generate).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent("\(digest).binpb")
    }

    private func built(generate: String, key: String?, forcingBuild: Bool) async throws -> URL {
        let file = cacheFile(generate: generate, key: key)
        if !forcingBuild, FileManager.default.fileExists(atPath: file.path) {
            remember(file, key: key)
            return file
        }
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let temporary = cacheDirectory.appendingPathComponent(".building-\(UUID().uuidString).binpb")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let command = generate.replacingOccurrences(of: "{output}", with: Self.quoted(temporary.path))
        log("building protobuf schemas\(key.map { " for \($0)" } ?? ""): \(generate)")
        let started = Date()
        let output = try await shell(command, timeout: Self.buildTimeout)
        for line in (output.stdoutString + output.stderrString).split(whereSeparator: \.isNewline).suffix(40) {
            log("  " + line)
        }
        guard output.status == 0 else {
            throw SimToolError("`generate` exited \(output.status): \(output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).suffix(3).joined(separator: " / "))")
        }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: temporary.path))?[.size] as? NSNumber, size.intValue > 0 else {
            throw SimToolError("`generate` wrote nothing to {output}")
        }
        _ = try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: temporary, to: file)
        log("protobuf schemas built in \(Int(Date().timeIntervalSince(started))) s, \(size.intValue / 1024) KB")
        remember(file, key: key)
        return file
    }

    static func quoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The set that built last, kept in use when a later build fails.
    private func remember(_ file: URL, key: String?) {
        let record = ["file": file.lastPathComponent, "key": key ?? ""]
        if let data = try? JSONEncoder().encode(record) {
            try? data.write(to: cacheDirectory.appendingPathComponent("last.json"), options: .atomic)
        }
    }

    private func lastGood() -> (file: URL, key: String?, data: Data)? {
        guard let data = try? Data(contentsOf: cacheDirectory.appendingPathComponent("last.json")),
              let record = try? JSONDecoder().decode([String: String].self, from: data),
              let name = record["file"], !name.contains("/") else { return nil }
        let file = cacheDirectory.appendingPathComponent(name)
        guard let set = try? Data(contentsOf: file) else { return nil }
        return (file, record["key"].flatMap { $0.isEmpty ? nil : $0 }, set)
    }

    // MARK: - Ready-made sets that change

    private func rememberFile(_ path: String) {
        let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        lock.withLock { watched[path] = modified ?? .distantPast }
    }

    private func checkFiles() {
        let changed: Bool = lock.withLock {
            watched.contains { path, seen in
                let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
                return (modified ?? .distantPast) != seen
            }
        }
        if changed { Task { await self.load(forcingBuild: false) } }
    }
}
