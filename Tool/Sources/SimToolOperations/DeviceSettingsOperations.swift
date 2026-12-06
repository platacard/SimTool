import Foundation
import SimToolClient
import SimToolCore
import SimToolNetworkLogger

// The simulator's settings and switches — what Simulator.app kept in its menus
// and Device Hub dropped. Each tool reads a setting back without a value and
// changes it with one; a change is reported to the viewers watching the
// device. A request type checks everything a call can get wrong before the
// device is touched (the rules the commands' `validate()` once held).

/// What every settings tool shares.
enum DeviceSettingsSupport {
    /// The app a tool acts on: the one named, else the project's `bundleId`.
    static func configuredApp(_ app: String?, project: ProjectContext) throws -> String {
        if let app, !app.isEmpty { return app }
        if let bundleId = project.config?.bundleId { return bundleId }
        throw SimToolError("Pass `app` (a bundle id), or run in a project whose config names bundleId.")
    }

    /// A path a call names: `~` expanded, a relative one from the project's directory.
    static func fileURL(_ path: String, project: ProjectContext) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        return project.directory.appendingPathComponent(expanded).standardizedFileURL
    }

    static func parseOnOff(_ raw: String, _ what: String) throws -> Bool {
        switch raw.lowercased() {
        case "on", "true", "yes", "1", "enabled": return true
        case "off", "false", "no", "0", "disabled": return false
        default: throw SimToolError("\(what) takes on or off, not \(raw)")
        }
    }

    /// Performs one change and answers with what the device reports afterwards.
    static func change(_ control: DeviceControlPayload, device: SimulatorDevice, app: String? = nil) async throws -> CommandResultPayload {
        let result = try await ActivityReporter(device: device).control(control) {
            try await SimulatorDeviceControl.perform(control, deviceUDID: device.udid, app: app)
        }
        return CommandResultPayload(ok: true, stdout: result, stderr: "")
    }

    /// Says (as notes) what the device would not tell.
    static func report(_ settings: SimulatorSettings, context: OperationContext) -> SimulatorSettings {
        for (name, reason) in (settings.unavailable ?? [:]).sorted(by: { $0.key < $1.key }) {
            context.note("cannot read \(name): \(reason)")
        }
        return settings
    }
}

// MARK: - ui

public struct UIRequest: Equatable, Sendable {
    public enum Plan: Equatable, Sendable {
        case readAll
        case readAccessibility(SimulatorAccessibilitySetting)
        case readPart(SimulatorSettings.Part, name: String)
        case change(DeviceControlPayload)
    }

    public var setting: String?
    public var value: String?
    public var device: String?
    public let plan: Plan

    public init(setting: String?, value: String?, device: String?) throws {
        self.setting = setting
        self.value = value
        self.device = device
        guard let setting else {
            guard value == nil else { throw SimToolError("`value` needs `setting`: name the setting to change.") }
            plan = .readAll
            return
        }
        if let accessibility = SimulatorAccessibilitySetting(parsing: setting) {
            guard let value else { plan = .readAccessibility(accessibility); return }
            plan = .change(DeviceControlPayload(action: "accessibility", option: accessibility.rawValue, value: value))
            return
        }
        let action: String
        let part: SimulatorSettings.Part
        switch setting.lowercased() {
        case "appearance": (action, part) = ("appearance", .appearance)
        case "text-size", "content-size", "textsize": (action, part) = ("content-size", .contentSize)
        case "contrast", "increase-contrast": (action, part) = ("increase-contrast", .increaseContrast)
        default: throw SimToolError("Unknown setting \(setting): use appearance, text-size, contrast or \(SimulatorAccessibilitySetting.names)")
        }
        guard let value else { plan = .readPart(part, name: setting.lowercased()); return }
        plan = .change(action == "increase-contrast"
            ? DeviceControlPayload(action: action, enabled: try DeviceSettingsSupport.parseOnOff(value, "contrast"))
            : DeviceControlPayload(action: action, value: value))
    }
}

// MARK: - debug

public struct DebugRequest: Equatable, Sendable {
    public enum Plan: Equatable, Sendable {
        case readAll
        case readOne(SimulatorDebugOption)
        case change(DeviceControlPayload)
    }

    public var option: String?
    public var state: String?
    public var device: String?
    public let plan: Plan

    public init(option: String?, state: String?, device: String?) throws {
        self.option = option
        self.state = state
        self.device = device
        guard let raw = option else {
            guard state == nil else { throw SimToolError("`state` needs `option`: name the switch to flip.") }
            plan = .readAll
            return
        }
        if raw.lowercased() == "memory-warning" {
            guard state == nil else { throw SimToolError("memory-warning takes no value") }
            plan = .change(DeviceControlPayload(action: "memory-warning"))
            return
        }
        guard let parsed = SimulatorDebugOption(parsing: raw) else {
            throw SimToolError("Unknown debug option \(raw): use \(SimulatorDebugOption.names) or memory-warning")
        }
        guard let state else { plan = .readOne(parsed); return }
        plan = .change(DeviceControlPayload(action: "debug", option: parsed.rawValue, enabled: try DeviceSettingsSupport.parseOnOff(state, parsed.rawValue)))
    }
}

// MARK: - biometrics

public struct BiometricsRequest: Equatable, Sendable {
    public var action: SimulatorBiometricAction?
    public var device: String?

    public init(action: String?, device: String?) throws {
        self.device = device
        guard let action else { self.action = nil; return }
        guard let parsed = SimulatorBiometricAction(parsing: action) else {
            throw SimToolError("Unknown action \(action): use enroll, unenroll, match or nomatch")
        }
        self.action = parsed
    }
}

// MARK: - push

public struct PushRequest: Equatable, Sendable {
    public var file: String?
    /// The payload as JSON text.
    public var payload: String?
    public var alert: String?
    public var app: String?
    public var device: String?

    public init(file: String?, payload: String?, alert: String?, app: String?, device: String?) throws {
        guard [file != nil, payload != nil, alert != nil].filter({ $0 }).count == 1 else {
            throw SimToolError("Give exactly one of `file` (a payload file), `payload` or `alert`")
        }
        // A tool's input is the protocol's channel: there is no stdin to read.
        if file == "-" { throw SimToolError("`file` is a path: a payload on stdin is not available here — pass `payload` as JSON, or `alert`.") }
        self.file = file
        self.payload = payload
        self.alert = alert
        self.app = app
        self.device = device
    }

    /// The payload's bytes: the alert's plain one, the text, or the file.
    func data(project: ProjectContext) throws -> Data {
        if let alert { return try JSONSerialization.data(withJSONObject: ["aps": ["alert": alert, "sound": "default"]]) }
        if let payload { return Data(payload.utf8) }
        let url = DeviceSettingsSupport.fileURL(file ?? "", project: project)
        do { return try Data(contentsOf: url) } catch {
            throw SimToolError("Could not read \(url.path): \(error.localizedDescription)")
        }
    }
}

// MARK: - status_bar

public struct StatusBarRequest: Equatable, Sendable {
    public enum Plan: Equatable, Sendable {
        case read
        case clean
        case clear
        case fields(SimulatorStatusBar)
    }

    public var device: String?
    public let plan: Plan

    public init(preset: String?, fields: SimulatorStatusBar, device: String?) throws {
        self.device = device
        if let preset, !["clean", "clear"].contains(preset.lowercased()) { throw SimToolError("Unknown preset \(preset): use clean or clear") }
        if preset != nil, !fields.isEmpty { throw SimToolError("Give a preset or fields to override, not both") }
        switch preset?.lowercased() {
        case "clear": plan = .clear
        case "clean": plan = .clean
        default: plan = fields.isEmpty ? .read : .fields(fields)
        }
    }
}

// MARK: - location

public struct LocationRequest: Equatable, Sendable {
    public enum Plan: Equatable, Sendable {
        case read
        case change(DeviceControlPayload)
    }

    public var device: String?
    public let plan: Plan

    public init(action: String?, points: [String], speed: Double?, interval: Double?, distance: Double?, device: String?) throws {
        self.device = device
        guard let action else {
            guard points.isEmpty else { throw SimToolError("`points` needs `action`: set or route.") }
            plan = .read
            return
        }
        let waypoints = try points.map { raw -> SimulatorCoordinate in
            guard let point = SimulatorCoordinate(parsing: raw) else { throw SimToolError("\(raw) is not a latitude,longitude pair like 37.3349,-122.0090") }
            return point
        }
        switch action.lowercased() {
        case "clear":
            guard waypoints.isEmpty else { throw SimToolError("clear takes no points") }
            plan = .change(DeviceControlPayload(action: "location", value: "clear"))
        case "set":
            guard waypoints.count == 1 else { throw SimToolError("set takes one point; route takes two or more") }
            plan = .change(DeviceControlPayload(action: "location", location: SimulatorLocation(waypoints: waypoints)))
        case "route", "start":
            guard waypoints.count >= 2 else { throw SimToolError("A route takes two or more points") }
            plan = .change(DeviceControlPayload(action: "location", location: SimulatorLocation(waypoints: waypoints, speed: speed, interval: interval, distance: distance)))
        default:
            throw SimToolError("Unknown action \(action): use set, route or clear")
        }
    }
}

// MARK: - settings

public struct SettingsRequest: Equatable, Sendable {
    public var device: String?
    public init(device: String?) { self.device = device }
}

// MARK: - permissions

public struct PermissionsRequest: Equatable, Sendable {
    public enum Plan: Equatable, Sendable {
        case readAll
        case set(SimulatorPermissionDecision, SimulatorPermission)
        case resetAll
    }

    public var app: String?
    public var device: String?
    public let plan: Plan

    public init(decision: String?, permission: String?, app: String?, device: String?) throws {
        self.app = app
        self.device = device
        guard let decision else {
            guard permission == nil else { throw SimToolError("`permission` needs `decision`: grant, deny, reset or always.") }
            plan = .readAll
            return
        }
        guard let parsed = SimulatorPermissionDecision(parsing: decision) else { throw SimToolError("Unknown decision \(decision): use grant, deny, reset or always") }
        guard let permission else { throw SimToolError("Name the permission: \(SimulatorPermission.names)") }
        if permission.lowercased() == "all" {
            guard parsed == .reset else { throw SimToolError("Only reset takes all") }
            plan = .resetAll
            return
        }
        guard let known = SimulatorPermission(parsing: permission) else { throw SimToolError("Unknown permission \(permission): use \(SimulatorPermission.names)") }
        plan = .set(parsed, known)
    }
}

// MARK: - keychain

public struct KeychainRequest: Equatable, Sendable {
    public enum Action: String, Equatable, Sendable { case reset, addCert = "add-cert" }

    public var action: Action
    public var file: String?
    public var device: String?

    public init(action: String, file: String?, device: String?) throws {
        guard let parsed = Action(rawValue: action.lowercased()) else { throw SimToolError("Unknown action \(action): use reset or add-cert") }
        switch parsed {
        case .reset: if file != nil { throw SimToolError("reset takes no file") }
        case .addCert: if file == nil { throw SimToolError("\(action) takes a certificate file") }
        }
        self.action = parsed
        self.file = file
        self.device = device
    }
}

// MARK: - camera

public struct CameraRequest: Equatable, Sendable {
    public enum Plan: Equatable, Sendable {
        case show
        case off
        case environment
        case webcam(camera: String?)
        case file(String)
    }

    public var device: String?
    public let plan: Plan

    public init(source: String?, camera: String?, device: String?) throws {
        self.device = device
        if camera != nil, source?.lowercased() != "webcam" { throw SimToolError("`camera` goes with the source webcam") }
        switch source?.lowercased() {
        case nil: plan = .show
        case "off": plan = .off
        case "env": plan = .environment
        case "webcam": plan = .webcam(camera: camera)
        default: plan = .file(source ?? "")
        }
    }
}

// MARK: - network_condition

public struct NetworkConditionToolRequest: Equatable, Sendable {
    public var profile: String?
    public var down: Double?
    public var up: Double?
    public var delay: Double?
    public var downDelay: Double?
    public var upDelay: Double?
    public var loss: Double?
    public var relaunch: Bool
    public var device: String?

    public init(profile: String?, down: Double? = nil, up: Double? = nil, delay: Double? = nil, downDelay: Double? = nil, upDelay: Double? = nil, loss: Double? = nil, relaunch: Bool = false, device: String? = nil) {
        self.profile = profile
        self.down = down
        self.up = up
        self.delay = delay
        self.downDelay = downDelay
        self.upDelay = upDelay
        self.loss = loss
        self.relaunch = relaunch
        self.device = device
    }

    public var listsProfiles: Bool { profile?.lowercased() == "list" }
    var hasNumbers: Bool { [down, up, delay, downDelay, upDelay, loss].contains { $0 != nil } }
    /// Nothing asked to change: show what is emulated.
    public var isRead: Bool { profile == nil && !hasNumbers }

    var wire: NetworkConditionRequest {
        NetworkConditionRequest(
            profile: profile ?? "custom",
            downKbps: down, upKbps: up, delayMs: delay, downDelayMs: downDelay, upDelayMs: upDelay, loss: loss,
            relaunch: relaunch
        )
    }
}

// MARK: - the operations

public enum DeviceSettingsOperations {
    private static func settingsLines(_ context: OperationContext, _ settings: SimulatorSettings) -> SimulatorSettings {
        DeviceSettingsSupport.report(settings, context: context)
    }

    public static func ui(_ request: UIRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(request.device, context: context)
        switch request.plan {
        case .readAll:
            return settingsLines(context, await SimulatorDeviceControl.read(deviceUDID: device.udid, parts: [.appearance, .contentSize, .increaseContrast, .accessibility]))
        case .readAccessibility:
            return settingsLines(context, await SimulatorDeviceControl.read(deviceUDID: device.udid, parts: [.accessibility]))
        case .readPart(let part, _):
            return settingsLines(context, await SimulatorDeviceControl.read(deviceUDID: device.udid, parts: [part]))
        case .change(let control):
            return try await DeviceSettingsSupport.change(control, device: device)
        }
    }

    public static func debug(_ request: DebugRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(request.device, context: context)
        switch request.plan {
        case .readAll, .readOne:
            return settingsLines(context, await SimulatorDeviceControl.read(deviceUDID: device.udid, parts: [.debug]))
        case .change(let control):
            return try await DeviceSettingsSupport.change(control, device: device)
        }
    }

    public static func biometrics(_ request: BiometricsRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(request.device, context: context)
        guard let action = request.action else {
            return settingsLines(context, await SimulatorDeviceControl.read(deviceUDID: device.udid, deviceType: device.deviceTypeIdentifier, parts: [.biometrics]))
        }
        return try await DeviceSettingsSupport.change(DeviceControlPayload(action: "biometrics", value: action.rawValue), device: device)
    }

    public static func push(_ request: PushRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(request.device, context: context)
        let bundleId = try DeviceSettingsSupport.configuredApp(request.app, project: context.project)
        let data = try request.data(project: context.project)
        let value: NetworkLoggerJSONValue
        do { value = try JSONDecoder().decode(NetworkLoggerJSONValue.self, from: data) } catch {
            throw SimToolError("The payload is not JSON: \(error.localizedDescription)")
        }
        return try await DeviceSettingsSupport.change(DeviceControlPayload(action: "push", bundleId: bundleId, payload: value), device: device)
    }

    public static func statusBar(_ request: StatusBarRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(request.device, context: context)
        let control: DeviceControlPayload
        switch request.plan {
        case .clear: control = DeviceControlPayload(action: "status-bar", value: "clear")
        case .clean: control = DeviceControlPayload(action: "status-bar", statusBar: .clean)
        case .fields(let fields): control = DeviceControlPayload(action: "status-bar", statusBar: fields)
        case .read:
            return settingsLines(context, await SimulatorDeviceControl.read(deviceUDID: device.udid, parts: [.statusBar]))
        }
        return try await DeviceSettingsSupport.change(control, device: device)
    }

    public static func location(_ request: LocationRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(request.device, context: context)
        switch request.plan {
        case .read:
            return settingsLines(context, await SimulatorDeviceControl.read(deviceUDID: device.udid, parts: [.location]))
        case .change(let control):
            return try await DeviceSettingsSupport.change(control, device: device)
        }
    }

    public static func settings(_ request: SettingsRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(request.device, context: context)
        return settingsLines(context, await SimulatorDeviceControl.read(deviceUDID: device.udid, deviceType: device.deviceTypeIdentifier))
    }

    public static func permissions(_ request: PermissionsRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(request.device, context: context)
        let bundleId = try DeviceSettingsSupport.configuredApp(request.app, project: context.project)
        switch request.plan {
        case .readAll:
            return try await SimulatorPermissionClient.read(bundleId: bundleId, deviceUDID: device.udid)
        case .set(let decision, let permission):
            return try await DeviceSettingsSupport.change(
                DeviceControlPayload(action: "permission", option: permission.rawValue, value: decision.rawValue, bundleId: bundleId),
                device: device
            )
        case .resetAll:
            var lines: [String] = []
            for each in SimulatorPermission.allCases {
                let result = try await DeviceSettingsSupport.change(
                    DeviceControlPayload(action: "permission", option: each.rawValue, value: "reset", bundleId: bundleId),
                    device: device
                )
                lines.append(result.stdout)
            }
            return CommandResultPayload(ok: true, stdout: lines.joined(separator: "\n"), stderr: "")
        }
    }

    public static func keychain(_ request: KeychainRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(request.device, context: context)
        var certificate: String?
        if let file = request.file {
            let url = DeviceSettingsSupport.fileURL(file, project: context.project)
            do { certificate = try Data(contentsOf: url).base64EncodedString() } catch {
                throw SimToolError("Could not read \(url.path): \(error.localizedDescription)")
            }
        }
        return try await DeviceSettingsSupport.change(DeviceControlPayload(action: "keychain", value: request.action.rawValue, certificate: certificate), device: device)
    }

    public static func camera(_ request: CameraRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        // The webcam feeds the simulator for as long as a server runs it: with
        // none there is nothing to keep it going once this call ends.
        if case .webcam = request.plan {
            let watched = try await watchedDevice(request.device, context: context)
            if ActivityReporter(device: watched).servers.isEmpty {
                throw SimToolError("The webcam needs a SimTool server watching the device to keep it running: server_start first.")
            }
        }
        let device = try await resolveDeviceToDrive(request.device, context: context)
        let udid = device.udid
        // A server watching the device owns the camera: it runs the webcam and tells its viewers.
        let server = ActivityReporter(device: device).servers.first.map { SimToolClient(baseURL: $0) }
        switch request.plan {
        case .show:
            return try await server?.camera() ?? SimulatorCamera.state(deviceUDID: udid)
        case .off:
            return try await server?.cameraOff() ?? SimulatorCamera.off(deviceUDID: udid)
        case .environment:
            return [
                "DYLD_INSERT_LIBRARIES": try await SimulatorCamera.injectorURL().path,
                "SIMTOOL_CAMERA_DIR": SimulatorCamera.directory(deviceUDID: udid).path,
            ]
        case .webcam(let camera):
            guard let server else { throw SimToolError("The webcam needs a SimTool server watching the device to keep it running: server_start first.") }
            return try await server.setCameraWebcam(camera: camera)
        case .file(let path):
            let file = DeviceSettingsSupport.fileURL(path, project: context.project)
            if let server { return try await server.setCamera(file: file) }
            return try await SimulatorCamera.setFile(file, deviceUDID: udid)
        }
    }

    /// The device a call names, resolved without booting it.
    private static func watchedDevice(_ value: String?, context: OperationContext) async throws -> SimulatorDevice {
        try await SimulatorDeviceClient.resolve(value, configuredSimulator: context.project.config?.simulator)
    }

    public static func networkCondition(_ request: NetworkConditionToolRequest, context: OperationContext) async throws -> any Encodable & Sendable {
        if request.listsProfiles { return NetworkCondition.presets }
        let device = try await resolveDeviceToDrive(request.device, context: context)
        let udid = device.udid
        // A server watching the device owns the conditions: it tells its
        // viewers, puts the change in Activity and can relaunch its app.
        let server = ActivityReporter(device: device).servers.first.map { SimToolClient(baseURL: $0) }
        guard !request.isRead else {
            return try await server?.networkCondition() ?? SimulatorNetworkConditioner.state(deviceUDID: udid)
        }
        let wire = request.wire
        if let server { return try await server.setNetworkCondition(wire) }
        if request.relaunch {
            throw SimToolError("`relaunch` needs a SimTool server watching the device: start one with server_start, and launch the app with app_launch.")
        }
        return try await SimulatorNetworkConditioner.set(wire.resolve(), deviceUDID: udid)
    }
}
