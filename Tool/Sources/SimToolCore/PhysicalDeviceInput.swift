import Foundation

/// Input on a physical iPhone or iPad, through AXe — which reaches its
/// touchscreen, keyboard and buttons over CoreDevice the way Xcode does.
///
/// A device takes a whole gesture as one AXe command, not a finger streamed
/// as it moves: a stroke SimTool worked out becomes a tap, a long press, a
/// swipe that lifts in motion, or a drag that rests at both ends; the
/// viewer's finger is replayed as drawn once it lifts (`liveGesture`).
/// Coordinates are screen points in the current orientation, the space of
/// the accessibility tree — as on a simulator.
public enum PhysicalDeviceInput {
    /// The AXe arguments that play `stroke` (without `--udid`).
    public static func arguments(for stroke: TouchStroke) -> [String] {
        let start = stroke.from, end = stroke.to
        if stroke.isStationary {
            var args = ["tap", "-x", number(start.x), "-y", number(start.y)]
            // AXe's own tap is a press of a few hundredths: a longer one is a long press.
            if stroke.press >= 0.3 { args += ["--hold", seconds(stroke.press)] }
            return args
        }
        let move = seconds(max(0.05, start.distance(to: end) / stroke.velocity))
        let points = ["--start-x", number(start.x), "--start-y", number(start.y), "--end-x", number(end.x), "--end-y", number(end.y)]
        if stroke.press >= 0.3 {
            // Pressed until the item lifts, then carried: a drag.
            return ["drag"] + points + ["--hold", seconds(stroke.press), "--duration", move]
        }
        if stroke.hold > 0 {
            // Slowed to a rest before lifting, so the content stays where the
            // finger left it: AXe's drag rests at both ends.
            return ["drag"] + points + ["--hold", "0.05", "--duration", move]
        }
        // Lifted in motion: the content keeps going.
        return ["swipe"] + points + ["--duration", move]
    }

    /// Plays a stroke worked out beforehand.
    public static func play(_ stroke: TouchStroke, deviceUDID: String) async throws {
        try await send(arguments(for: stroke), deviceUDID: deviceUDID)
    }

    /// A finger the viewer moved, replayed once it lifted: where it went and
    /// when, from its first sample. A finger that barely moved is a tap — a
    /// long press when it stayed down; one that rested before it moved is a
    /// drag; any other path is drawn through its points in the time it took.
    public static func liveGesture(_ samples: [(point: TouchPoint, time: Double)], screen: SimulatorScreenSize) -> [String]? {
        guard let first = samples.first, let last = samples.last else { return nil }
        let slop = 8.0
        let total = max(0, last.time - first.time)
        let travelled = samples.map { $0.point.distance(to: first.point) }.max() ?? 0
        if travelled < slop {
            return arguments(for: .tap(at: first.point, press: total >= 0.45 ? total : 0))
        }
        // How long the finger rested before it set off: up to its last sample still at the start.
        let setOff = samples.firstIndex { $0.point.distance(to: first.point) >= slop } ?? samples.count - 1
        let rest = samples[max(0, setOff - 1)].time - first.time
        if rest >= 0.45 {
            return arguments(for: .drag(
                from: first.point,
                to: last.point,
                press: rest,
                velocity: max(1, last.point.distance(to: first.point)) / max(0.05, total - rest),
                hold: 0.05
            ))
        }
        // Every point on the screen, and at most 200 of them: AXe takes up to a thousand.
        let inset = { (value: Double, limit: Double) in min(max(value, 0.5), max(0.5, limit - 0.5)) }
        var points = samples.map { TouchPoint(x: inset($0.point.x, screen.width), y: inset($0.point.y, screen.height)) }
        if points.count > 200 {
            let stride = Double(points.count - 1) / 199
            points = (0..<200).map { points[Int((Double($0) * stride).rounded())] }
        }
        var deduplicated: [TouchPoint] = []
        for point in points where deduplicated.last.map({ $0.distance(to: point) >= 0.5 }) ?? true {
            deduplicated.append(point)
        }
        if deduplicated.count < 2 { deduplicated.append(points.last!) }
        return ["draw"] + deduplicated.map { "\(number($0.x)),\(number($0.y))" } + ["--duration", String(format: "%.2f", min(30, max(0.05, total)))]
    }

    /// Plays the viewer's finger (`liveGesture`).
    public static func playLive(_ samples: [(point: TouchPoint, time: Double)], deviceUDID: String) async throws {
        let screen = try await PhysicalDevices.screenSize(udid: deviceUDID)
        guard let args = liveGesture(samples, screen: screen) else { return }
        try await send(args, deviceUDID: deviceUDID)
    }

    /// The most a device takes in one `type`.
    static let typeChunkBytes = 256

    /// Types `text` into the focused field with US key positions, in pieces
    /// a device takes, cut between characters.
    public static func typeText(_ text: String, deviceUDID: String) async throws -> ProcessOutput {
        for piece in chunks(text, maxBytes: typeChunkBytes) {
            try await send(["type", "--stdin"], stdin: Data(piece.utf8), deviceUDID: deviceUDID)
        }
        return ProcessOutput(status: 0)
    }

    static func chunks(_ text: String, maxBytes: Int) -> [String] {
        var pieces: [String] = []
        var current = ""
        for character in text {
            if current.utf8.count + String(character).utf8.count > maxBytes, !current.isEmpty {
                pieces.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    /// The buttons a device has for AXe: Home, Lock (the device then stays
    /// locked until a person unlocks it) and Siri.
    public static func button(_ name: String, deviceName: String, deviceUDID: String) async throws -> ProcessOutput {
        switch name.lowercased() {
        case "home", "siri":
            try await send(["button", name.lowercased()], deviceUDID: deviceUDID)
        case "lock":
            try await send(["button", "lock", "--allow-lock"], deviceUDID: deviceUDID)
        default:
            throw SimToolError("\(deviceName) is a physical device: it takes the home, lock and siri buttons — not \(name).")
        }
        return ProcessOutput(status: 0)
    }

    /// One key press, with the modifiers held for it (HID usages 224…231).
    public static func key(_ usage: UInt32, modifiers: [UInt32] = [], deviceUDID: String) async throws {
        if modifiers.isEmpty {
            try await send(["key", String(usage)], deviceUDID: deviceUDID)
        } else {
            try await send(["key-combo", "--modifiers", modifiers.map(String.init).joined(separator: ","), "--key", String(usage)], deviceUDID: deviceUDID)
        }
    }

    /// Turns the device a quarter at a time to `raw` — an orientation, or
    /// `left` / `right` — and returns where it is. Orientation Lock must be off.
    public static func rotate(to raw: String, deviceUDID: String) async throws -> SimulatorOrientation {
        let now = try await SimulatorOrientation.read(deviceUDID: deviceUDID)
        let target: SimulatorOrientation
        switch raw.lowercased() {
        case "left", "right": target = now.turned(clockwise: raw.lowercased() == "right")
        default:
            guard let named = SimulatorOrientation(parsing: raw) else {
                throw SimToolError("Unknown orientation \(raw): use portrait, landscape-left, landscape-right, upside-down, or left / right to turn a quarter")
            }
            target = named
        }
        let turns = quarterTurns(from: now, to: target)
        guard !turns.isEmpty else { return target }
        let before = try? await PhysicalDevices.display(udid: deviceUDID)
        for turn in turns {
            try await send(["rotate", turn], deviceUDID: deviceUDID, timeoutSeconds: 30)
        }
        // AXe answers once the screen shows what the device reports — which a
        // device that follows its own motion sensors may never change: the
        // turn counts only when the screen turned.
        var last = before
        for attempt in 0..<6 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(400)) }
            guard let screen = try? await PhysicalDevices.display(udid: deviceUDID) else { continue }
            PhysicalDevices.noteDisplay(screen, udid: deviceUDID)
            last = screen
            if turned(from: before, to: screen, toward: target) { return target }
        }
        throw SimToolError(notTurned(target, screen: last))
    }

    /// Whether the screen now shows `target`: landscape for a landscape
    /// orientation, and turned from where it was.
    static func turned(from before: PhysicalDisplay?, to screen: PhysicalDisplay, toward target: SimulatorOrientation) -> Bool {
        let wantsLandscape = target == .landscapeLeft || target == .landscapeRight
        guard screen.isLandscape == wantsLandscape else { return false }
        guard let before else { return true }
        return screen.interfaceRotation != before.interfaceRotation
    }

    static func notTurned(_ target: SimulatorOrientation, screen: PhysicalDisplay?) -> String {
        let shown = screen.map { $0.isLandscape ? "landscape" : ($0.interfaceRotation == 180 ? "upside down" : "portrait") } ?? "as it was"
        return "The device did not turn \(target.title): its screen stays \(shown). iOS on a device follows its own motion sensors, so a turn asked for in software may not hold, and an app that does not support the orientation keeps its own; turn the device by hand. Orientation Lock must be off."
    }

    /// AXe's `rotate left` / `right` steps from one orientation to another.
    static func quarterTurns(from: SimulatorOrientation, to: SimulatorOrientation) -> [String] {
        var left: [String] = []
        var at = from
        while at != to, left.count < 4 {
            at = at.turned(clockwise: false)
            left.append("left")
        }
        return left.count == 3 ? ["right"] : left
    }

    /// The screen as a PNG.
    public static func screenshot(deviceUDID: String) async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-device-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try await send(["screenshot", "--output", file.path], deviceUDID: deviceUDID, timeoutSeconds: 60)
        let data = try Data(contentsOf: file)
        guard !data.isEmpty else { throw SimToolError("AXe wrote an empty screenshot") }
        return data
    }

    /// One AXe command on the device, its typed failure turned into what to do.
    static func send(_ arguments: [String], stdin: Data? = nil, deviceUDID: String, timeoutSeconds: TimeInterval = 60) async throws {
        try await AxeClient.requireSupported(for: "A physical iPhone or iPad")
        do {
            try await AxeClient.runJSON(arguments + ["--udid", deviceUDID], stdin: stdin, timeoutSeconds: timeoutSeconds)
        } catch let failure as AxeFailure {
            throw SimToolError(advice(for: failure, deviceUDID: deviceUDID))
        }
    }

    /// AXe's sentence, and for a device that cannot be reached what to check.
    static func advice(for failure: AxeFailure, deviceUDID: String) -> String {
        switch failure.code {
        case "deviceLocked":
            return failure.message.contains("nlock") ? failure.message : failure.message + " Unlock the device and try again."
        case "deviceNotConnected", "deviceOperationFailed", "notPaired", "developerModeDisabled", "developerDiskImageUnavailable", "xcodeUnavailable", "readFailed", "timeout":
            return failure.message + " `axe doctor --udid \(deviceUDID)` checks pairing, Developer Mode, the connection and the lock."
        default:
            return failure.message
        }
    }

    static func number(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }

    static func seconds(_ value: Double) -> String {
        String(format: "%.2f", min(10, max(0.01, value)))
    }
}
