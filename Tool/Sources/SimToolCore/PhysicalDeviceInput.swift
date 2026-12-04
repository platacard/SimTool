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
    /// drag. Any other path is replayed faster than it was moved, since the
    /// device sees nothing of it until the finger lifts: one lifted in motion
    /// is a swipe from where it went down to where it lifted at the speed it
    /// lifted with, so the content lands where the finger left it and keeps
    /// going as it would; one that came to rest is drawn through its points
    /// at `restingReplaySpeed`, kept still on the spot before it lifts
    /// (`stillTail`), so the content stops where the finger stopped.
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
        // Every point on the screen: AXe refuses a stroke that leaves it.
        let inset = { (value: Double, limit: Double) in min(max(value, 0.5), max(0.5, limit - 0.5)) }
        var points = samples.map { TouchPoint(x: inset($0.point.x, screen.width), y: inset($0.point.y, screen.height)) }
        let lift = liftSpeed(samples)
        if lift >= flingSpeed, let start = points.first, let end = points.last, start.distance(to: end) >= slop {
            // A straight line from down to lift: a scroll follows the finger's
            // displacement, and a fling the speed it lifts with — AXe's swipe
            // keeps one speed and lifts in motion.
            let duration = min(max(0.05, total), max(0.05, start.distance(to: end) / lift))
            return ["swipe", "--start-x", number(start.x), "--start-y", number(start.y),
                    "--end-x", number(end.x), "--end-y", number(end.y), "--duration", seconds(duration)]
        }
        // At most 200 points: AXe takes up to a thousand.
        if points.count > 200 {
            let stride = Double(points.count - 1) / 199
            points = (0..<200).map { points[Int((Double($0) * stride).rounded())] }
        }
        var deduplicated: [TouchPoint] = []
        for point in points where deduplicated.last.map({ $0.distance(to: point) >= 0.5 }) ?? true {
            deduplicated.append(point)
        }
        if deduplicated.count < 2 { deduplicated.append(points.last!) }
        let stroke = deduplicated + stillTail(after: deduplicated, screen: screen)
        // AXe moves along a stroke at one speed, its time spread by length.
        let length = zip(stroke, stroke.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
        return ["draw"] + stroke.map { "\(number($0.x)),\(number($0.y))" } + ["--duration", seconds(max(0.1, length / restingReplaySpeed))]
    }

    /// The end of a stroke that came to rest: the finger kept on the spot for
    /// `stillBeforeLift`, stepping a point across its way and back. A scroll
    /// view keeps the speed of a finger that stopped only as long as AXe's
    /// stroke rests before it lifts (50 ms): measured on an iPhone with iOS
    /// 27.2, a 280-point scroll drawn at 1000 points a second carried on to
    /// 640 points, and the same stroke ending in 64 of these steps or more
    /// stopped at 250 — as one drawn at the finger's own 280 points a second
    /// did not (390).
    static func stillTail(after stroke: [TouchPoint], screen: SimulatorScreenSize) -> [TouchPoint] {
        guard let end = stroke.last else { return [] }
        // Across the way the finger last went; along x for a finger that did not go anywhere.
        let from = stroke.last { $0.distance(to: end) >= 2 } ?? end
        let way = from.distance(to: end)
        var step = way > 0 ? TouchPoint(x: (from.y - end.y) / way, y: (end.x - from.x) / way) : TouchPoint(x: 1, y: 0)
        let aside = { TouchPoint(x: end.x + step.x, y: end.y + step.y) }
        if !(0.5...max(0.5, screen.width - 0.5)).contains(aside().x) || !(0.5...max(0.5, screen.height - 0.5)).contains(aside().y) {
            step = TouchPoint(x: -step.x, y: -step.y)
        }
        let steps = Int((restingReplaySpeed * stillBeforeLift).rounded())
        return (0..<steps).map { $0.isMultiple(of: 2) ? aside() : end }
    }

    /// How long the replayed finger stays on the spot before it lifts.
    static let stillBeforeLift = 0.12

    /// Points a second from which a finger lifting is a fling: below it, the
    /// finger as good as stopped, and iOS's scroll views barely carry on.
    static let flingSpeed = 250.0

    /// Points a second a finger that came to rest is replayed at: a quick
    /// scroll's own speed. Faster, a scroll starts later on its way — at 1000,
    /// 250 of 280 points scrolled (269 at 280 points a second).
    static let restingReplaySpeed = 1000.0

    /// How fast the finger moved as it lifted: from where it was 80 ms before
    /// (between the samples around then), or from where it went down when it
    /// was down for less. A finger that stopped before lifting — no moves in
    /// its last 80 ms — lifted at 0.
    static func liftSpeed(_ samples: [(point: TouchPoint, time: Double)]) -> Double {
        guard let last = samples.last, let first = samples.first else { return 0 }
        let window = 0.08
        let then = last.time - window
        guard then > first.time else {
            let elapsed = last.time - first.time
            return elapsed > 0 ? first.point.distance(to: last.point) / elapsed : 0
        }
        let after = samples.firstIndex { $0.time >= then } ?? samples.count - 1
        let before = samples[max(0, after - 1)], next = samples[after]
        let span = next.time - before.time
        let fraction = span > 0 ? (then - before.time) / span : 1
        let position = TouchPoint(x: before.point.x + (next.point.x - before.point.x) * fraction,
                                  y: before.point.y + (next.point.y - before.point.y) * fraction)
        return position.distance(to: last.point) / window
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
            return failure.message + " The `doctor` tool with `device` \(deviceUDID) checks pairing, Developer Mode, the connection and the lock."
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
