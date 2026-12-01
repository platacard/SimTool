import Foundation

/// One second of a physical device's work as `axe device-metrics` reads it from the device's Instruments
/// hub (SimTool's AXe, `Vendor/AXe`): the CPU load of the whole device, the GPU's utilization, the frames
/// Core Animation put on the screen, the busiest processes and one app's share with Xcode's energy impact.
/// Every part is optional: a source that did not report in time is left out.
public struct DevicePerformanceSample: Codable, Equatable, Sendable {
    public struct CPU: Codable, Equatable, Sendable {
        /// Percent of one core, summed over the cores: up to `cores` × 100.
        public var load: Double
        public var cores: Int?
    }

    public struct GPU: Codable, Equatable, Sendable {
        public var device: Double?
        public var renderer: Double?
        public var tiler: Double?
    }

    public struct Process: Codable, Equatable, Sendable {
        public var pid: Int
        public var name: String
        /// Percent of one core.
        public var cpu: Double?
        /// Memory footprint, bytes.
        public var memory: Int?
        /// The device's power score for the process, in its own relative units.
        public var power: Double?
    }

    /// Xcode's energy impact of the app, by cause, in the device's relative units.
    public struct Energy: Codable, Equatable, Sendable {
        public var total: Double?
        public var cpu: Double?
        public var gpu: Double?
        public var display: Double?
        public var networking: Double?
        public var location: Double?
        public var overhead: Double?
        public var thermalState: Int?
    }

    public struct App: Codable, Equatable, Sendable {
        public var bundleId: String
        public var pid: Int?
        public var name: String?
        public var cpu: Double?
        public var memory: Int?
        public var power: Double?
        public var energy: Energy?
    }

    /// Numbered by the server as samples come, from 1.
    public var seq: Int
    /// Seconds since 1970, when the device's figures were read.
    public var time: Double
    public var cpu: CPU?
    public var gpu: GPU?
    public var fps: Double?
    public var processes: [Process]?
    public var app: App?

    public init(seq: Int, time: Double, cpu: CPU? = nil, gpu: GPU? = nil, fps: Double? = nil,
                processes: [Process]? = nil, app: App? = nil) {
        self.seq = seq
        self.time = time
        self.cpu = cpu
        self.gpu = gpu
        self.fps = fps
        self.processes = processes
        self.app = app
    }
}

public struct DevicePerformanceMark: Codable, Equatable, Sendable {
    public var id: Int
    public var time: Double
    public var label: String
}

/// A line of `axe device-metrics`.
public enum DeviceMetricsLine: Equatable, Sendable {
    case ready(sources: [String])
    case app(bundleId: String?, pid: Int?)
    case sample(DevicePerformanceSample)
    case error(code: String, message: String)

    public static func parse(_ line: String) -> DeviceMetricsLine? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = object["event"] as? String else { return nil }
        switch event {
        case "ready":
            return .ready(sources: object["sources"] as? [String] ?? [])
        case "app":
            return .app(bundleId: object["bundleId"] as? String, pid: (object["pid"] as? NSNumber)?.intValue)
        case "error":
            return .error(code: object["code"] as? String ?? "failed",
                          message: object["message"] as? String ?? "AXe could not read the device.")
        case "sample":
            var fields = object
            fields["seq"] = 0
            guard let body = try? JSONSerialization.data(withJSONObject: fields),
                  let sample = try? JSONDecoder().decode(DevicePerformanceSample.self, from: body) else { return nil }
            return .sample(sample)
        default:
            return nil
        }
    }
}

/// The samples a server keeps: the last `capacity`, numbered as they come, with the marks a person set
/// among them. A mark older than every sample kept goes with them.
public struct DevicePerformanceLog: Sendable {
    public let capacity: Int
    public private(set) var samples: [DevicePerformanceSample] = []
    public private(set) var marks: [DevicePerformanceMark] = []
    public private(set) var lastSeq = 0
    private var lastMark = 0

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    @discardableResult
    public mutating func append(_ sample: DevicePerformanceSample) -> DevicePerformanceSample {
        lastSeq += 1
        var numbered = sample
        numbered.seq = lastSeq
        samples.append(numbered)
        if samples.count > capacity {
            samples.removeFirst(samples.count - capacity)
            if let oldest = samples.first?.time { marks.removeAll { $0.time < oldest } }
        }
        return numbered
    }

    @discardableResult
    public mutating func mark(_ label: String, at time: Double) -> DevicePerformanceMark {
        lastMark += 1
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let mark = DevicePerformanceMark(id: lastMark, time: time,
                                         label: String((trimmed.isEmpty ? "Mark \(lastMark)" : trimmed).prefix(80)))
        // Set anywhere on the charts, not only now: kept in time order.
        let index = marks.firstIndex { $0.time > time } ?? marks.endIndex
        marks.insert(mark, at: index)
        return mark
    }

    /// Takes the mark away; false when there is none with that id.
    @discardableResult
    public mutating func removeMark(id: Int) -> Bool {
        guard let index = marks.firstIndex(where: { $0.id == id }) else { return false }
        marks.remove(at: index)
        return true
    }

    /// Forgets the samples and marks; numbering goes on, so a client holding older ones sees the gap.
    public mutating func clear() {
        samples.removeAll()
        marks.removeAll()
    }

    /// The samples numbered after `seq`, or all of them.
    public func samples(after seq: Int?) -> [DevicePerformanceSample] {
        guard let seq, seq > 0 else { return samples }
        guard let first = samples.firstIndex(where: { $0.seq > seq }) else { return [] }
        return Array(samples[first...])
    }
}

/// `GET /api/v1/performance`: what the Performance tab charts.
public struct DevicePerformanceSnapshot: Codable, Equatable, Sendable {
    public struct Device: Codable, Equatable, Sendable {
        public var name: String
        /// `wired` or `localNetwork`, as CoreDevice says.
        public var transport: String?
    }

    public struct AppReference: Codable, Equatable, Sendable {
        public var bundleId: String
        public var pid: Int?
    }

    public enum State: String, Codable, Sendable {
        /// Nobody watches: AXe does not run.
        case idle
        case starting
        case running
        /// AXe ended — the device locked, its tunnel went away — and starts again while watched.
        case retrying
        /// It cannot run: a simulator, or an AXe without the command.
        case unavailable
    }

    public var supported: Bool
    public var state: State
    public var message: String?
    public var device: Device
    public var app: AppReference?
    public var sources: [String]
    public var intervalSeconds: Double
    public var capacity: Int
    public var seq: Int
    public var samples: [DevicePerformanceSample]
    public var marks: [DevicePerformanceMark]
    /// Whether the device's picture is paused, so that it does not encode its screen while it is measured.
    public var picturePaused: Bool?
    /// A recording under way (`POST /api/v1/performance/recording`).
    public var recording: DevicePerformanceActiveRecording?
    /// Whether the device is being read: started (`POST /api/v1/performance/sampling`) and not paused.
    /// A recording reads it too, sampling or not.
    public var sampling: Bool?

    /// For a device SimTool does not read this way: a simulator.
    public static func unsupported(deviceName: String, message: String) -> DevicePerformanceSnapshot {
        DevicePerformanceSnapshot(supported: false, state: .unavailable, message: message,
                                  device: Device(name: deviceName, transport: nil), app: nil, sources: [],
                                  intervalSeconds: 1, capacity: 0, seq: 0, samples: [], marks: [])
    }
}

/// The `axe device-metrics` a server keeps for a physical device while a person has it read.
///
/// Reading the device costs it: the hub and sysmond take a few percent of a core. So AXe runs only once
/// sampling is started, until it is paused, and while a recording runs; looking at the samples reads
/// nothing. When AXe ends on its own (the device locked and its Wi-Fi tunnel went away, the cable came
/// out) it is started again shortly, after a pause that grows with each failure in a row.
public final class DevicePerformanceMonitor: @unchecked Sendable {
    public static let capacity = 1_800
    public static let interval = 1.0

    private let udid: String
    private let deviceName: String
    private let transport: String?
    private let locateAxe: @Sendable () async throws -> URL
    private let lock = NSLock()
    private var log = DevicePerformanceLog(capacity: DevicePerformanceMonitor.capacity)
    private var process: Process?
    /// AXe is being found and started: no second one.
    private var launching = false
    private var input: FileHandle?
    private var state = DevicePerformanceSnapshot.State.idle
    private var message: String?
    private var sources: [String] = []
    private var bundleId: String?
    private var pid: Int?
    private var failures = 0
    private var retryAt = Date.distantPast
    private var lastError: String?
    private var idleTimer: DispatchSourceTimer?
    private var stopped = false
    /// A recording under way keeps AXe reading with nobody watching, and keeps its own samples and marks:
    /// longer than the half hour the log holds.
    private var recording: Recording?
    /// Sampling started and not paused: the device is read until then.
    private var sampling = false

    /// What a recording needs from the server: the device and the app as they are when it starts.
    public struct RecordingContext: Sendable {
        public var device: DevicePerformanceRecording.Device
        public var app: String?
        public var picturePaused: Bool

        public init(device: DevicePerformanceRecording.Device, app: String?, picturePaused: Bool) {
            self.device = device
            self.app = app
            self.picturePaused = picturePaused
        }
    }

    private struct Recording {
        var active: DevicePerformanceActiveRecording
        var context: RecordingContext
        var samples: [DevicePerformanceSample] = []
        var marks: [DevicePerformanceMark] = []
    }

    /// Four hours at a sample a second: past that a recording keeps its newest samples.
    public static let recordingCapacity = 14_400

    public init(udid: String, deviceName: String, transport: String?,
                locateAxe: @escaping @Sendable () async throws -> URL = { try await AxeClient.url() }) {
        self.udid = udid
        self.deviceName = deviceName
        self.transport = transport
        self.locateAxe = locateAxe
    }

    /// What has been read, after `seq`, following `app` from now on. Asking reads nothing: sampling does.
    public func snapshot(after seq: Int?, app: String?) -> DevicePerformanceSnapshot {
        lock.withLock { follow(app) }
        return lock.withLock {
            DevicePerformanceSnapshot(supported: true, state: state, message: message,
                device: .init(name: deviceName, transport: transport),
                app: bundleId.map { .init(bundleId: $0, pid: pid) }, sources: sources,
                intervalSeconds: Self.interval, capacity: log.capacity, seq: log.lastSeq,
                samples: log.samples(after: seq), marks: log.marks, recording: recording?.active,
                sampling: sampling)
        }
    }

    /// Starts reading the device — until paused, a recording's end not withstanding, or the server stops —
    /// or pauses it: AXe stops at once unless a recording runs.
    public func setSampling(_ on: Bool) {
        lock.withLock {
            sampling = on
            if on, idleTimer == nil, !stopped { idleTimer = makeIdleTimer() }
        }
        if on { keepReading() } else { stopUnlessWanted() }
    }

    public var isSampling: Bool { lock.withLock { sampling } }

    /// The recording under way, if one is.
    public var activeRecording: DevicePerformanceActiveRecording? { lock.withLock { recording?.active } }

    /// Starts recording what is read from now on; AXe reads until it stops, watched or not.
    public func startRecording(name: String, context: RecordingContext, at time: Date = Date()) throws -> DevicePerformanceActiveRecording {
        let active = try lock.withLock { () -> DevicePerformanceActiveRecording in
            if let recording { throw SimToolError("A performance recording is under way: “\(recording.active.name)”. Stop it first.") }
            guard !stopped else { throw SimToolError("The server let the device go: nothing to record.") }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let active = DevicePerformanceActiveRecording(id: DevicePerformanceRecordingStore.makeID(at: time),
                name: String((trimmed.isEmpty ? "Recording" : trimmed).prefix(80)), startedAt: time.timeIntervalSince1970)
            // Where it starts, on the live charts. The recording leaves it out: its start is its edge, and a
            // mark named after it would split it and match no other recording's stretches.
            log.mark("Recording “\(active.name)” started", at: active.startedAt)
            recording = Recording(active: active, context: context)
            follow(context.app)
            if idleTimer == nil { idleTimer = makeIdleTimer() }
            return active
        }
        keepReading()
        return active
    }

    /// Ends the recording under way and returns it, its samples and marks summed up; nil when none was.
    public func stopRecording(at time: Date = Date()) -> DevicePerformanceRecording? {
        let made = lock.withLock { () -> DevicePerformanceRecording? in
            guard let recording else { return nil }
            self.recording = nil
            log.mark("Recording “\(recording.active.name)” stopped", at: time.timeIntervalSince1970)
            return DevicePerformanceRecording.make(id: recording.active.id, name: recording.active.name,
                start: recording.active.startedAt, end: time.timeIntervalSince1970, device: recording.context.device,
                app: recording.context.app, picturePaused: recording.context.picturePaused, intervalSeconds: Self.interval,
                samples: recording.samples, marks: recording.marks)
        }
        if made != nil { stopUnlessWanted() }
        return made
    }

    /// Called with the lock held: AXe follows `app` from now on.
    private func follow(_ app: String?) {
        guard app != bundleId else { return }
        bundleId = app
        pid = nil
        if let input, state == .running || state == .starting {
            try? input.write(contentsOf: Data(("app" + (app.map { " " + $0 } ?? "") + "\n").utf8))
        }
    }

    /// AXe reads on: started now if it does not run and may.
    private func keepReading() {
        let startNow = lock.withLock { () -> Bool in
            guard !stopped, sampling || recording != nil, process == nil, !launching, state != .unavailable,
                  Date() >= retryAt else { return false }
            state = failures > 0 ? .retrying : .starting
            launching = true
            return true
        }
        if startNow { start() }
    }

    /// AXe stops now unless sampling or a recording wants it.
    private func stopUnlessWanted() {
        let idle = lock.withLock { () -> Process? in
            guard !sampling, recording == nil else { return nil }
            defer { process = nil; input = nil }
            state = .idle
            message = nil
            failures = 0
            retryAt = .distantPast
            return process
        }
        if let idle {
            DebugLog.write("device", "sampling paused: stopped reading the device")
            end(idle)
        }
    }

    /// Whether AXe runs now.
    public var isReading: Bool { lock.withLock { process != nil } }

    /// A mark at `time` (now by default) — a recording under way keeps it when it falls inside it.
    public func addMark(_ label: String, at time: Double? = nil) -> DevicePerformanceMark {
        lock.withLock {
            let mark = log.mark(label, at: time ?? Date().timeIntervalSince1970)
            if let start = recording?.active.startedAt, mark.time >= start {
                recording?.marks.append(mark)
                recording?.marks.sort { $0.time < $1.time }
            }
            return mark
        }
    }

    /// Takes a mark away, from the recording under way too; false when there is none with that id.
    public func removeMark(id: Int) -> Bool {
        lock.withLock {
            recording?.marks.removeAll { $0.id == id }
            return log.removeMark(id: id)
        }
    }

    public func clear() {
        lock.withLock { log.clear() }
    }

    /// Ends AXe for good: the server stops or lets the device go.
    public func stop() {
        let (process, timer) = lock.withLock { () -> (Process?, DispatchSourceTimer?) in
            stopped = true
            defer { self.process = nil; self.input = nil; idleTimer = nil }
            return (self.process, idleTimer)
        }
        timer?.cancel()
        end(process)
    }

    // MARK: - AXe

    private func start() {
        Task {
            guard let axe = try? await self.locateAxe() else {
                self.lock.withLock {
                    self.launching = false
                    self.state = .unavailable
                    self.message = "No AXe was found to read the device with."
                }
                return
            }
            self.launch(axe)
        }
    }

    private func launch(_ axe: URL) {
        let process = Process()
        process.executableURL = axe
        let app = lock.withLock { bundleId }
        process.arguments = ["device-metrics", "--udid", udid, "--interval", String(Self.interval)]
            + (app.map { ["--bundle-id", $0] } ?? [])
        let toAxe = Pipe(), fromAxe = Pipe(), errors = Pipe()
        process.standardInput = toAxe
        process.standardOutput = fromAxe
        process.standardError = errors
        _ = fcntl(toAxe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let lines = LineSplitter()
        fromAxe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            for line in lines.append(data) { self?.received(line) }
        }
        let said = LineSplitter()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            for line in said.append(data) { DebugLog.write("device", "axe device-metrics: \(line)") }
        }
        process.terminationHandler = { [weak self] ended in self?.ended(ended, said: said.text) }
        do {
            try process.run()
        } catch {
            lock.withLock {
                launching = false
                state = .retrying
                message = "AXe did not start: \(error.localizedDescription)"
                failed()
            }
            return
        }
        lock.withLock {
            launching = false
            // Stopped, or paused while it started: nobody wants it any more.
            if stopped || (!sampling && recording == nil) {
                process.terminate()
                if !stopped { state = .idle }
                return
            }
            self.process = process
            self.input = toAxe.fileHandleForWriting
            lastError = nil
            if idleTimer == nil { idleTimer = makeIdleTimer() }
        }
        DebugLog.info("device", "reading \(deviceName)'s performance through its Instruments hub (axe device-metrics)")
    }

    private func received(_ line: String) {
        guard let parsed = DeviceMetricsLine.parse(line) else { return }
        lock.withLock {
            switch parsed {
            case .ready(let sources):
                state = .running
                message = nil
                self.sources = sources
                failures = 0
            case .app(let bundle, let pid):
                if bundle == bundleId { self.pid = pid }
            case .sample(let sample):
                var kept = sample
                if sample.app == nil || sample.app?.bundleId == bundleId {
                    if let samplePid = sample.app?.pid { pid = samplePid }
                } else {
                    kept.app = nil
                }
                let numbered = log.append(kept)
                if recording != nil {
                    recording?.samples.append(numbered)
                    if let count = recording?.samples.count, count > Self.recordingCapacity {
                        recording?.samples.removeFirst(count - Self.recordingCapacity)
                    }
                }
            case .error(let code, let message):
                lastError = code == "deviceSilent"
                    ? "The device stopped answering — locked, or its connection dropped. Reading again shortly."
                    : message
            }
        }
    }

    private func ended(_ process: Process, said: String) {
        let gone = lock.withLock { () -> Bool in
            guard self.process === process || self.process == nil else { return false }
            let wasReady = state == .running
            self.process = nil
            input = nil
            if stopped { return true }
            // An AXe that does not know the command: another release, through SIMTOOL_AXE or PATH.
            if !wasReady, lastError == nil, said.localizedCaseInsensitiveContains("unexpected argument") {
                state = .unavailable
                message = "This AXe has no device-metrics: SimTool's own AXe (2.2.0-simtool.3 or later) reads a device's performance."
                return true
            }
            if !sampling, recording == nil {
                state = .idle
                message = nil
                return true
            }
            state = .retrying
            message = lastError ?? "AXe stopped reading the device (\(process.terminationStatus)). Reading again shortly."
            failed()
            return true
        }
        if gone { DebugLog.write("device", "axe device-metrics ended (\(process.terminationStatus))") }
    }

    /// Called with the lock held: the next start waits 2, 4, 8 … up to 30 seconds.
    private func failed() {
        failures += 1
        retryAt = Date().addingTimeInterval(min(30, pow(2, Double(min(failures, 5)))))
    }

    private func makeIdleTimer() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.keepReading() }
        timer.resume()
        return timer
    }

    /// AXe ends at the end of its input, stopping the hub's sampling; it is terminated if it does not.
    private func end(_ process: Process?) {
        guard let process else { return }
        if let input = (process.standardInput as? Pipe)?.fileHandleForWriting { try? input.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { process.terminate() }
        }
    }

    private final class LineSplitter: @unchecked Sendable {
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
                    if !line.isEmpty {
                        lines.append(line)
                        if all.count < 8_000 { all += line + "\n" }
                    }
                }
                return lines
            }
        }
    }
}

/// `POST /api/v1/performance/marks`: a mark, named or numbered, at a moment of the charts (Unix seconds,
/// the server's clock) or now.
public struct DevicePerformanceMarkRequest: Codable, Sendable {
    public var label: String?
    public var time: Double?

    public init(label: String? = nil, time: Double? = nil) {
        self.label = label
        self.time = time
    }
}

/// `POST /api/v1/performance/picture`: the device's picture off while it is measured, or on again.
public struct DevicePerformancePictureRequest: Codable, Sendable {
    public var paused: Bool

    public init(paused: Bool) {
        self.paused = paused
    }
}
