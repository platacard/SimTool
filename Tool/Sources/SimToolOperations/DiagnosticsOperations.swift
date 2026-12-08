import Darwin
import Foundation
import SimToolClient
import SimToolCore

/// One row of `doctor`.
public struct ToolCheck: Codable, Equatable, Sendable {
    public var name: String
    public var available: Bool
    public var detail: String
    /// Shown instead of available/missing for a check that is not about a tool being there.
    public var status: String?

    public init(name: String, available: Bool, detail: String, status: String? = nil) {
        self.name = name
        self.available = available
        self.detail = detail
        self.status = status
    }
}

/// What `doctor` answers.
public struct DoctorReport: Codable, Equatable, Sendable {
    public var checks: [ToolCheck]
}

/// What `reap` answers.
public struct ReapPayload: Encodable, Sendable {
    public var simulators: [SimulatorLeaseSweep.Outcome]
    public var dryRun: Bool
}

public struct DoctorRequest: Equatable, Sendable {
    /// A physical iPhone or iPad (id or name) whose readiness AXe checks.
    public var device: String?

    public init(device: String? = nil) {
        let trimmed = device?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.device = trimmed?.isEmpty == true ? nil : trimmed
    }
}

public struct KillRequest: Equatable, Sendable {
    public enum Plan: Equatable, Sendable {
        case orphans
        case pid(Int32)
        case session(String?)
    }

    public let plan: Plan

    public init(sessionId: String?, orphans: Bool) throws {
        if orphans {
            guard sessionId == nil else { throw SimToolError("`orphans` stops every orphan; name no process with it.") }
            plan = .orphans
        } else if let pid = Self.pid(sessionId) {
            plan = .pid(pid)
        } else {
            plan = .session(sessionId)
        }
    }

    /// Up to six digits is a PID — no PID on a Mac has more — and never the
    /// start of a session id: a PID that just exited must not stop whichever
    /// server's id happens to begin with it.
    public static func pid(_ argument: String?) -> Int32? {
        guard let argument, (1...6).contains(argument.count), argument.allSatisfy({ ("0"..."9").contains($0) }), let pid = Int32(argument), pid > 0 else { return nil }
        return pid
    }
}

public struct ReapRequest: Equatable, Sendable {
    public var all: Bool
    public var dryRun: Bool

    public init(all: Bool = false, dryRun: Bool = false) {
        self.all = all
        self.dryRun = dryRun
    }
}

public enum DiagnosticsOperations {
    // MARK: - doctor

    public static func doctor(_ request: DoctorRequest, context: OperationContext) async throws -> DoctorReport {
        async let simctl = check(executable: "/usr/bin/xcrun", arguments: ["--find", "simctl"])
        let developerDir = DeveloperFrameworks.developerDir()
        let axeLocation = try? await AxeClient.locate()
        let axeVersion = axeLocation != nil ? try? await AxeClient.version() : nil
        var checks = [
            ToolCheck(name: "simctl", available: await simctl.available, detail: await simctl.detail),
            axeCheck(axeLocation, version: axeVersion),
            framework(named: "CoreSimulator", developerDir: developerDir),
            framework(named: "SimulatorKit", developerDir: developerDir),
        ]
        // Foldables: a runtime that runs one, and Device Hub's hold on each booted one's input.
        var foldable = [await FoldableReadiness.runtimeCheck(), await FoldableReadiness.previewCheck(executable: context.executable, developerDir: developerDir)]
        foldable += await FoldableReadiness.inputChecks(for: (try? await SimulatorDeviceClient.listDevices()) ?? [])
        checks += foldable.map { ToolCheck(name: $0.name, available: $0.available, detail: $0.detail) }
        if let axeVersion, axeVersion >= AxeVersion.supported {
            checks.append(physicalDevicesCheck(try? await PhysicalDevices.listDevices()))
        }
        var proxy: ProxyStatusReport?
        if let mine = context.project.server, let url = URL(string: mine.api) {
            proxy = await ProxyOperations.status(server: url)
        }
        checks.append(projectConfigCheck(context.project))
        checks.append(networkLoggerCheck(await networkLoggerReport(context.project), proxyMode: proxy?.intercepting == true))
        if let proxy {
            checks += proxyChecks(proxy)
        }
        if let device = request.device {
            checks.append(await deviceReadiness(device))
        }
        return DoctorReport(checks: checks)
    }

    /// The project's config: which files were read, in which format, what
    /// the personal file changes — or why it could not be read.
    public static func projectConfigCheck(_ project: ProjectContext) -> ToolCheck {
        let name = "project config"
        if let error = project.configError {
            return ToolCheck(name: name, available: false, detail: error, status: "error")
        }
        guard let config = project.config else {
            return ToolCheck(name: name, available: true, detail: "No \(ProjectConfigLoader.displayPath) or \(SimToolDirectory.localConfigFileName) here or above: tools take `device`, and project_init writes both.", status: "none")
        }
        let files = config.files
        var detail = [files.summary]
        if let local = files.local.map({ ($0 as NSString).lastPathComponent }), files.shared != nil {
            let overlay = files.overlay
            var changes: [String] = []
            if !overlay.overrides.isEmpty { changes.append("overrides \(overlay.overrides.joined(separator: ", "))") }
            if !overlay.removes.isEmpty { changes.append("removes \(overlay.removes.joined(separator: ", "))") }
            if !overlay.adds.isEmpty { changes.append("adds \(overlay.adds.joined(separator: ", "))") }
            if !changes.isEmpty { detail.append("\(local) \(changes.joined(separator: "; "))") }
        }
        detail += files.hints
        return ToolCheck(name: name, available: true, detail: detail.joined(separator: ". "), status: "loaded")
    }

    /// AXe's own readiness check of one physical device, and what to do if it is not ready.
    static func deviceReadiness(_ value: String) async -> ToolCheck {
        let name = "device \(value)"
        do {
            let axe = try await AxeClient.url()
            let physical = try await SimulatorDeviceClient.physicalDevice(value)
            let udid = physical?.udid ?? value
            let output = try await ProcessRunner.run(executable: axe, arguments: ["doctor", "--udid", udid], timeoutSeconds: 60)
            let text = [output.stdoutString, output.stderrString]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let ready = output.status == 0
            return ToolCheck(
                name: physical.map { "device \($0.name)" } ?? name,
                available: ready,
                detail: text.isEmpty ? (ready ? "ready" : "AXe's check failed (exit \(output.status))") : text,
                status: ready ? "ready" : "not ready"
            )
        } catch is CancellationError {
            return ToolCheck(name: name, available: false, detail: "cancelled", status: "not checked")
        } catch {
            return ToolCheck(name: name, available: false, detail: (error as? SimToolError)?.message ?? error.localizedDescription, status: "not checked")
        }
    }

    /// AXe: which one SimTool runs — its own, the one `SIMTOOL_AXE` names, or
    /// the one in PATH — and whether it is the release SimTool expects: 2 or
    /// later, which a physical device needs; a simulator still works with 1.x.
    public static func axeCheck(_ location: AxeClient.Location?, version: AxeVersion?) -> ToolCheck {
        guard let location else {
            return ToolCheck(name: "axe", available: false, detail: "not found — the accessibility tree, typing, and every physical device need it. \(AxeClient.installHint)")
        }
        let path = location.url.path
        let which = switch location.source {
        case .bundled: "SimTool's own"
        case .environment: AxeClient.environmentKey
        case .path: "PATH"
        }
        guard let version else {
            return ToolCheck(name: "axe", available: false, detail: "\(path) (\(which)): `axe --version` did not answer", status: "broken")
        }
        guard version >= AxeVersion.supported else {
            return ToolCheck(name: "axe", available: false, detail: "AXe \(version) at \(path) (\(which)): SimTool expects AXe \(AxeVersion.supported.major) or later, and a physical device needs it — brew upgrade axe", status: "outdated")
        }
        return ToolCheck(name: "axe", available: true, detail: "AXe \(version) at \(path) (\(which))")
    }

    /// The physical devices AXe can drive, as one line.
    public static func physicalDevicesCheck(_ devices: [SimulatorDevice]?) -> ToolCheck {
        guard let devices else {
            return ToolCheck(name: "physical devices", available: true, detail: "AXe could not list them.", status: "not checked")
        }
        guard !devices.isEmpty else {
            return ToolCheck(name: "physical devices", available: true, detail: "None paired: pair an iPhone or iPad in Xcode and turn on Developer Mode.", status: "none")
        }
        let listed = devices.map { "\($0.name) (\($0.model ?? "device"), \($0.state))" }.joined(separator: ", ")
        return ToolCheck(name: "physical devices", available: true, detail: listed + ". doctor with `device` set checks one.", status: "\(devices.count) paired")
    }

    /// What answered about the app's network logger: nothing (no server of this
    /// project runs), or the server's mock handshake, which carries the logger's report.
    public enum LoggerSource: Equatable, Sendable {
        case noServer
        case server(MockAcknowledgementPayload)
    }

    /// The app links the logger as a package and SimTool comes from Homebrew or
    /// mise; nothing else keeps the two on one release. Only a running server
    /// has heard from the app, so this asks the one serving this project, and
    /// compares what the app reported with this SimTool. In proxy mode the
    /// proxy logs the app's calls and the logger stays off: silence is due.
    public static func networkLoggerCheck(_ source: LoggerSource, simtool: String = SimToolVersion.base, proxyMode: Bool = false) -> ToolCheck {
        let name = "network logger"
        guard case .server(let ack) = source else {
            return ToolCheck(name: name, available: true, detail: "No SimTool server for this project is running: the app's logger is compared once one serves the app.", status: "not checked")
        }
        guard let report = ack.logger else {
            if proxyMode {
                return ToolCheck(name: name, available: true, detail: "Off in proxy mode: SimTool's proxy logs the app's calls, and an app it launches gets SIMTOOL_NETWORK_LOGGER=0.", status: "off")
            }
            return ToolCheck(name: name, available: true, detail: "No app has reported to this project's server yet.", status: "not heard")
        }
        if let warning = NetworkLoggerCompatibility.warning(reported: report.version, cli: simtool) {
            return ToolCheck(name: name, available: false, detail: warning, status: "mismatch")
        }
        let linked = report.version.map { "SimToolNetworkLogger \($0)" } ?? "A SimToolNetworkLogger that reports no version"
        return ToolCheck(name: name, available: true, detail: "\(linked), SimTool is \(simtool).", status: "matches")
    }

    /// SimTool's proxy of the server serving this project, in proxy mode:
    /// what it decrypts and how its protobuf schemas are.
    public static func proxyChecks(_ status: ProxyStatusReport) -> [ToolCheck] {
        let degraded = status.hosts.filter { $0.mode == "degraded" }
        var checks = [ToolCheck(
            name: "proxy",
            available: degraded.isEmpty && status.warnings.allSatisfy { !$0.contains("did not connect") },
            detail: "Decrypting \(status.intercept.joined(separator: ", "))" + (status.warnings.isEmpty ? "." : ": " + status.warnings.joined(separator: "; ")),
            status: degraded.isEmpty ? "intercepting" : "\(degraded.count) degraded"
        )]
        if let schemas = status.schemas {
            let detail: String
            switch schemas.state {
            case "ready": detail = "\(schemas.messages) messages, \(schemas.methods) methods\(schemas.key.map { " (\($0))" } ?? "")" + (schemas.warnings.isEmpty ? "." : ": " + schemas.warnings.joined(separator: "; "))
            case "building": detail = "Building — messages show as numbered fields until it is done."
            case "stale": detail = "In use: the set from \(schemas.key ?? "an earlier build"); the new build failed: \(schemas.reason ?? "")"
            default: detail = "None: \(schemas.reason ?? "no set") — messages show as numbered fields, mocks of gRPC bodies are refused."
            }
            checks.append(ToolCheck(name: "protobuf schemas", available: schemas.state == "ready", detail: detail, status: schemas.state))
        }
        return checks
    }

    private static func networkLoggerReport(_ project: ProjectContext) async -> LoggerSource {
        guard let mine = project.server,
              let url = URL(string: mine.api),
              let ack = try? await SimToolClient(baseURL: url).mockAcknowledgement() else {
            return .noServer
        }
        return .server(ack)
    }

    private static func framework(named name: String, developerDir: String) -> ToolCheck {
        if let path = DeveloperFrameworks.frameworkBundlePath(name, developerDir: developerDir) {
            return ToolCheck(name: name, available: true, detail: path)
        }
        let searched = DeveloperFrameworks.candidateBundlePaths(name, developerDir: developerDir).joined(separator: ", ")
        return ToolCheck(name: name, available: false, detail: "not found in: \(searched)")
    }

    private static func check(executable: String, arguments: [String]) async -> (available: Bool, detail: String) {
        do {
            let output = try await ProcessRunner.run(executable: URL(fileURLWithPath: executable), arguments: arguments)
            if output.status == 0 {
                return (true, output.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return (false, output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: - ps, kill, reap

    public static func ps() -> SimToolProcessList {
        SimToolProcessDiscovery.take()
    }

    /// The session an id names. A prefix counts, because the ids sessions
    /// lists are shown shortened: the id a person can see is not one they can
    /// paste, and "No matching session found" for a session listed a line
    /// above is a lie about the state of the machine.
    ///
    /// An exact match wins over a prefix, and an ambiguous prefix names the
    /// candidates rather than picking one — stopping the wrong server is worse
    /// than stopping none.
    public static func select(id: String, among sessions: [SessionInfo]) throws -> SessionInfo {
        if let exact = sessions.first(where: { $0.sessionId == id }) { return exact }
        let matches = sessions.filter { $0.sessionId.hasPrefix(id) }
        switch matches.count {
        case 1: return matches[0]
        case 0: throw SimToolError("No session matches \(id).")
        default:
            throw SimToolError(
                "\(id) matches \(matches.count) sessions: \(matches.map(\.sessionId).joined(separator: ", ")). Name one of them."
            )
        }
    }

    /// Stops a session, a SimTool process or the orphans. `control` is
    /// injectable for tests; a tool passes the standard one.
    public static func kill(_ request: KillRequest, control: SimToolProcessControl = .standard) async throws -> any Encodable & Sendable {
        switch request.plan {
        case .orphans:
            return ProcessKillPayload(outcomes: await control.killOrphans())
        case .pid(let pid):
            do {
                return ProcessKillPayload(outcomes: [try await control.kill(pid: pid)])
            } catch SimToolProcessControl.Refusal.ownProcess {
                throw SimToolError("PID \(pid) is this tool session itself: it is not stopped from here.")
            }
        case .session(let id):
            let session: SessionInfo?
            if let id {
                session = try select(id: id, among: try SessionStore.shared.list())
            } else {
                session = try SessionStore.shared.latest()
            }
            guard let session else { throw SimToolError("No matching session found") }
            await SessionControl.stop(session)
            return ["killed": session.sessionId]
        }
    }

    public static func reap(_ request: ReapRequest) async -> ReapPayload {
        let outcomes = await SimulatorLeaseSweep().run(scope: request.all ? .all : .idle, dryRun: request.dryRun)
        return ReapPayload(simulators: outcomes, dryRun: request.dryRun)
    }
}
