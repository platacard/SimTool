import Foundation
import SimToolCore

/// Gestures on one device, one after another.
///
/// The helpers behind them are shared by every call in the process: an
/// `input_rotate` closing the HID helper while an `input_swipe` is still
/// moving the finger would cut the swipe short. A call waits its turn on its
/// device; calls on other devices do not wait for it.
public actor DeviceInputQueue {
    public static let shared = DeviceInputQueue()

    private var held: Set<String> = []
    private var waiting: [String: [(id: UUID, resume: CheckedContinuation<Void, Error>)]] = [:]

    public init() {}

    /// Runs `body` once every earlier call on `udid` is done.
    public func run<T: Sendable>(udid: String, _ body: @Sendable () async throws -> T) async throws -> T {
        try await acquire(udid)
        defer { release(udid) }
        try Task.checkCancellation()
        return try await body()
    }

    private func acquire(_ udid: String) async throws {
        guard held.contains(udid) else {
            held.insert(udid)
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiting[udid, default: []].append((id, continuation))
            }
        } onCancel: {
            Task { await self.abandon(udid, id: id) }
        }
    }

    /// A cancelled call stops waiting for its turn.
    private func abandon(_ udid: String, id: UUID) {
        guard let index = waiting[udid]?.firstIndex(where: { $0.id == id }) else { return }
        let entry = waiting[udid]!.remove(at: index)
        if waiting[udid]?.isEmpty == true { waiting[udid] = nil }
        entry.resume.resume(throwing: CancellationError())
    }

    private func release(_ udid: String) {
        if var line = waiting[udid], !line.isEmpty {
            let next = line.removeFirst()
            waiting[udid] = line.isEmpty ? nil : line
            next.resume.resume()
        } else {
            held.remove(udid)
            waiting[udid] = nil
        }
    }
}

/// An input tool's call, read and checked: what the command line's
/// `validate()` and option defaults used to settle.
public struct InputRequest: Sendable, Equatable {
    public enum KeyboardAction: String, Sendable, CaseIterable {
        case show, hide, toggle
    }

    public enum Action: Sendable, Equatable {
        case tap(x: Double?, y: Double?, id: String?, label: String?)
        case longPress(x: Double?, y: Double?, id: String?, label: String?, duration: Double)
        case type(text: String)
        case paste(text: String?, image: String?)
        case swipe(startX: Double, startY: Double, endX: Double, endY: Double, duration: Double?, velocity: Double?, hold: Double?)
        case scroll(direction: TouchDirection, distance: Double?, x: Double?, y: Double?)
        case fling(direction: TouchDirection, velocity: Double, x: Double?, y: Double?)
        case drag(startX: Double, startY: Double, endX: Double, endY: Double, press: Double?, velocity: Double?, hold: Double?)
        case button(name: String)
        case keyboard(KeyboardAction)
        case pose(String?)
        case rotate(String?)
    }

    public static let defaultLongPressDuration = 1.0
    public static let defaultFlingSpeed = "normal"

    public var device: String?
    public var action: Action

    /// Checks `action` as its command did: a swipe takes a duration or a
    /// velocity, not both; a paste takes text or an image; a pose is one
    /// SimTool knows.
    public init(device: String?, action: Action) throws {
        switch action {
        case .swipe(_, _, _, _, let duration, let velocity, _):
            if duration != nil, velocity != nil { throw SimToolError("Pass `duration` or `velocity`, not both.") }
        case .paste(let text, let image):
            if text != nil, image != nil { throw SimToolError("Pass the text to paste or an `image`, not both.") }
            if text == nil, image == nil { throw SimToolError("Pass the `text` to paste, or an `image` file.") }
        case .pose(let pose):
            if let pose { _ = try SimulatorPose(parsing: pose) }
        default:
            break
        }
        self.device = device
        self.action = action
    }

    /// A fling's speed — `slow`, `normal`, `fast` or points per second — in points per second.
    public static func flingVelocity(_ speed: String) throws -> Double {
        guard let velocity = FlingSpeed.parse(speed) else {
            throw SimToolError("`speed` takes slow, normal, fast or a positive number of points per second.")
        }
        return velocity
    }
}

/// What `input_rotate` reads.
public struct OrientationPayload: Codable, Equatable, Sendable {
    public var orientation: String

    public init(orientation: String) {
        self.orientation = orientation
    }
}

public enum InputOperations {
    /// Resolves the device — booting it, or asking a person to allow a
    /// physical one — and plays the request on it.
    public static func perform(
        _ request: InputRequest,
        context: OperationContext,
        queue: DeviceInputQueue = .shared,
        lease: InputHelperLease = .shared
    ) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(request.device, allowsPhysical: allowsPhysical(request.action), context: context)
        return try await perform(request.action, on: device, context: context, queue: queue, lease: lease)
    }

    /// Plays `action` on a device already resolved, in its turn.
    public static func perform(
        _ action: InputRequest.Action,
        on device: SimulatorDevice,
        context: OperationContext,
        queue: DeviceInputQueue = .shared,
        lease: InputHelperLease = .shared
    ) async throws -> any Encodable & Sendable {
        let project = context.project.directory
        let played = try await queue.run(udid: device.udid) {
            try await lease.use {
                let result = try await play(action, on: device, projectDirectory: project)
                // A turned screen leaves the helpers aimed at the old one.
                switch action {
                case .rotate, .pose: await lease.closeNow()
                default: break
                }
                return Played(value: result)
            }
        }
        return played.value
    }

    /// Whether the command reaches a physical device (through AXe).
    static func allowsPhysical(_ action: InputRequest.Action) -> Bool {
        switch action {
        case .paste, .keyboard, .pose: false
        default: true
        }
    }

    /// A payload crossing the queue's `Sendable` boundary.
    private struct Played: Sendable {
        let value: any Encodable & Sendable
    }

    private static func result(_ output: ProcessOutput) -> CommandResultPayload {
        CommandResultPayload(ok: true, stdout: output.stdoutString, stderr: output.stderrString)
    }

    private static func play(_ action: InputRequest.Action, on device: SimulatorDevice, projectDirectory: URL) async throws -> any Encodable & Sendable {
        let reporter = ActivityReporter(device: device)
        let udid = device.udid
        switch action {
        case .tap(let x, let y, let id, let label):
            let input = SimulatorInputPayload(action: "tap", x: x, y: y, id: id, label: label)
            return result(try await reporter.touch(input) {
                .tap(at: try await SimulatorInputClient.touchPoint(deviceUDID: udid, x: x, y: y, id: id, label: label, action: "Tap"))
            } play: { stroke in
                try await SimulatorInputClient.play(stroke, deviceUDID: udid)
            })

        case .longPress(let x, let y, let id, let label, let duration):
            let input = SimulatorInputPayload(action: "long-press", x: x, y: y, id: id, label: label, duration: duration)
            return result(try await reporter.touch(input) {
                let point = try await SimulatorInputClient.touchPoint(deviceUDID: udid, x: x, y: y, id: id, label: label, action: "Long press")
                return .longPress(at: point, duration: max(0.1, duration))
            } play: { stroke in
                // Through longPress: it warns about a press too short to register.
                try await SimulatorInputClient.longPress(deviceUDID: udid, x: stroke.from.x, y: stroke.from.y, duration: duration)
            })

        case .type(let text):
            return result(try await reporter.command(SimulatorInputPayload(action: "type", text: text)) {
                try await SimulatorInputClient.typeText(text, deviceUDID: udid)
            })

        case .paste(let text, let image):
            if let image {
                // Relative to the project, where the agent's files are.
                let file = URL(fileURLWithPath: (image as NSString).expandingTildeInPath, relativeTo: projectDirectory).standardizedFileURL
                let output = try await SimulatorInputClient.pasteImage(at: file, deviceUDID: udid)
                await reporter.done(kind: "paste", title: "Paste an image", detail: file.lastPathComponent)
                return result(output)
            }
            let value = text ?? ""
            return result(try await reporter.command(SimulatorInputPayload(action: "paste", text: value)) {
                try await SimulatorInputClient.paste(value, deviceUDID: udid)
            })

        case .swipe(let startX, let startY, let endX, let endY, let duration, let velocity, let hold):
            let input = SimulatorInputPayload(action: "swipe", startX: startX, startY: startY, endX: endX, endY: endY, duration: duration, velocity: velocity, hold: hold)
            return result(try await reporter.touch(input) {
                SimulatorInputClient.swipeStroke(
                    from: TouchPoint(x: startX, y: startY),
                    to: TouchPoint(x: endX, y: endY),
                    duration: duration,
                    velocity: velocity,
                    hold: hold
                )
            } play: { stroke in
                try await SimulatorInputClient.play(stroke, deviceUDID: udid)
            })

        case .scroll(let direction, let distance, let x, let y):
            let input = SimulatorInputPayload(action: "scroll", x: x, y: y, direction: direction.rawValue, distance: distance)
            return result(try await reporter.touch(input) {
                try await SimulatorInputClient.scrollStroke(deviceUDID: udid, direction: direction, distance: distance, x: x, y: y)
            } play: { stroke in
                try await SimulatorInputClient.play(stroke, deviceUDID: udid)
            })

        case .fling(let direction, let velocity, let x, let y):
            let input = SimulatorInputPayload(action: "fling", x: x, y: y, velocity: velocity, direction: direction.rawValue)
            return result(try await reporter.touch(input) {
                try await SimulatorInputClient.flingStroke(deviceUDID: udid, direction: direction, velocity: velocity, x: x, y: y)
            } play: { stroke in
                try await SimulatorInputClient.play(stroke, deviceUDID: udid)
            })

        case .drag(let startX, let startY, let endX, let endY, let press, let velocity, let hold):
            let input = SimulatorInputPayload(action: "drag", startX: startX, startY: startY, endX: endX, endY: endY, velocity: velocity, hold: hold, press: press)
            return result(try await reporter.touch(input) {
                .drag(
                    from: TouchPoint(x: startX, y: startY),
                    to: TouchPoint(x: endX, y: endY),
                    press: press ?? TouchStroke.dragPress,
                    velocity: velocity ?? TouchStroke.dragVelocity,
                    hold: hold ?? TouchStroke.dragHold
                )
            } play: { stroke in
                try await SimulatorInputClient.play(stroke, deviceUDID: udid)
            })

        case .button(let name):
            return result(try await reporter.command(SimulatorInputPayload(action: "button", name: name)) {
                if device.isPhysical {
                    if name.lowercased() == "app-switcher" { throw PhysicalDevices.unsupported("The app switcher button", device: device.name) }
                    return try await PhysicalDeviceInput.button(name, deviceName: device.name, deviceUDID: udid)
                } else if name.lowercased() == "home" {
                    return try await ProcessRunner.runXcrun(["simctl", "launch", udid, "com.apple.springboard"])
                } else if name.lowercased() == "app-switcher" {
                    return try await SimulatorInputClient.openAppSwitcher(deviceUDID: udid)
                } else {
                    return try await SimulatorInputClient.button(name, deviceUDID: udid)
                }
            })

        case .keyboard(let keyboard):
            let visible: Bool? = switch keyboard {
            case .show: true
            case .hide: false
            case .toggle: nil
            }
            return result(try await reporter.command(SimulatorInputPayload(action: "software-keyboard", visible: visible)) {
                if let visible {
                    try await SimulatorInputClient.setSoftwareKeyboard(visible: visible, deviceUDID: udid)
                } else {
                    try await SimulatorInputClient.toggleSoftwareKeyboard(deviceUDID: udid)
                }
            })

        case .pose(let pose):
            return try await fold(pose, device: device, reporter: reporter)

        case .rotate(let orientation):
            guard let orientation else {
                return OrientationPayload(orientation: try await SimulatorOrientation.read(deviceUDID: udid).rawValue)
            }
            let layout: SimulatorDisplayLayout?
            if let deviceType = device.deviceTypeIdentifier {
                layout = await SimulatorDisplayLayout.load(deviceType: deviceType)
            } else {
                layout = nil
            }
            return result(try await reporter.command(SimulatorInputPayload(action: "rotate", name: orientation)) {
                let reached = try await SimulatorOrientation.rotate(to: orientation, deviceUDID: udid, layout: layout)
                return ProcessOutput(status: 0, stdout: Data(reached.title.utf8))
            })
        }
    }

    /// Folds a Duo to `pose`, or reads how it is folded.
    private static func fold(_ pose: String?, device: SimulatorDevice, reporter: ActivityReporter) async throws -> SimulatorFoldState {
        guard let deviceType = device.deviceTypeIdentifier,
              let layout = await SimulatorDisplayLayout.load(deviceType: deviceType), layout.isFoldable else {
            throw SimToolError("\(device.name) does not fold: only a device with a cover and an inner screen (iPhone Duo) takes a pose")
        }
        let udid = device.udid
        let readback: SimulatorFoldClient.Readback = {
            async let active = try? SimulatorDisplayState.read(deviceUDID: udid, layout: layout).active
            async let fold = SimulatorFoldState.read(deviceUDID: udid, last: "20s")
            return (await active, await fold)
        }
        guard let pose else {
            var fold = await SimulatorFoldState.read(deviceUDID: udid) ?? SimulatorFoldState()
            fold.panel = (try? await SimulatorDisplayState.read(deviceUDID: udid, layout: layout)).flatMap { layout.display(named: $0.active)?.role } ?? fold.panel
            return fold
        }
        let target = try SimulatorPose(parsing: pose)
        let input = SimulatorInputPayload(action: "pose", name: target.name, angle: target.name == nil ? target.hingeDegrees : nil)
        let reached = FoldBox()
        _ = try await reporter.command(input) {
            let from = await SimulatorFoldState.read(deviceUDID: udid)?.hingeDegrees
            let state = try await SimulatorFoldClient.shared.fold(to: target, from: from, layout: layout, deviceUDID: udid, readback: readback)
            reached.state = state
            return ProcessOutput(status: 0, stdout: Data(state.summary.utf8))
        }
        return reached.state
    }

    /// Carries the fold the activity report's closure reached out of it.
    private final class FoldBox: @unchecked Sendable {
        var state = SimulatorFoldState()
    }
}
