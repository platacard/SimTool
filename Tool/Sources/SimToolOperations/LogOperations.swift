import Foundation
import SimToolCore

/// What `logs_tail` asks for: the simulator's recent log, and with `captureStdout`
/// the app's stdout as well.
public struct LogTailRequest: Sendable, Equatable {
    public var device: String?
    public var app: String?
    public var lines: Int
    public var seconds: Double
    public var captureStdout: Bool

    /// Empty `app` means every process; stdout needs one, to relaunch.
    public init(device: String? = nil, app: String? = nil, lines: Int = 200, seconds: Double = 2, captureStdout: Bool = false) throws {
        self.device = device.flatMap { $0.isEmpty ? nil : $0 }
        self.app = app.flatMap { $0.isEmpty ? nil : $0 }
        self.lines = lines
        self.seconds = seconds
        self.captureStdout = captureStdout
        if captureStdout && self.app == nil {
            throw SimToolError("`stdout` needs `app` (a bundle id): the app is relaunched to attach its console.")
        }
    }
}

/// What `logs_tail` answers: lines of the system log, or — with stdout —
/// entries stamped with their source.
public enum LogTailAnswer: Encodable, Sendable, Equatable {
    case lines(LogTailPayload)
    case entries(LogCaptureEntriesPayload)

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .lines(let payload): try payload.encode(to: encoder)
        case .entries(let payload): try payload.encode(to: encoder)
        }
    }
}

public enum LogOperations {
    public static func tail(_ request: LogTailRequest, context: OperationContext) async throws -> LogTailAnswer {
        let device = try await resolveDeviceToDrive(request.device, context: context)
        // A capture takes seconds: the simulator is in use all along.
        let heartbeat = SimulatorHold.keepAlive(device.udid)
        defer { heartbeat.cancel() }
        guard request.captureStdout, let app = request.app else {
            let lines = try await SimulatorLogsClient.tail(deviceUDID: device.udid, app: request.app, lines: request.lines, seconds: request.seconds)
            return .lines(LogTailPayload(lines: lines))
        }
        context.note("Capturing OSLog + stdout for \(app); the app is terminated and relaunched to attach its console.")
        let store = LogEntryStore(capacity: max(1, request.lines))
        // The config's `logs.mute` keeps its lines out here as in the viewer.
        let mutes = LogMutes(config: context.project.config?.logMutes ?? [])
        let capture = SimulatorLogCapture(
            options: SimulatorLogCapture.Options(deviceUDID: device.udid, app: app, captureStdout: true, bundleID: app)
        ) { draft in
            guard !mutes.mutes(draft) else { return }
            store.append(draft)
        }
        // The capture's processes must not outlive the call, however it ends.
        defer { capture.stop() }
        try capture.start()
        try await Task.sleep(for: .seconds(max(0.25, request.seconds)))
        capture.stop()
        var payload = store.query(since: nil, limit: request.lines)
        let muted = mutes.mutedCount()
        payload.mutedCount = muted > 0 ? muted : nil
        return .entries(payload)
    }
}
