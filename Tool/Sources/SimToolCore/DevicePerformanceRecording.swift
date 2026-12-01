import Foundation

/// One figure over a stretch of samples: how many there were and how they spread.
public struct DevicePerformanceStats: Codable, Equatable, Sendable {
    public var count: Int
    public var avg: Double
    public var min: Double
    public var p5: Double
    public var p50: Double
    public var p95: Double
    public var max: Double

    /// Nil for no values. Percentiles are nearest-rank.
    public static func of(_ values: [Double]) -> DevicePerformanceStats? {
        let sorted = values.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return nil }
        func percentile(_ p: Double) -> Double {
            let rank = Int((p / 100 * Double(sorted.count)).rounded(.up))
            return sorted[Swift.min(Swift.max(rank, 1), sorted.count) - 1]
        }
        let round = { (value: Double) in (value * 100).rounded() / 100 }
        return DevicePerformanceStats(count: sorted.count, avg: round(sorted.reduce(0, +) / Double(sorted.count)),
                                      min: round(sorted[0]), p5: round(percentile(5)), p50: round(percentile(50)),
                                      p95: round(percentile(95)), max: round(sorted[sorted.count - 1]))
    }
}

/// What a stretch of samples comes to — the figures a comparison sets side by side.
public struct DevicePerformanceSummary: Codable, Equatable, Sendable {
    /// From the first sample to the last.
    public var seconds: Double
    public var samples: Int
    /// Frames Core Animation put on the screen: higher is better.
    public var fps: DevicePerformanceStats?
    /// The device's GPU utilization, percent.
    public var gpu: DevicePerformanceStats?
    /// The whole device's CPU, percent of all its cores.
    public var cpu: DevicePerformanceStats?
    /// The app's CPU, percent of all the device's cores.
    public var appCPU: DevicePerformanceStats?
    /// The app's energy impact, Xcode's, in the device's relative units.
    public var appEnergy: DevicePerformanceStats?
    public var appMemoryMB: DevicePerformanceStats?

    public static func of(_ samples: [DevicePerformanceSample]) -> DevicePerformanceSummary {
        func share(_ value: Double?, _ cores: Int?) -> Double? {
            guard let value, let cores, cores > 0 else { return nil }
            return value / Double(cores)
        }
        let span = (samples.last?.time ?? 0) - (samples.first?.time ?? 0)
        return DevicePerformanceSummary(
            seconds: (Swift.max(0, span) * 10).rounded() / 10,
            samples: samples.count,
            fps: .of(samples.compactMap(\.fps)),
            gpu: .of(samples.compactMap { $0.gpu?.device }),
            cpu: .of(samples.compactMap { share($0.cpu?.load, $0.cpu?.cores) }),
            appCPU: .of(samples.compactMap { share($0.app?.cpu, $0.cpu?.cores) }),
            appEnergy: .of(samples.compactMap { $0.app?.energy?.total }),
            appMemoryMB: .of(samples.compactMap { $0.app?.memory.map { Double($0) / 1_048_576 } }))
    }
}

/// A stretch of a recording between two marks, named by the mark it starts at.
public struct DevicePerformanceSegment: Codable, Equatable, Sendable {
    public var label: String
    public var start: Double
    public var end: Double
    public var summary: DevicePerformanceSummary
}

/// A snapshot of a physical device's performance, recorded from the Performance tab between Record and
/// Stop and kept in the project (`.simtool/performance/<id>.json`) to be compared with another later:
/// the samples, the marks set during it, and what they come to — as a whole and between each two marks.
public struct DevicePerformanceRecording: Codable, Equatable, Sendable {
    public struct Device: Codable, Equatable, Sendable {
        public var name: String
        public var model: String?
        public var osVersion: String?
        /// `wired` or `localNetwork`: on a cable the device charges, which heats it.
        public var transport: String?

        public init(name: String, model: String? = nil, osVersion: String? = nil, transport: String? = nil) {
            self.name = name
            self.model = model
            self.osVersion = osVersion
            self.transport = transport
        }
    }

    public var id: String
    public var name: String
    public var startedAt: Double
    public var endedAt: Double
    public var device: Device
    /// The app followed, by bundle id.
    public var app: String?
    /// Whether the device's picture was paused as the recording started: it then did not encode its screen.
    public var picturePaused: Bool
    public var intervalSeconds: Double
    public var summary: DevicePerformanceSummary
    public var segments: [DevicePerformanceSegment]
    public var marks: [DevicePerformanceMark]
    /// Left out of a listing.
    public var samples: [DevicePerformanceSample]?

    /// The recording of `samples` and `marks` between `start` and `end`, with its summary and segments.
    public static func make(id: String, name: String, start: Double, end: Double, device: Device, app: String?,
                            picturePaused: Bool, intervalSeconds: Double,
                            samples: [DevicePerformanceSample], marks: [DevicePerformanceMark]) -> DevicePerformanceRecording {
        let kept = samples.filter { $0.time >= start && $0.time <= end }.sorted { $0.time < $1.time }
        let within = marks.filter { $0.time >= start && $0.time <= end }.sorted { $0.time < $1.time }
        return DevicePerformanceRecording(id: id, name: name, startedAt: start, endedAt: end, device: device, app: app,
            picturePaused: picturePaused, intervalSeconds: intervalSeconds, summary: .of(kept),
            segments: segments(of: kept, marks: within, start: start, end: end), marks: within, samples: kept)
    }

    /// Split at each mark: "Start" up to the first, then one per mark. A stretch with no sample in it —
    /// two marks a moment apart — is left out.
    static func segments(of samples: [DevicePerformanceSample], marks: [DevicePerformanceMark],
                         start: Double, end: Double) -> [DevicePerformanceSegment] {
        let bounds = [(label: "Start", time: start)] + marks.map { (label: $0.label, time: $0.time) }
        var segments: [DevicePerformanceSegment] = []
        for (index, bound) in bounds.enumerated() {
            let until = index + 1 < bounds.count ? bounds[index + 1].time : end
            let inside = samples.filter { $0.time >= bound.time && ($0.time < until || (index + 1 == bounds.count && $0.time <= until)) }
            guard !inside.isEmpty else { continue }
            segments.append(DevicePerformanceSegment(label: bound.label, start: bound.time, end: until, summary: .of(inside)))
        }
        return segments
    }

    /// Without its samples: what a list of recordings shows.
    public var listing: DevicePerformanceRecording {
        var copy = self
        copy.samples = nil
        return copy
    }
}

/// The recordings a project keeps: `<.simtool>/performance/<id>.json`, one file each.
public final class DevicePerformanceRecordingStore: @unchecked Sendable {
    public let root: URL
    private let lock = NSLock()

    public init(root: URL) {
        self.root = root
    }

    /// `20261201-175633-k3f9`: when it started, and a few letters so two at once do not collide.
    public static func makeID(at time: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let letters = "abcdefghijkmnpqrstuvwxyz23456789"
        return formatter.string(from: time) + "-" + String((0..<4).map { _ in letters.randomElement()! })
    }

    /// Letters, digits and dashes only: an id names a file in `root` and nothing else.
    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    private func file(_ id: String) throws -> URL {
        guard Self.isValidID(id) else { throw SimToolError("No performance recording is called \(id)") }
        return root.appendingPathComponent(id + ".json")
    }

    public func save(_ recording: DevicePerformanceRecording) throws {
        let url = try file(recording.id)
        try lock.withLock {
            // Inside a project's `.simtool`, which git ignores as a whole: it is made so if it is new.
            try SimToolDirectory.ensureEnclosing(root)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSON.data(recording, pretty: false).write(to: url, options: .atomic)
        }
    }

    public func load(_ id: String) throws -> DevicePerformanceRecording {
        let url = try file(id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SimToolError("No performance recording is called \(id)")
        }
        return try lock.withLock { try JSON.decoder.decode(DevicePerformanceRecording.self, from: Data(contentsOf: url)) }
    }

    /// Newest first, without their samples. A file that does not read is passed over.
    public func list() -> [DevicePerformanceRecording] {
        let files = lock.withLock {
            (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        }
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSON.decoder.decode(DevicePerformanceRecording.self, from: Data(contentsOf: $0)).listing }
            .sorted { $0.startedAt > $1.startedAt }
    }

    public func delete(_ id: String) throws {
        let url = try file(id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SimToolError("No performance recording is called \(id)")
        }
        try lock.withLock { try FileManager.default.removeItem(at: url) }
    }
}

/// `POST /api/v1/performance/recording`: start one, named or not.
public struct DevicePerformanceRecordingRequest: Codable, Sendable {
    public var name: String?

    public init(name: String? = nil) {
        self.name = name
    }
}

/// A recording under way: what `GET /api/v1/performance` says while one runs.
public struct DevicePerformanceActiveRecording: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var startedAt: Double
}

/// `POST /api/v1/performance/sampling`: start reading the device, or pause it.
public struct DevicePerformanceSamplingRequest: Codable, Sendable {
    public var on: Bool

    public init(on: Bool) {
        self.on = on
    }
}
