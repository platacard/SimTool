import CoreFoundation
import Foundation

/// A person's leave for SimTool to reach a physical iPhone or iPad, asked for
/// in an alert on the Mac's screen before SimTool connects to it.
///
/// A device is a person's own — their phone, with their accounts on it —
/// where a simulator is nobody's: a command typed by a script or an agent
/// must not take it unseen. So `simtool serve` asks every time it starts on a
/// device, and a command that drives one (`simtool input`, `simtool ax`, …)
/// asks unless a server of SimTool's is on that device, or a command was
/// allowed on it in the last ten minutes — a run of taps is one question.
///
/// Nothing is remembered beyond that, and nothing stands in for the answer:
/// with no screen to ask on (SSH, a CI machine), or no answer in two minutes,
/// SimTool does not connect.
///
/// The alert guards against surprise, not against intent: it is SimTool's
/// own check, and a process of the same user can reach the device without
/// SimTool.
public enum PhysicalDeviceConsent {
    /// What the alert answered.
    public enum Answer: Equatable, Sendable {
        case allowed
        case refused
        /// Nobody answered in time.
        case unanswered
        /// There is no screen to ask on.
        case unavailable
    }

    /// What is asked: the device, what wants it, and where that runs.
    public struct Question: Equatable, Sendable {
        public var deviceName: String
        public var udid: String
        /// The command, as typed: `simtool serve`.
        public var command: String
        /// The directory the command runs in — which checkout asks.
        public var directory: String

        public init(deviceName: String, udid: String, command: String, directory: String) {
            self.deviceName = deviceName
            self.udid = udid
            self.command = command
            self.directory = directory
        }

        public var header: String { "Allow SimTool to connect to “\(deviceName)”?" }

        public var message: String {
            "`\(command)` wants to control this device (\(udid)).\n\nStarted in \(directory)."
        }
    }

    /// How long one command's leave covers the commands after it.
    public static let commandWindow: TimeInterval = 600
    /// How long the alert waits for an answer.
    public static let answerTimeout: TimeInterval = 120

    public typealias Asker = @Sendable (Question) async -> Answer

    /// Asks before a server starts on `device`: every time.
    public static func requireForServer(
        _ device: SimulatorDevice,
        command: String = "simtool serve",
        directory: String = FileManager.default.currentDirectoryPath,
        ask: Asker = PhysicalDeviceConsent.alert
    ) async throws {
        guard needsLeave(device) else { return }
        try await require(Question(deviceName: device.name, udid: device.udid, command: command, directory: directory), ask: ask)
    }

    /// Asks before a command drives `device`, unless a server is on it or a
    /// command was allowed in the last ten minutes.
    public static func requireForCommand(
        _ device: SimulatorDevice,
        command: String,
        directory: String = FileManager.default.currentDirectoryPath,
        store: Store = .shared,
        isServed: @Sendable (String) -> Bool = PhysicalDeviceConsent.isServed,
        now: Date = Date(),
        ask: Asker = PhysicalDeviceConsent.alert
    ) async throws {
        guard needsLeave(device) else { return }
        if isServed(device.udid) { return }
        if let allowedAt = store.allowedAt(udid: device.udid), now.timeIntervalSince(allowedAt) < commandWindow, allowedAt <= now { return }
        try await require(Question(deviceName: device.name, udid: device.udid, command: command, directory: directory), ask: ask)
        store.note(udid: device.udid, at: now)
    }

    /// A device of hardware: a simulator driven as a device
    /// (`SIMTOOL_DRIVE_WITH_AXE`) is nobody's to ask about.
    static func needsLeave(_ device: SimulatorDevice) -> Bool {
        device.isPhysical && PhysicalDevices.isHardwareUDID(device.udid)
    }

    static func require(_ question: Question, ask: Asker) async throws {
        switch await ask(question) {
        case .allowed:
            return
        case .refused:
            throw SimToolError("Not allowed: the alert asking to connect SimTool to \(question.deviceName) was answered Don't Allow.")
        case .unanswered:
            throw SimToolError("Not allowed: nobody answered the alert asking to connect SimTool to \(question.deviceName) within \(Int(answerTimeout)) seconds. A physical device needs a person's Allow on this Mac's screen, every time a server starts on it.")
        case .unavailable:
            throw SimToolError("SimTool connects to a physical device only after a person allows it in an alert on this Mac's screen, and there is no screen to ask on here (no graphical session). Run it from a terminal of the logged-in user.")
        }
    }

    /// Whether a running server of SimTool's is on the device.
    public static let isServed: @Sendable (String) -> Bool = { udid in
        let sessions = (try? SessionStore.shared.list()) ?? []
        return sessions.contains { $0.device.udid.caseInsensitiveCompare(udid) == .orderedSame && $0.isServing }
    }

    /// The alert, on the screen of the person logged in: Don't Allow is the
    /// default button, so Return does not let anything in.
    public static let alert: Asker = { question in
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var response: CFOptionFlags = 0
                let status = CFUserNotificationDisplayAlert(
                    answerTimeout,
                    kCFUserNotificationCautionAlertLevel,
                    nil, nil, nil,
                    question.header as CFString,
                    question.message as CFString,
                    "Don’t Allow" as CFString,
                    "Allow" as CFString,
                    nil,
                    &response
                )
                continuation.resume(returning: answer(status: status, response: response))
            }
        }
    }

    /// What `CFUserNotificationDisplayAlert` came back with, as an answer.
    static func answer(status: Int32, response: CFOptionFlags) -> Answer {
        guard status == 0 else { return .unavailable }
        switch response & 0x3 {
        case CFOptionFlags(kCFUserNotificationAlternateResponse): return .allowed
        case CFOptionFlags(kCFUserNotificationDefaultResponse): return .refused
        default: return .unanswered
        }
    }

    /// When a command was last allowed on each device: one small file a
    /// device, beside SimTool's sessions.
    public final class Store: @unchecked Sendable {
        public static let shared = Store()

        public let root: URL

        public init(root: URL? = nil) {
            self.root = root ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("simtool", isDirectory: true)
                .appendingPathComponent("device-consent", isDirectory: true)
        }

        private func path(udid: String) -> URL {
            root.appendingPathComponent(udid.uppercased().filter { $0.isHexDigit || $0 == "-" } + ".json")
        }

        public func allowedAt(udid: String) -> Date? {
            guard let data = try? Data(contentsOf: path(udid: udid)),
                  let record = try? JSON.decoder.decode(Record.self, from: data) else { return nil }
            return record.allowedAt
        }

        public func note(udid: String, at date: Date = Date()) {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard let data = try? JSON.data(Record(allowedAt: date)) else { return }
            try? data.write(to: path(udid: udid), options: [.atomic])
        }

        struct Record: Codable {
            var allowedAt: Date
        }
    }
}
