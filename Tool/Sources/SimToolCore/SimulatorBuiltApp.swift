import Foundation

/// The app SimTool installs on a simulator: a `.app` the project's own build
/// system made for the iOS simulator. SimTool builds nothing; it takes the
/// bundle where the call (`appPath`) or the project config (`appPath:`) says
/// it is, and says plainly when there is none.
public struct SimulatorBuiltApp: Codable, Equatable, Sendable {
    /// The `.app`, absolute.
    public var path: String
    public var bundleIdentifier: String
    /// Who named the path, for messages: "the call's `appPath`", "`appPath` in config.local.yml".
    public var source: String

    public init(path: String, bundleIdentifier: String, source: String) {
        self.path = path
        self.bundleIdentifier = bundleIdentifier
        self.source = source
    }

    /// The built app a call asks for: `explicit` (the call's `parameter`,
    /// already absolute), else the config's `appPath`. A path that names no
    /// simulator `.app` is an error that says where it looked and what to do,
    /// and so is no path at all. `alternative`: what the call can do instead
    /// of installing — said at the end of that error.
    public static func resolve(
        explicit: String?,
        config: ProjectConfig?,
        parameter: String = "appPath",
        alternative: String? = "To launch what the simulator already has, pass `noInstall`."
    ) throws -> SimulatorBuiltApp {
        if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try at(explicit, source: "the call's `\(parameter)`")
        }
        let noInstall = alternative.map { " " + $0 } ?? ""
        guard let config else {
            throw SimToolError("No app to install: pass `\(parameter)` — the .app your build system made for the iOS simulator — or run inside a project whose \(ProjectConfigLoader.displayPath) names one in `appPath:`. SimTool does not build apps.\(noInstall)")
        }
        guard let path = config.appPath else {
            throw SimToolError(missingMessage(config: config, parameter: parameter) + noInstall)
        }
        return try at(path, source: "`appPath` in \(config.appPathFile ?? SimToolDirectory.configFileName)")
    }

    /// The `.app` at `path`, checked: it is there, it is a bundle, and it is
    /// built for the simulator.
    static func at(_ path: String, source: String) throws -> SimulatorBuiltApp {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw SimToolError(notFoundMessage(url, source: source))
        }
        guard isDirectory.boolValue, url.pathExtension == "app" else {
            throw SimToolError("\(url.path) (\(source)) is not an .app bundle. app_launch and test_run install the .app a simulator build makes; app_install also takes an .ipa or a tar of an .app.")
        }
        let info = try SimulatorAppInstaller.info(of: url, forDevice: false)
        return SimulatorBuiltApp(path: url.path, bundleIdentifier: info.bundleId, source: source)
    }

    /// No `appPath:` in the config: what to set, and that the old `build:`
    /// block — when the config still has one — is no longer what says it.
    static func missingMessage(config: ProjectConfig, parameter: String = "appPath") -> String {
        var message = "No app to install: the project config has no `appPath:`, and SimTool does not build apps. Build \(config.bundleId) for the iOS simulator with your build system, then set `appPath:` to the .app it makes — in \(ProjectConfigLoader.displayPath) when the path is the same for everyone, in \(ProjectConfigLoader.localDisplayPath) when it is this machine's — or pass `\(parameter)`."
        if !config.ignoredBuild.isEmpty {
            message += " The `build:` block in \(config.ignoredBuild.joined(separator: " and ")) is no longer read."
        }
        return message
    }

    /// A path with nothing at it: where that was, who named it, and — when
    /// the folder is there — the apps it does hold, since a configuration or
    /// a product name may be all that is off.
    static func notFoundMessage(_ url: URL, source: String) -> String {
        var message = "No app at \(url.path) (\(source)). SimTool does not build apps: build it for the iOS simulator with your build system first, or point `appPath` at the .app it makes."
        let folder = url.deletingLastPathComponent()
        if let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
            let apps = names.filter { $0.hasSuffix(".app") }.sorted()
            if !apps.isEmpty {
                let shown = apps.prefix(5).joined(separator: ", ")
                message += " \(folder.path) holds: \(shown)\(apps.count > 5 ? ", …" : "")."
            }
        }
        return message
    }
}
