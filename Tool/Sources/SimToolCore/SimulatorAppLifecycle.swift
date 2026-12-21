import CryptoKit
import Foundation

/// What a built `.app` is on disk: every file in the bundle by path, size and
/// modification time, digested. `simctl install` copies a bundle with its
/// files' sizes and modification times (to the nanosecond), so the bundle a
/// simulator has installed carries the stamp of the `.app` it was installed
/// from: the same stamp on both sides says the device already runs this very
/// build, and any rebuild — it relinks or re-signs, which rewrites files in the
/// bundle — changes it. Reading it is a stat per file.
public struct SimulatorAppProductStamp: Codable, Equatable, Sendable {
    public var digest: String
    public var fileCount: Int

    public init(digest: String, fileCount: Int) {
        self.digest = digest
        self.fileCount = fileCount
    }

    /// The stamp of the bundle at `appBundleURL`, or nil when there is no
    /// bundle directory there.
    public init?(appBundleURL: URL) {
        let root = appBundleURL.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let enumerator = FileManager.default.enumerator(atPath: root.path)
        else { return nil }
        var entries: [String] = []
        for case let relativePath as String in enumerator {
            var info = stat()
            guard lstat(root.appendingPathComponent(relativePath).path, &info) == 0,
                  (info.st_mode & S_IFMT) != S_IFDIR
            else { continue }
            entries.append("\(relativePath)\0\(info.st_size)\0\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)")
        }
        entries.sort()
        let digest = SHA256.hash(data: Data(entries.joined(separator: "\n").utf8))
        self.init(digest: digest.map { String(format: "%02x", $0) }.joined(), fileCount: entries.count)
    }
}

public struct SimulatorAppProcessStepSummary: Codable, Equatable, Sendable {
    public var name: String
    public var ran: Bool
    public var status: Int32?
    public var stdout: String
    public var stderr: String

    public init(name: String, ran: Bool, status: Int32? = nil, stdout: String = "", stderr: String = "") {
        self.name = name
        self.ran = ran
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }

    public init(name: String, output: ProcessOutput, maxCharacters: Int = 4_000) {
        self.name = name
        self.ran = true
        self.status = output.status
        self.stdout = Self.trim(output.stdoutString, maxCharacters: maxCharacters)
        self.stderr = Self.trim(output.stderrString, maxCharacters: maxCharacters)
    }

    private static func trim(_ value: String, maxCharacters: Int) -> String {
        guard value.count > maxCharacters else { return value }
        let suffix = value.suffix(maxCharacters)
        return "..." + suffix
    }
}

/// What `app_launch` did: the built app it installed when the device did not
/// have it yet, and the launch.
public struct SimulatorAppLaunchPayload: Codable, Equatable, Sendable {
    /// The `.app` the launch installed from, when the device did not have it
    /// yet; nil for a launch of what the device has (`noInstall`).
    public var app: SimulatorBuiltApp?
    public var bundleIdentifier: String
    public var device: SimulatorDevice
    public var launchEnvironment: [String: String]
    public var launchArguments: [String]
    /// Whether this launch installed the app: false when the device already
    /// had this very build, or when the launch was told not to install.
    public var installRan: Bool
    public var launched: Bool
    public var install: SimulatorAppProcessStepSummary
    public var launch: SimulatorAppProcessStepSummary

    public init(
        app: SimulatorBuiltApp?,
        bundleIdentifier: String,
        device: SimulatorDevice,
        launchEnvironment: [String: String] = [:],
        launchArguments: [String] = [],
        installRan: Bool,
        launched: Bool,
        install: SimulatorAppProcessStepSummary,
        launch: SimulatorAppProcessStepSummary
    ) {
        self.app = app
        self.bundleIdentifier = bundleIdentifier
        self.device = device
        self.launchEnvironment = launchEnvironment
        self.launchArguments = launchArguments
        self.installRan = installRan
        self.launched = launched
        self.install = install
        self.launch = launch
    }
}

/// Installing a built app on a simulator and launching it. SimTool builds
/// nothing: the `.app` comes from the project's own build system
/// (`SimulatorBuiltApp`).
public enum SimulatorAppLifecycleClient {
    /// Whether the simulator still has to get `app`: it has no such app, or
    /// one installed from another build. `installed` is the stamp of the
    /// bundle the simulator has, nil when it has none.
    public static func needsInstall(_ app: SimulatorBuiltApp, installed: SimulatorAppProductStamp?) -> Bool {
        guard let installed, let built = SimulatorAppProductStamp(appBundleURL: URL(fileURLWithPath: app.path)) else { return true }
        return built != installed
    }

    /// The stamp of the bundle `bundleIdentifier` has installed on the
    /// simulator, nil when it is not installed there.
    public static func installedStamp(bundleIdentifier: String, deviceUDID: String) async -> SimulatorAppProductStamp? {
        guard let output = try? await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["simctl", "get_app_container", deviceUDID, bundleIdentifier, "app"],
            timeoutSeconds: 30
        ), output.status == 0 else { return nil }
        let path = output.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        return SimulatorAppProductStamp(appBundleURL: URL(fileURLWithPath: path))
    }

    /// Installs `app` on the simulator unless it already has this very build
    /// (`force` installs anyway). Answers whether it installed, and the step.
    public static func installIfNeeded(
        _ app: SimulatorBuiltApp,
        device: SimulatorDevice,
        force: Bool = false,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> (ran: Bool, step: SimulatorAppProcessStepSummary) {
        if !force {
            let installed = await installedStamp(bundleIdentifier: app.bundleIdentifier, deviceUDID: device.udid)
            guard needsInstall(app, installed: installed) else {
                return (false, SimulatorAppProcessStepSummary(name: "simctl install", ran: false))
            }
        }
        progress?("Installing \(URL(fileURLWithPath: app.path).lastPathComponent)…")
        _ = try await SimulatorAppInstaller.install(bundle: URL(fileURLWithPath: app.path), deviceUDID: device.udid)
        return (true, SimulatorAppProcessStepSummary(name: "simctl install", ran: true, status: 0))
    }

    /// Installs `app` when the simulator does not have it yet (nil launches
    /// what the device has), then cold-launches `bundleIdentifier`; a launch
    /// that fails because the app is not there installs it again once and
    /// retries. `progress` receives phase statuses ("Installing…",
    /// "Launching…").
    public static func installAndLaunch(
        app: SimulatorBuiltApp?,
        bundleIdentifier: String,
        device: SimulatorDevice,
        launchEnvironment: [String: String] = [:],
        launchArguments: [String] = [],
        timeoutSeconds: TimeInterval? = 1_800,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> SimulatorAppLaunchPayload {
        var installStep = SimulatorAppProcessStepSummary(name: "simctl install", ran: false)
        var installRan = false
        if let app {
            (installRan, installStep) = try await installIfNeeded(app, device: device, progress: progress)
        }

        progress?("Launching…")
        var launchStep = try await launchApp(
            deviceUDID: device.udid,
            bundleIdentifier: bundleIdentifier,
            launchEnvironment: launchEnvironment,
            launchArguments: launchArguments,
            timeoutSeconds: timeoutSeconds
        )
        if launchStep.status != 0, let app, !installRan, isMissingInstallLaunchFailure(launchStep) {
            (installRan, installStep) = try await installIfNeeded(app, device: device, force: true, progress: progress)
            progress?("Launching…")
            launchStep = try await launchApp(
                deviceUDID: device.udid,
                bundleIdentifier: bundleIdentifier,
                launchEnvironment: launchEnvironment,
                launchArguments: launchArguments,
                timeoutSeconds: timeoutSeconds
            )
        }
        guard launchStep.status == 0 else {
            let detail = launchStep.stderr.isEmpty ? launchStep.stdout : launchStep.stderr
            var message = "simctl launch failed for \(bundleIdentifier): \(detail.trimmingCharacters(in: .whitespacesAndNewlines))"
            if app == nil, isMissingInstallLaunchFailure(launchStep) {
                message += "\nThe simulator does not have it: launch without `noInstall` to install the built app first, or install one with app_install."
            }
            throw SimToolError(message)
        }

        return SimulatorAppLaunchPayload(
            app: app,
            bundleIdentifier: bundleIdentifier,
            device: device,
            launchEnvironment: launchEnvironment,
            launchArguments: launchArguments,
            installRan: installRan,
            launched: true,
            install: installStep,
            launch: launchStep
        )
    }

    /// Builds the `xcrun simctl launch` argument vector. Always passes
    /// `--terminate-running-process` so the app is cold-launched: launch
    /// arguments and `SIMCTL_CHILD_*` environment only take effect on a fresh
    /// process, never on an already-running one. Anything in `launchArguments`
    /// is forwarded verbatim after the bundle id and reaches the app through
    /// `CommandLine.arguments` (and the `NSArgumentDomain` of `UserDefaults`).
    public static func simctlLaunchArguments(
        deviceUDID: String,
        bundleIdentifier: String,
        launchArguments: [String] = []
    ) -> [String] {
        ["simctl", "launch", "--terminate-running-process", deviceUDID, bundleIdentifier] + launchArguments
    }

    public static func parseLaunchEnvironment(_ entries: [String]) throws -> [String: String] {
        var environment: [String: String] = [:]
        for entry in entries {
            guard let separator = entry.firstIndex(of: "=") else {
                throw SimToolError("Launch environment entries must use KEY=VALUE format: \(entry)")
            }
            let key = String(entry[..<separator])
            let value = String(entry[entry.index(after: separator)...])
            guard isValidEnvironmentKey(key) else {
                throw SimToolError("Launch environment keys must be non-empty and contain only letters, numbers, and underscores: \(key)")
            }
            environment[key] = value
        }
        return environment
    }

    public static func simctlChildEnvironment(
        launchEnvironment: [String: String],
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = base
        for (key, value) in launchEnvironment {
            environment["SIMCTL_CHILD_\(key)"] = value
        }
        return environment
    }

    public static func bundleIdentifier(appBundleURL: URL) throws -> String {
        let infoPlistURL = appBundleURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoPlistURL) else {
            throw SimToolError("Unable to read Info.plist for app bundle: \(appBundleURL.path)")
        }
        let value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dictionary = value as? [String: Any], let bundleIdentifier = dictionary["CFBundleIdentifier"] as? String, !bundleIdentifier.isEmpty else {
            throw SimToolError("Unable to determine CFBundleIdentifier for app bundle: \(appBundleURL.path)")
        }
        return bundleIdentifier
    }

    private static func launchApp(
        deviceUDID: String,
        bundleIdentifier: String,
        launchEnvironment: [String: String],
        launchArguments: [String] = [],
        timeoutSeconds: TimeInterval?
    ) async throws -> SimulatorAppProcessStepSummary {
        // The simulator's camera, when SimTool has one on for this device.
        let launchEnvironment = SimToolLaunchEnvironment.forApp(deviceUDID: deviceUDID, merging: launchEnvironment)
        let output = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: simctlLaunchArguments(
                deviceUDID: deviceUDID,
                bundleIdentifier: bundleIdentifier,
                launchArguments: launchArguments
            ),
            environment: launchEnvironment.isEmpty ? nil : simctlChildEnvironment(launchEnvironment: launchEnvironment),
            timeoutSeconds: timeoutSeconds
        )
        return SimulatorAppProcessStepSummary(name: "simctl launch", output: output)
    }

    /// Internal rather than private: the project-config loader validates
    /// `profiles[].env` keys against the same rule a launch's `env` uses.
    static func isValidEnvironmentKey(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        for scalar in key.unicodeScalars {
            let value = scalar.value
            let isLetter = (65...90).contains(value) || (97...122).contains(value)
            let isNumber = (48...57).contains(value)
            guard isLetter || isNumber || value == 95 else { return false }
        }
        return true
    }

    static func isMissingInstallLaunchFailure(_ step: SimulatorAppProcessStepSummary) -> Bool {
        let text = (step.stdout + "\n" + step.stderr).lowercased()
        return text.contains("not installed") || text.contains("no such application") || text.contains("could not be found")
    }
}
