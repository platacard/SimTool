import Foundation
import SimToolCore

/// An element a tool names: by accessibility identifier, label, or text in
/// its label, value or title.
public struct ElementTarget: Equatable, Sendable {
    public var id: String?
    public var label: String?
    public var text: String?

    public init(id: String? = nil, label: String? = nil, text: String? = nil) {
        self.id = id
        self.label = label
        self.text = text
    }

    public var isEmpty: Bool { id == nil && label == nil && text == nil }

    public var description: String {
        [id.map { "id \"\($0)\"" }, label.map { "label \"\($0)\"" }, text.map { "text \"\($0)\"" }].compactMap { $0 }.joined(separator: ", ")
    }

    /// A label matches spaces aside: a formatted number's no-break spaces
    /// read as the spaces the caller typed.
    public func matches(_ node: AccessibilityFlatNode) -> Bool {
        if let id, node.id != id { return false }
        if let label, !AccessibilityText.equals(node.label, label) { return false }
        if let text {
            let fields = [node.label, node.value, node.title].compactMap { $0 }
            if !fields.contains(where: { AccessibilityText.contains($0, text) }) { return false }
        }
        return true
    }

    /// One element on screen: what it says and where it is. The same
    /// text at another place — a title on the screen a tap opened — is
    /// another element.
    public static func key(_ node: AccessibilityFlatNode) -> String {
        let frame = node.frame?.map(String.init).joined(separator: ",") ?? ""
        return [node.id ?? "", node.label ?? "", node.value ?? "", node.type ?? "", frame].joined(separator: "|")
    }
}

/// The labeled nodes on screen, in screen points: what a wait reads again and again.
public typealias ScreenReader = @Sendable () async throws -> [AccessibilityFlatNode]

/// `ax_wait`'s call, checked.
public struct WaitRequest: Sendable, Equatable {
    public var device: String?
    public var target: ElementTarget
    public var gone: Bool
    public var timeout: Double?

    public init(device: String?, target: ElementTarget, gone: Bool = false, timeout: Double? = nil) throws {
        guard !target.isEmpty else { throw SimToolError("Name the element: `id`, `label` or `text`.") }
        self.device = device
        self.target = target
        self.gone = gone
        self.timeout = timeout
    }
}

/// `tap_and_wait`'s call, checked: a tap, and the element it should bring.
public struct TapAndWaitRequest: Sendable, Equatable {
    public var device: String?
    public var x: Double?
    public var y: Double?
    public var id: String?
    public var label: String?
    public var wait: ElementTarget
    public var gone: Bool
    public var timeout: Double?

    public init(device: String?, x: Double?, y: Double?, id: String?, label: String?, wait: ElementTarget, gone: Bool = false, timeout: Double? = nil) throws {
        guard !wait.isEmpty else { throw SimToolError("Name the element to wait for: `waitId`, `waitLabel` or `waitText`.") }
        self.device = device
        self.x = x
        self.y = y
        self.id = id
        self.label = label
        self.wait = wait
        self.gone = gone
        self.timeout = timeout
    }
}

/// What a wait answers with: the element found, or that it went, or what is
/// on screen instead.
public struct WaitPayload: Codable, Equatable, Sendable {
    public var found: Bool?
    public var gone: Bool?
    public var node: AccessibilityFlatNode?
    public var elapsedSeconds: Double?
    public var message: String?
    public var onScreen: [String]?
    /// What the tap of `tap_and_wait` answered.
    public var tap: CommandResultPayload?
}

public struct WaitResult: Sendable, Equatable {
    public var payload: WaitPayload
    /// The element did not come (or go) in time.
    public var isError: Bool
}

public enum AccessibilityOperations {
    // MARK: - Tree and find

    public static func tree(device value: String?, flat: Bool, labeled: Bool, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(value, allowsPhysical: true, context: context)
        let tree = try await read(deviceUDID: device.udid) { try await SimulatorAccessibilityClient.normalizedTree(deviceUDID: $0) }
        return flat ? SimulatorAccessibilityClient.flatten(tree, labeledOnly: labeled) : tree
    }

    public static func find(device value: String?, needle: String, context: OperationContext) async throws -> any Encodable & Sendable {
        let device = try await resolveDeviceToDrive(value, allowsPhysical: true, context: context)
        return try await read(deviceUDID: device.udid) { try await SimulatorAccessibilityClient.findNodes(needle: needle, deviceUDID: $0) }
    }

    /// A read of the screen, in its turn on the device and with the helper
    /// it uses (the screen-space resolver asks it) kept.
    static func read<T: Sendable>(
        deviceUDID: String,
        queue: DeviceInputQueue = .shared,
        lease: InputHelperLease = .shared,
        _ body: @escaping @Sendable (String) async throws -> T
    ) async throws -> T {
        try await queue.run(udid: deviceUDID) {
            try await lease.use { try await body(deviceUDID) }
        }
    }

    /// The reader of one device's labeled nodes.
    static func screenReader(deviceUDID: String) -> ScreenReader {
        {
            try await read(deviceUDID: deviceUDID) { udid in
                let tree = try await SimulatorAccessibilityClient.normalizedTree(deviceUDID: udid)
                return SimulatorAccessibilityClient.flatten(tree, labeledOnly: true).nodes
            }
        }
    }

    // MARK: - Waiting

    public static func wait(_ request: WaitRequest, budget: TimeInterval, context: OperationContext) async throws -> WaitResult {
        let device = try await resolveDeviceToDrive(request.device, allowsPhysical: true, context: context)
        return try await waitFor(request.target, gone: request.gone, timeout: request.timeout, budget: budget, read: screenReader(deviceUDID: device.udid))
    }

    public static func tapAndWait(_ request: TapAndWaitRequest, budget: TimeInterval, context: OperationContext) async throws -> WaitResult {
        let device = try await resolveDeviceToDrive(request.device, allowsPhysical: true, context: context)
        let action = InputRequest.Action.tap(x: request.x, y: request.y, id: request.id, label: request.label)
        return try await tapAndWait(wait: request.wait, gone: request.gone, timeout: request.timeout, budget: budget, read: screenReader(deviceUDID: device.udid)) {
            let played = try await InputOperations.perform(action, on: device, context: context)
            return played as? CommandResultPayload ?? CommandResultPayload(ok: true, stdout: "", stderr: "")
        }
    }

    /// Taps, then waits for what the tap brings. What matched the wait before
    /// the tap is left out: a `waitText` of "Save" already on the screen being
    /// left would otherwise answer at once, before the next screen came.
    public static func tapAndWait(
        wait target: ElementTarget,
        gone: Bool,
        timeout: Double?,
        budget: TimeInterval,
        read: ScreenReader,
        pollInterval: Duration = .milliseconds(300),
        tap: @Sendable () async throws -> CommandResultPayload
    ) async throws -> WaitResult {
        var seenBefore: Set<String> = []
        if !gone {
            seenBefore = Set(try await read().filter(target.matches).map(ElementTarget.key))
        }
        let tapped = try await tap()
        var waited = try await waitFor(target, gone: gone, timeout: timeout, budget: budget, seenBefore: seenBefore, read: read, pollInterval: pollInterval)
        waited.payload.tap = tapped
        return waited
    }

    /// Waits for `target` — or for it to go. A node whose `ElementTarget.key`
    /// is in `seenBefore` does not count: it was there before the action
    /// waited on.
    public static func waitFor(
        _ target: ElementTarget,
        gone: Bool,
        timeout: Double?,
        budget: TimeInterval,
        seenBefore: Set<String> = [],
        read: ScreenReader,
        pollInterval: Duration = .milliseconds(300)
    ) async throws -> WaitResult {
        guard !target.isEmpty else { throw SimToolError("Name the element: `id`, `label` or `text`.") }
        let limit = min(max(timeout ?? 10, 0), budget)
        let started = Date()
        var last: [AccessibilityFlatNode] = []
        repeat {
            last = try await read()
            let elapsed = Double(Int(Date().timeIntervalSince(started) * 10)) / 10
            if gone, !last.contains(where: target.matches) {
                return WaitResult(payload: WaitPayload(gone: true, elapsedSeconds: elapsed), isError: false)
            }
            if !gone, let match = last.first(where: { target.matches($0) && !seenBefore.contains(ElementTarget.key($0)) }) {
                return WaitResult(payload: WaitPayload(found: true, node: match, elapsedSeconds: elapsed), isError: false)
            }
            try await Task.sleep(for: pollInterval)
        } while Date().timeIntervalSince(started) < limit
        let onScreen = last.prefix(60).map { node in
            [("id", node.id), ("label", node.label), ("value", node.value)].compactMap { key, value in value.map { "\(key)=\($0)" } }.joined(separator: " ")
        }
        var message = "\(target.description) is \(gone ? "still on screen" : "not on screen") after \(Int(limit)) s."
        if !gone, last.contains(where: target.matches) {
            message = "Only what was on screen before the tap matches \(target.description) — nothing new appeared in \(Int(limit)) s. The tap may not have changed the screen; to wait for an element that stays, ax_wait."
        }
        let payload = WaitPayload(found: gone ? nil : false, gone: gone ? false : nil, message: message, onScreen: onScreen)
        return WaitResult(payload: payload, isError: true)
    }
}
