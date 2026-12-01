import Foundation

/// The viewer's finger on a physical device as it moves: one `axe touch-stream` per device (SimTool's AXe,
/// `Vendor/AXe`), fed a line per touch event, which sends each to the device as it comes — the content
/// follows the finger, where a gesture played once the finger lifted (`PhysicalDeviceInput.liveGesture`)
/// could answer only then. An AXe without the command — another release, through `SIMTOOL_AXE` or PATH —
/// leaves that way in place.
///
/// The stream holds AXe's input lease only while input comes: other AXe commands reach the device
/// between bursts, and `AxeClient` waits out the moments it holds it.
public final class PhysicalTouchStream: @unchecked Sendable {
    private let udid: String
    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var ready = false
    private var unsupported = false
    private var failedStarts = 0
    private var starting: Task<Bool, Never>?
    private var stopped = false

    public init(udid: String) {
        self.udid = udid
    }

    /// Whether the stream runs, started now when it does not; false when this AXe has none, or it would not
    /// start three times in a row.
    public func ensureRunning() async -> Bool {
        let (running, pending, gaveUp) = lock.withLock {
            (ready && process?.isRunning == true, starting, stopped || unsupported || failedStarts >= 3)
        }
        if running { return true }
        if gaveUp { return false }
        if let pending { return await pending.value }
        let task = Task { await self.start() }
        lock.withLock { starting = task }
        let started = await task.value
        lock.withLock { starting = nil }
        return started
    }

    /// Sends one line; false when the stream does not run.
    @discardableResult
    public func send(_ line: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard ready, let input else { return false }
        do {
            try input.write(contentsOf: Data((line + "\n").utf8))
            return true
        } catch {
            ready = false
            return false
        }
    }

    /// Ends the stream: AXe lifts a finger still down and lets the device go.
    public func stop() {
        let (process, input) = lock.withLock { () -> (Process?, FileHandle?) in
            stopped = true
            ready = false
            defer { self.process = nil; self.input = nil }
            return (self.process, self.input)
        }
        try? input?.close()
        guard let process else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { process.terminate() }
        }
    }

    private func start() async -> Bool {
        guard let axe = try? await AxeClient.url() else { return false }
        let process = Process()
        process.executableURL = axe
        process.arguments = ["touch-stream", "--udid", udid]
        let toAxe = Pipe(), fromAxe = Pipe(), errors = Pipe()
        process.standardInput = toAxe
        process.standardOutput = fromAxe
        process.standardError = errors
        // A write after AXe exits fails instead of signalling SimTool.
        _ = fcntl(toAxe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let signal = StartSignal()
        let lines = LineBuffer()
        fromAxe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            for line in lines.append(data) {
                if line.contains("\"ready\"") { signal.fire(true) }
                if line.contains("\"error\"") { DebugLog.error("device", "touch stream: \(line)") }
            }
        }
        let said = LineBuffer()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            for line in said.append(data) { DebugLog.write("device", "axe touch-stream: \(line)") }
        }
        process.terminationHandler = { [weak self] ended in
            signal.fire(false)
            self?.ended(ended)
        }
        do {
            try process.run()
        } catch {
            lock.withLock { failedStarts += 1 }
            return false
        }
        lock.withLock {
            self.process = process
            self.input = toAxe.fileHandleForWriting
        }
        let started = await signal.wait(seconds: 10)
        if started {
            lock.withLock {
                ready = true
                failedStarts = 0
            }
            DebugLog.info("device", "the viewer's finger goes to the device as it moves (axe touch-stream)")
            return true
        }
        // Gone before it was ready: this AXe does not know the command (it needs no device to start).
        let refused = !process.isRunning
        if process.isRunning { process.terminate() }
        if refused, !said.text.isEmpty { DebugLog.write("device", "axe touch-stream: \(said.text)") }
        lock.withLock {
            if refused { unsupported = true } else { failedStarts += 1 }
            self.process = nil
            self.input = nil
        }
        if refused {
            DebugLog.info("device", "this AXe has no touch-stream: the viewer's finger is played once it lifts")
        }
        return false
    }

    private func ended(_ process: Process) {
        lock.withLock {
            guard self.process === process else { return }
            self.process = nil
            self.input = nil
            ready = false
        }
    }

    // MARK: - Lines

    /// A touch line: the points in screen points, one decimal, and the screen edge a finger came from.
    public static func line(_ phase: TouchPhase, _ points: [TouchPoint], edge: String? = nil) -> String {
        var words = [phase.rawValue]
        for point in points { words += [number(point.x), number(point.y)] }
        if let edge { words.append("edge=\(edge)") }
        return words.joined(separator: " ")
    }

    /// A key pressed and released, the modifiers held around it.
    public static func keyLine(usage: UInt32, modifiers: [UInt32]) -> String {
        (["key", String(usage)] + modifiers.map(String.init)).joined(separator: " ")
    }

    /// The viewer's fingers in screen points, kept on the screen.
    public static func points(_ touch: LiveTouchEvent, screen: SimulatorScreenSize) -> [TouchPoint] {
        ([touch.first] + (touch.second.map { [$0] } ?? [])).map {
            TouchPoint(x: min(max($0.x * screen.width, 0), screen.width), y: min(max($0.y * screen.height, 0), screen.height))
        }
    }

    /// The edge a finger going down at `point` comes from, for the system's own gestures — going home from
    /// the bottom, back from the left: within `margin` points of it. A swipe from the top needs none.
    public static func edge(for point: TouchPoint, screen: SimulatorScreenSize, margin: Double = 10) -> String? {
        if point.y >= screen.height - margin { return "bottom" }
        if point.x <= margin { return "left" }
        return nil
    }

    private static func number(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }

    private final class StartSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Bool?
        private var waiter: CheckedContinuation<Bool, Never>?

        func fire(_ value: Bool) {
            let waiter = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                guard result == nil else { return nil }
                result = value
                defer { self.waiter = nil }
                return self.waiter
            }
            waiter?.resume(returning: value)
        }

        func wait(seconds: Double) async -> Bool {
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { self.fire(false) }
            return await withCheckedContinuation { continuation in
                let known = lock.withLock { () -> Bool? in
                    if let result { return result }
                    waiter = continuation
                    return nil
                }
                if let known { continuation.resume(returning: known) }
            }
        }
    }

    private final class LineBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var pending = Data()
        private var all = ""

        var text: String { lock.withLock { all } }

        func append(_ data: Data) -> [String] {
            lock.withLock {
                pending.append(data)
                var lines: [String] = []
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                    pending.removeSubrange(pending.startIndex...newline)
                    if !line.isEmpty { lines.append(line) }
                    all += line + "\n"
                }
                return lines
            }
        }
    }
}
