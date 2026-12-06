import Foundation
import SimToolCore

/// What a server streaming a physical iPhone or iPad answers itself, and what
/// it turns down: everything simctl does for a simulator — apps, logs,
/// settings, the camera, recordings, test runs — has no counterpart on a
/// device driven through AXe.
enum PhysicalDeviceRoutes {
    /// Why `method path` is refused on a physical device, or nil when it is answered.
    static func refusal(method: String, path: String, device: String) -> SimToolError? {
        guard let what = simulatorOnly[method + " " + path] else { return nil }
        return PhysicalDevices.unsupported(what, device: device)
    }

    private static let simulatorOnly: [String: String] = [
        "POST /api/v1/input/paste-image": "Pasting an image",
        "POST /api/v1/photos": "Adding photos",
        "GET /api/v1/device": "Reading the device's settings",
        "POST /api/v1/device": "Changing the device's settings",
        "GET /api/v1/app": "The app card",
        "POST /api/v1/app/reveal": "Showing the app in the Finder",
        "POST /api/v1/camera": "The camera",
        "POST /api/v1/camera/webcam": "The camera",
        "DELETE /api/v1/camera": "The camera",
        "POST /api/v1/logs/capture": "Capturing the device's logs",
        "POST /api/v1/tests/start": "A test session",
        "POST /api/v1/tests/run": "Running a test",
        "POST /api/v1/recording": "Recording the screen",
        "POST /api/v1/network/condition": "Emulating a network condition",
        "DELETE /api/v1/network/condition": "Emulating a network condition",
    ]

    /// Why a physical device has no stream: SimTool does not take its picture.
    static func noPicture(device: String) -> String {
        "\(device) is a physical device: SimTool does not stream its screen — look at the device. `GET /api/v1/screenshot` takes one picture of it."
    }

    /// The `POST /api/v1/input` actions a physical device refuses; the rest
    /// go through AXe.
    static func refusal(action: String, device: String) -> SimToolError? {
        let what: String? = switch action {
        case "pose": "Folding"
        case "shake": "Shake"
        case "paste": "Paste"
        case "software-keyboard": "Showing or hiding the software keyboard"
        case "hardware-keyboard": "Connecting the hardware keyboard"
        default: nil
        }
        return what.map { PhysicalDevices.unsupported($0, device: device) }
    }
}

/// Follows a physical device's screen — its size in points and how its
/// picture is turned — by asking CoreDevice every couple of seconds, and
/// says when it changed.
final class PhysicalDisplayMonitor: @unchecked Sendable {
    static let interval: Duration = .seconds(2)
    /// While the device does not answer: devicectl waits for it each time.
    static let failingInterval: Duration = .seconds(10)

    private let udid: String
    private let onChange: @Sendable (PhysicalDisplay) -> Void
    private let lock = NSLock()
    private var last: PhysicalDisplay?
    private var task: Task<Void, Never>?
    private var failureSaid = false

    init(udid: String, onChange: @escaping @Sendable (PhysicalDisplay) -> Void) {
        self.udid = udid
        self.onChange = onChange
    }

    var current: PhysicalDisplay? { lock.withLock { last } }

    func start() {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                let answered = await self?.refresh() ?? false
                try? await Task.sleep(for: answered ? Self.interval : Self.failingInterval)
            }
        }
        lock.withLock { self.task = task }
    }

    func stop() {
        lock.withLock { task }?.cancel()
    }

    /// Reads the screen now: whether the device answered.
    @discardableResult
    func refresh() async -> Bool {
        do {
            let display = try await PhysicalDevices.display(udid: udid)
            PhysicalDevices.noteDisplay(display, udid: udid)
            let changed = lock.withLock {
                defer { last = display; failureSaid = false }
                return last != display
            }
            if changed { onChange(display) }
            return true
        } catch {
            let say = lock.withLock {
                defer { failureSaid = true }
                return !failureSaid
            }
            if say { DebugLog.error("device", "could not read the screen of the device: \(error.localizedDescription)") }
            return false
        }
    }
}

/// The viewer's finger and keys on a physical device. Through SimTool's AXe
/// the finger goes to the device as it moves — down, each move, up — one
/// fingers or two (`PhysicalTouchStream`). An AXe without that takes a gesture
/// as one command, so the finger is gathered from down to up and replayed as
/// drawn once it lifts (`PhysicalDeviceInput.liveGesture`), one finger only.
/// A key is pressed as it goes down, with the modifiers held then.
actor PhysicalLiveInput {
    private let udid: String
    private let stream: PhysicalTouchStream?
    private let screen: @Sendable () -> SimulatorScreenSize?
    private var samples: [(point: TouchPoint, time: Double)] = []
    private var startedAt: Date?
    private var size: SimulatorScreenSize?
    private var modifiers: [UInt32] = []
    private var twoFingersSaid = false
    /// The fingers this gesture holds down through the stream, as last sent.
    private var streamed: [TouchPoint]?

    /// `screen` is the screen in points as the server last read it; nil asks CoreDevice.
    init(udid: String, stream: PhysicalTouchStream? = nil, screen: @escaping @Sendable () -> SimulatorScreenSize?) {
        self.udid = udid
        self.stream = stream
        self.screen = screen
    }

    func handle(_ event: LiveInputEvent) async {
        switch event {
        case let .touch(touch): await handle(touch)
        case let .key(key): await handle(key)
        }
    }

    private func handle(_ touch: LiveTouchEvent) async {
        if touch.phase == .down {
            streamed = nil
            if let known = screen() {
                size = known
            } else {
                size = try? await PhysicalDevices.screenSize(udid: udid)
            }
            if let stream, let size, await stream.ensureRunning() {
                let points = PhysicalTouchStream.points(touch, screen: size)
                let edge = PhysicalTouchStream.edge(for: points[0], screen: size)
                if stream.send(PhysicalTouchStream.line(.down, points, edge: edge)) {
                    streamed = points
                    return
                }
            }
        } else if let held = streamed {
            await stream(touch, holding: held)
            return
        }
        await replayed(touch)
    }

    /// A move or a lift of the finger the stream holds. A finger that joins or leaves lifts the touch and
    /// puts it down again with the fingers there are now.
    private func stream(_ touch: LiveTouchEvent, holding held: [TouchPoint]) async {
        guard let stream, let size else { return }
        let points = PhysicalTouchStream.points(touch, screen: size)
        var sent = true
        if points.count != held.count {
            sent = stream.send(PhysicalTouchStream.line(.up, held))
            if touch.phase == .move { sent = sent && stream.send(PhysicalTouchStream.line(.down, points)) }
        } else {
            sent = stream.send(PhysicalTouchStream.line(touch.phase, points))
        }
        streamed = touch.phase == .up || !sent ? nil : points
        if !sent { DebugLog.error("device", "the touch stream stopped: the rest of this gesture did not reach the device") }
    }

    /// The finger gathered from down to up and played once it lifts.
    private func replayed(_ touch: LiveTouchEvent) async {
        if touch.second != nil {
            if !twoFingersSaid {
                twoFingersSaid = true
                DebugLog.info("device", "two-finger gestures from the viewer are not replayed on a physical device")
            }
            samples = []
            startedAt = nil
            return
        }
        switch touch.phase {
        case .down:
            startedAt = Date()
            samples = []
            append(touch.first)
        case .move:
            guard startedAt != nil else { return }
            append(touch.first)
        case .up:
            guard startedAt != nil else { return }
            append(touch.first)
            let gesture = samples
            samples = []
            startedAt = nil
            do {
                try await PhysicalDeviceInput.playLive(gesture, deviceUDID: udid)
            } catch {
                DebugLog.error("device", "the gesture did not reach the device: \(error.localizedDescription)")
            }
        }
    }

    private func append(_ ratio: TouchRatio) {
        guard let size, let startedAt else { return }
        samples.append((TouchPoint(x: ratio.x * size.width, y: ratio.y * size.height), Date().timeIntervalSince(startedAt)))
    }

    private func handle(_ key: LiveKeyEvent) async {
        let usage = key.key.usage
        if (224...231).contains(usage) {
            if key.isDown {
                if !modifiers.contains(usage) { modifiers.append(usage) }
            } else {
                modifiers.removeAll { $0 == usage }
            }
            return
        }
        guard key.isDown else { return }
        if streamed == nil, let stream, await stream.ensureRunning(),
           stream.send(PhysicalTouchStream.keyLine(usage: usage, modifiers: modifiers)) {
            return
        }
        do {
            try await PhysicalDeviceInput.key(usage, modifiers: modifiers, deviceUDID: udid)
        } catch {
            DebugLog.error("device", "the key did not reach the device: \(error.localizedDescription)")
        }
    }
}
