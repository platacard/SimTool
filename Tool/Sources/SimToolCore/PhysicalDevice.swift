import Foundation
import SimToolNetworkLogger

/// A simulator, or an iPhone or iPad connected to this Mac — by cable or over
/// the network, paired in Xcode — that SimTool drives through AXe.
public enum DeviceKind: String, Codable, Sendable {
    case simulator
    case physical
}

extension SimulatorDevice {
    /// A connected iPhone or iPad rather than a simulator.
    public var isPhysical: Bool { kind == .physical }

    /// What `serve` and the viewer show under the device's name.
    public var kindName: String { isPhysical ? "physical device" : "simulator" }
}

/// The iPhones and iPads AXe drives: listing them, telling one from a
/// simulator, and reading its screen.
///
/// A physical device is named by its hardware UDID (`00008150-000A1B2C3D4E5F60`),
/// a simulator by a UUID — which is how a bare UDID tells which one it is.
/// AXe drives both through the same commands; what only a simulator offers
/// (simctl: apps, logs, settings, the camera, recordings) a device refuses
/// with `PhysicalDevices.unsupported`.
public enum PhysicalDevices {
    /// For trying the physical-device path out on a simulator: the UDIDs it
    /// names, comma-separated, are driven through AXe as a device would be —
    /// touches, keys, the picture (as AXe's screenshot stream) — and refuse
    /// what a device refuses. A development aid, not a feature.
    public static let axeDrivenEnvironmentKey = "SIMTOOL_DRIVE_WITH_AXE"

    /// What an app SimTool launches on a physical device finds its proxy in:
    /// `https://simtool:<token>@<this Mac>:<port>`, an HTTP CONNECT proxy
    /// behind TLS that reaches what the Mac reaches — its VPN included. An app
    /// opts in by routing its connections through it (a debug build).
    /// The SDK reads it: `SimToolProxy.routeConnections()`.
    public static let proxyEnvironmentKey = SimToolProxy.environmentKey

    /// Whether `udid` names a physical device: anything that is not a
    /// simulator's UUID, or a simulator `SIMTOOL_DRIVE_WITH_AXE` names.
    public static func isPhysical(udid: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if isHardwareUDID(udid) { return true }
        guard let listed = environment[axeDrivenEnvironmentKey], !listed.isEmpty else { return false }
        return listed.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(udid) == .orderedSame }
    }

    /// A hardware UDID: not a UUID, hex and dashes only (`00008150-000A1B2C3D4E5F60`,
    /// or 40 hex digits on older devices).
    public static func isHardwareUDID(_ udid: String) -> Bool {
        let trimmed = udid.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 20, UUID(uuidString: trimmed) == nil else { return false }
        return trimmed.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    /// The devices AXe can see: paired in Xcode, by cable or over the network.
    /// Needs AXe 2 or later.
    public static func listDevices() async throws -> [SimulatorDevice] {
        try await AxeClient.requireSupported(for: "A physical iPhone or iPad")
        let result = try await AxeClient.runJSON(["list-devices"], timeoutSeconds: 60)
        return parseDevices(result)
    }

    /// The devices of `axe --output json list-devices`'s `data.result`.
    public static func parseDevices(_ result: JSONValue?) -> [SimulatorDevice] {
        let entries = result?.objectValue?["devices"]?.arrayValue ?? result?.arrayValue ?? []
        return entries.compactMap { entry in
            guard let object = entry.objectValue, let udid = object["udid"]?.stringValue, !udid.isEmpty else { return nil }
            let checks = (object["checks"]?.arrayValue ?? []).compactMap(\.objectValue)
            let blocking = checks.first { check in
                let status = check["status"]?.stringValue ?? ""
                return status != "ready" && status != "unchecked"
            }
            let paired = !checks.contains { $0["id"]?.stringValue == "notPaired" && $0["status"]?.stringValue != "ready" }
            // A connection AXe has not checked yet is made when the device is driven.
            let connected = checks.contains { $0["id"]?.stringValue == "deviceNotConnected" && $0["status"]?.stringValue == "ready" }
            let state: String = if !paired {
                "Not paired"
            } else if let blocking, let id = blocking["id"]?.stringValue {
                "Not ready (\(id))"
            } else {
                connected ? "Connected" : "Paired"
            }
            let osVersion = object["osVersion"]?.stringValue
            let model = object["model"]?.stringValue
            return SimulatorDevice(
                udid: udid,
                name: object["name"]?.stringValue ?? model ?? udid,
                runtime: osVersion.map { (model?.hasPrefix("iPad") == true ? "iPadOS " : "iOS ") + $0 } ?? "",
                state: state,
                isAvailable: paired,
                kind: .physical,
                model: model,
                transport: object["transport"]?.stringValue
            )
        }
    }

    /// The device a selector names among the physical ones: a UDID or a name
    /// (or part of one). Never "booted": a physical device is only ever chosen
    /// by name.
    public static func select(_ value: String, from devices: [SimulatorDevice]) -> SimulatorDevice? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let byUDID = devices.first(where: { $0.udid.caseInsensitiveCompare(trimmed) == .orderedSame }) { return byUDID }
        let matches = devices.filter { $0.name.localizedCaseInsensitiveContains(trimmed) || normalizedName($0.name).localizedCaseInsensitiveContains(normalizedName(trimmed)) }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Typographic apostrophes as plain ones: `Alex’s iPhone` is typed `Alex's iPhone`.
    static func normalizedName(_ name: String) -> String {
        name.replacingOccurrences(of: "\u{2019}", with: "'")
    }

    /// A device a hardware UDID names but AXe does not list: used as it is,
    /// and AXe says what is wrong with it once it is driven.
    public static func unlisted(udid: String) -> SimulatorDevice {
        SimulatorDevice(udid: udid, name: udid, runtime: "", state: "Unknown", isAvailable: true, kind: .physical)
    }

    /// What a physical device says to a command or request only a simulator
    /// answers.
    public static func unsupported(_ what: String, device: String) -> SimToolError {
        SimToolError("\(what) works on a simulator only: \(device) is a physical device. On a physical device SimTool streams the screen and sends touches, typing, keys and the Home, Lock and Siri buttons through AXe, and reads the accessibility tree and screenshots.")
    }

    // MARK: - the screen

    /// The device's screen as `devicectl device info displays` reports it.
    public static func display(udid: String) async throws -> PhysicalDisplay {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-displays-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["devicectl", "device", "info", "displays", "--device", udid, "--timeout", "20", "--json-output", file.path],
            timeoutSeconds: 30
        )
        guard let data = try? Data(contentsOf: file), !data.isEmpty else {
            let said = (output.stderrString.isEmpty ? output.stdoutString : output.stderrString).trimmingCharacters(in: .whitespacesAndNewlines)
            throw SimToolError("Could not read the screen of \(udid) from devicectl" + (said.isEmpty ? "" : ": \(said)") + ". Is it connected and unlocked? `simtool axe doctor --udid \(udid)` checks it.")
        }
        return try PhysicalDisplay(devicectlJSON: data)
    }

    /// The screen in points, as AXe's `-x`/`-y` take them, kept three seconds so a
    /// gesture's several reads cost one `devicectl`.
    public static func screenSize(udid: String) async throws -> SimulatorScreenSize {
        if let cached = screenCache.fresh(udid) { return cached.points }
        let display = try await display(udid: udid)
        screenCache.store(display, for: udid)
        return display.points
    }

    /// Remembers a screen read elsewhere — the stream's own monitor.
    public static func noteDisplay(_ display: PhysicalDisplay, udid: String) {
        screenCache.store(display, for: udid)
    }

    private static let screenCache = DisplayCache()

    private final class DisplayCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (display: PhysicalDisplay, at: Date)] = [:]

        func fresh(_ udid: String, maxAge: TimeInterval = 3) -> PhysicalDisplay? {
            lock.withLock {
                guard let entry = entries[udid], Date().timeIntervalSince(entry.at) < maxAge else { return nil }
                return entry.display
            }
        }

        func store(_ display: PhysicalDisplay, for udid: String) {
            lock.withLock { entries[udid] = (display, Date()) }
        }
    }
}

/// A device's primary screen: its panel in pixels, how the panel is mounted
/// and how the interface is turned on it now.
///
/// The interface rotation is `(currentOrientation + nativeOrientation) mod
/// 360`; a frame of the panel as it scans out — native H.264 — shows the
/// interface upright once turned `currentOrientation` degrees clockwise.
public struct PhysicalDisplay: Equatable, Sendable {
    /// The panel's own size in pixels.
    public var nativeWidth: Int
    public var nativeHeight: Int
    public var scale: Double
    /// Degrees, from `rot0`…`rot270`.
    public var nativeOrientation: Int
    public var currentOrientation: Int

    public init(nativeWidth: Int, nativeHeight: Int, scale: Double, nativeOrientation: Int = 0, currentOrientation: Int = 0) {
        self.nativeWidth = nativeWidth
        self.nativeHeight = nativeHeight
        self.scale = scale > 0 ? scale : 1
        self.nativeOrientation = nativeOrientation
        self.currentOrientation = currentOrientation
    }

    /// Reads the JSON `devicectl device info displays --json-output` writes.
    public init(devicectlJSON data: Data) throws {
        let value = try JSON.decoder.decode(JSONValue.self, from: data)
        let result = value.objectValue?["result"]?.objectValue ?? value.objectValue
        let displays = (result?["displays"]?.arrayValue ?? []).compactMap(\.objectValue)
        guard let display = displays.first(where: { $0["primary"]?.boolValue == true }) ?? displays.first,
              let size = display["nativeSize"]?.arrayValue?.compactMap(\.doubleValue), size.count == 2, size[0] > 0, size[1] > 0 else {
            throw SimToolError("devicectl reported no screen for the device")
        }
        self.init(
            nativeWidth: Int(size[0].rounded()),
            nativeHeight: Int(size[1].rounded()),
            scale: display["pointScale"]?.doubleValue ?? 1,
            nativeOrientation: Self.degrees(display["nativeOrientation"]?.stringValue),
            currentOrientation: Self.degrees(display["currentOrientation"]?.stringValue)
        )
    }

    static func degrees(_ value: String?) -> Int {
        guard let value, value.hasPrefix("rot"), let degrees = Int(value.dropFirst(3)) else { return 0 }
        return ((degrees % 360) + 360) % 360
    }

    /// How the interface is turned from the device held upright: 0, 90, 180, 270.
    public var interfaceRotation: Int { (currentOrientation + nativeOrientation) % 360 }

    /// Clockwise degrees that turn a frame of the panel upright for the interface.
    public var frameRotation: Int { currentOrientation }

    public var isLandscape: Bool { interfaceRotation % 180 == 90 }

    /// The screen in points in the interface's orientation: the space AXe's
    /// coordinates and the accessibility tree's frames are in.
    public var points: SimulatorScreenSize {
        let swapsPanel = nativeOrientation % 180 == 90
        let portraitWidth = Double(swapsPanel ? nativeHeight : nativeWidth) / scale
        let portraitHeight = Double(swapsPanel ? nativeWidth : nativeHeight) / scale
        return isLandscape
            ? SimulatorScreenSize(width: portraitHeight, height: portraitWidth, scale: scale)
            : SimulatorScreenSize(width: portraitWidth, height: portraitHeight, scale: scale)
    }
}
