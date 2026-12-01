import Foundation

/// An AXe release, as `axe --version` prints it: `v2.2.0` since 2.0, `1.8.0`
/// before.
public struct AxeVersion: Comparable, CustomStringConvertible, Sendable {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public init(major: Int, minor: Int, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Reads `v2.2.0`, `2.2.0`, `1.8` — the first line that holds a version.
    public init?(_ text: String) {
        for line in text.split(whereSeparator: \.isNewline) {
            var word = line.trimmingCharacters(in: .whitespaces)
            if word.hasPrefix("v") || word.hasPrefix("V") { word.removeFirst() }
            let numbers = word.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) }
            guard numbers.count >= 2, let major = numbers[0], let minor = numbers[1] else { continue }
            self.init(major: major, minor: minor, patch: numbers.count > 2 ? numbers[2] ?? 0 : 0)
            return
        }
        return nil
    }

    /// The release SimTool is built and tested against: 2.0 is the first that
    /// drives a physical iPhone or iPad.
    public static let supported = AxeVersion(major: 2, minor: 0)

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: AxeVersion, rhs: AxeVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

/// What AXe said went wrong: with `--output json` its typed code — the same
/// on a simulator and a device — and the plain sentence it prints.
public struct AxeFailure: Error, LocalizedError, Equatable, Sendable {
    public var code: String?
    public var message: String

    public init(code: String?, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Runs the `axe` CLI (https://github.com/cameroncooke/AXe): the
/// accessibility tree and typing on a simulator, and on a physical iPhone or
/// iPad every touch, key, button and its picture as well.
///
/// A release of SimTool carries its own AXe — AXe's release with SimTool's
/// patches (`Vendor/AXe`), at `libexec/axe/axe` beside `bin/simtool` — and
/// runs it. `SIMTOOL_AXE` names another; a build without one takes `axe`
/// from PATH.
public enum AxeClient {
    /// The variable that names the AXe to run, ahead of SimTool's own.
    public static let environmentKey = "SIMTOOL_AXE"

    public static let installHint = "A release of SimTool carries its own AXe; this build has none. Build it with Scripts/build-axe.sh and set SIMTOOL_AXE to it, or put AXe 2 or later in PATH: brew tap cameroncooke/axe && brew install axe (https://github.com/cameroncooke/AXe)"

    /// The AXe SimTool runs, and where it was found.
    public struct Location: Equatable, Sendable {
        public enum Source: String, Sendable {
            /// `SIMTOOL_AXE`.
            case environment
            /// SimTool's own, beside it.
            case bundled
            /// `axe` from PATH.
            case path
        }

        public var url: URL
        public var source: Source

        public init(url: URL, source: Source) {
            self.url = url
            self.source = source
        }
    }

    /// Where SimTool's own AXe lies for the `simtool` at `executable`: its
    /// symlinks followed, as Homebrew links it, `../libexec/axe/axe` from its `bin`.
    public static func bundledURL(executable: URL) -> URL {
        executable.resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("libexec/axe/axe")
    }

    /// The AXe to run: the one `SIMTOOL_AXE` names, SimTool's own, or the one in PATH.
    public static func locate(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executable: URL? = Bundle.main.executableURL,
        isExecutable: @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        searchPath: @Sendable () async -> String? = { await pathAxe() }
    ) async throws -> Location {
        if let named = environment[environmentKey], !named.isEmpty {
            guard isExecutable(named) else {
                throw SimToolError("\(environmentKey) names \(named), which is not an executable AXe.")
            }
            return Location(url: URL(fileURLWithPath: named), source: .environment)
        }
        if let executable {
            let bundled = bundledURL(executable: executable)
            if isExecutable(bundled.path) { return Location(url: bundled, source: .bundled) }
        }
        if let found = await searchPath() {
            return Location(url: URL(fileURLWithPath: found), source: .path)
        }
        throw SimToolError("AXe is not installed or not in PATH. \(installHint)")
    }

    public static func url() async throws -> URL {
        try await locate().url
    }

    /// `axe` in PATH, or where Homebrew puts it.
    public static func pathAxe() async -> String? {
        if let output = try? await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/which"), arguments: ["axe"]), output.status == 0 {
            let path = output.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty { return path }
        }
        return ["/opt/homebrew/bin/axe", "/usr/local/bin/axe"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static let versionCache = VersionCache()

    /// The installed AXe's version, asked once per process.
    public static func version() async throws -> AxeVersion {
        if let known = versionCache.value { return known }
        let output = try await ProcessRunner.run(executable: try await url(), arguments: ["--version"], timeoutSeconds: 20)
        guard output.status == 0, let version = AxeVersion(output.stdoutString + "\n" + output.stderrString) else {
            throw SimToolError("Could not read the AXe version (`axe --version` said: \(output.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)))")
        }
        versionCache.value = version
        return version
    }

    /// Refuses an AXe older than 2.0 for what only 2.0 and later can do —
    /// a physical device above all — with what to run to get it.
    public static func requireSupported(for purpose: String) async throws {
        let installed = try await version()
        guard installed >= AxeVersion.supported else {
            throw SimToolError("\(purpose) needs AXe \(AxeVersion.supported.major) or later, and AXe \(installed) is installed. Upgrade it (brew upgrade axe), or run SimTool's own: a release carries it.")
        }
    }

    /// How long a command waits out another that holds a physical device's
    /// input — the viewer's finger through the touch stream holds it while it
    /// moves and a second after.
    static let busyWait: TimeInterval = 4

    /// AXe's answer while another AXe command owns the device's input.
    public static func isBusy(_ failure: AxeFailure) -> Bool {
        failure.code == "busy" || failure.message.contains("owns this physical device")
    }

    /// `attempt`, again every 150 ms while the device is busy, for up to `busyWait`.
    static func waitingOutBusy<T>(_ attempt: () async throws -> T) async throws -> T {
        let deadline = Date().addingTimeInterval(busyWait)
        while true {
            do {
                return try await attempt()
            } catch let failure as AxeFailure where isBusy(failure) && Date() < deadline {
                try await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    /// Runs `axe` with plain output. A failure throws AXe's own sentence,
    /// without the `Error:` prefix and the usage lines that follow it.
    public static func run(_ arguments: [String], stdin: Data? = nil, timeoutSeconds: TimeInterval? = nil) async throws -> ProcessOutput {
        try await waitingOutBusy { try await runOnce(arguments, stdin: stdin, timeoutSeconds: timeoutSeconds) }
    }

    private static func runOnce(_ arguments: [String], stdin: Data?, timeoutSeconds: TimeInterval?) async throws -> ProcessOutput {
        let output = try await ProcessRunner.run(
            executable: try await url(),
            arguments: arguments,
            stdin: stdin,
            timeoutSeconds: timeoutSeconds
        )
        guard output.status == 0 else {
            throw AxeFailure(code: nil, message: message(fromStderr: output.stderrString) ?? "axe \(arguments.first ?? "") failed (exit \(output.status))")
        }
        return output
    }

    /// Runs `axe --output json …` and returns the command's `data.result`. A
    /// failure throws its typed code and message.
    @discardableResult
    public static func runJSON(_ arguments: [String], stdin: Data? = nil, timeoutSeconds: TimeInterval? = nil) async throws -> JSONValue? {
        try await waitingOutBusy { try await runJSONOnce(arguments, stdin: stdin, timeoutSeconds: timeoutSeconds) }
    }

    private static func runJSONOnce(_ arguments: [String], stdin: Data?, timeoutSeconds: TimeInterval?) async throws -> JSONValue? {
        let output = try await ProcessRunner.run(
            executable: try await url(),
            arguments: ["--output", "json"] + arguments,
            stdin: stdin,
            timeoutSeconds: timeoutSeconds
        )
        if let envelope = try? envelope(output.stdout) {
            if let failure = envelope.failure { throw failure }
            return envelope.result
        }
        guard output.status == 0 else {
            throw AxeFailure(code: nil, message: message(fromStderr: output.stderrString) ?? "axe \(arguments.first ?? "") failed (exit \(output.status))")
        }
        return nil
    }

    /// An `axe.output.command-result` object: its result, or its failure.
    static func envelope(_ data: Data) throws -> (result: JSONValue?, failure: AxeFailure?) {
        // One object on stdout; a line of something else before it is not ours to trip on.
        let text = String(decoding: data, as: UTF8.self)
        guard let start = text.firstIndex(of: "{") else { throw SimToolError("AXe printed no JSON") }
        let value = try JSON.decoder.decode(JSONValue.self, from: Data(text[start...].utf8))
        guard let object = value.objectValue else { throw SimToolError("AXe printed no JSON object") }
        if object["didError"]?.boolValue == true {
            let error = object["error"]?.objectValue
            let message = error?["message"]?.stringValue ?? "AXe reported an error"
            return (nil, AxeFailure(code: error?["code"]?.stringValue, message: message.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return (object["data"]?.objectValue?["result"], nil)
    }

    /// `Error: <sentence>` and the help lines argument errors add below it,
    /// down to the sentence.
    public static func message(fromStderr stderr: String) -> String? {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let line = lines.first(where: { $0.hasPrefix("Error:") }) {
            let sentence = line.dropFirst("Error:".count).trimmingCharacters(in: .whitespaces)
            return sentence.isEmpty ? nil : sentence
        }
        let joined = lines.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }

    private final class VersionCache: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: AxeVersion?

        var value: AxeVersion? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
