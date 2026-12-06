import Foundation

/// Apps on a physical iPhone or iPad, through `devicectl` — what `simctl
/// install` and `simctl launch` are for a simulator. A device takes only a
/// build signed for it: a development or ad hoc build whose profile names the
/// device.
public enum PhysicalDeviceApps {
    /// `devicectl` installing the `.app` at `bundle` on `deviceUDID`.
    public static func installArguments(bundle: URL, deviceUDID: String) -> [String] {
        ["devicectl", "device", "install", "app", "--device", deviceUDID, bundle.path]
    }

    /// Installs a `.app` bundle built and signed for devices.
    public static func install(bundle: URL, deviceUDID: String) async throws {
        let output = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: installArguments(bundle: bundle, deviceUDID: deviceUDID),
            timeoutSeconds: 600
        )
        guard output.status == 0 else {
            let said = failure(output)
            if said.localizedCaseInsensitiveContains("simulator") || isSimulatorBuild(bundle) {
                throw SimToolError("\(bundle.lastPathComponent) is a simulator build: a device takes a build for iphoneos, signed for it (`-destination generic/platform=iOS`). devicectl: \(said)")
            }
            throw SimToolError("devicectl could not install \(bundle.lastPathComponent): \(said)")
        }
    }

    /// `devicectl` launching `bundleId` on `deviceUDID` — the app already
    /// running ended first — with `environment` and `arguments` as a simulator
    /// launch gets them, `url` opened once it runs, and with `console` its
    /// stdout and stderr on devicectl's own until it exits.
    public static func launchArguments(
        bundleId: String,
        deviceUDID: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        url: String? = nil,
        console: Bool = false
    ) -> [String] {
        var args = ["devicectl", "device", "process", "launch", "--device", deviceUDID, "--terminate-existing"]
        if console { args.append("--console") }
        if !environment.isEmpty, let json = try? JSONSerialization.data(withJSONObject: environment, options: [.sortedKeys]) {
            args += ["--environment-variables", String(decoding: json, as: UTF8.self)]
        }
        if let url, !url.isEmpty { args += ["--payload-url", url] }
        args.append(bundleId)
        if !arguments.isEmpty { args += ["--"] + arguments }
        return args
    }

    /// Launches `bundleId` and returns once it runs.
    public static func launch(bundleId: String, deviceUDID: String, arguments: [String] = [], environment: [String: String] = [:]) async throws {
        let output = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: launchArguments(bundleId: bundleId, deviceUDID: deviceUDID, arguments: arguments, environment: environment),
            timeoutSeconds: 120
        )
        guard output.status == 0 else { throw SimToolError(launchFailure(bundleId: bundleId, said: failure(output))) }
    }

    /// What a failed launch says, with what to do about the usual causes.
    public static func launchFailure(bundleId: String, said: String) -> String {
        var message = "devicectl could not launch \(bundleId): \(said)"
        if said.localizedCaseInsensitiveContains("locked") {
            message += " Unlock the device and try again."
        } else if said.localizedCaseInsensitiveContains("not installed") || said.localizedCaseInsensitiveContains("no application") {
            message += " Install a build signed for the device first: the `app_install` tool with the `.app` and `device`."
        }
        return message
    }

    /// A built `.app`'s platform, from its Info.plist: a simulator build names
    /// `iPhoneSimulator`.
    static func isSimulatorBuild(_ bundle: URL) -> Bool {
        let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist"))
        let platforms = info?["CFBundleSupportedPlatforms"] as? [String] ?? []
        return platforms.contains("iPhoneSimulator")
    }

    static func failure(_ output: ProcessOutput) -> String {
        let lines = (output.stderrString + "\n" + output.stdoutString)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // devicectl's own error, not its progress lines.
        let errors = lines.filter { $0.hasPrefix("ERROR") || $0.hasPrefix("Error") || $0.contains("error") }
        let picked = errors.isEmpty ? Array(lines.suffix(3)) : errors
        return picked.joined(separator: " ").replacingOccurrences(of: "ERROR: ", with: "")
    }
}
