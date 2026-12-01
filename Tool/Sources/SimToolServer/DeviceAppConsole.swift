import Foundation
import SimToolCore

/// The app SimTool launched on a physical device, with its console:
/// `devicectl device process launch --console` runs while the app does and
/// hands its stdout and stderr on, line by line — what `simctl launch
/// --console-pty` is on a simulator. A device's unified log (OSLog) does not
/// come this way: only what the app prints.
///
/// One app at a time: a new launch ends the last one (`--terminate-existing`)
/// and its console with it.
final class DeviceAppConsole: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var bundleId: String?
    private var generation = 0

    /// The app launched last, while its console runs.
    var running: String? {
        lock.withLock { process?.isRunning == true ? bundleId : nil }
    }

    /// Launches `bundleId` and returns once devicectl says it runs — or
    /// failed. `line` hears each line the app prints.
    func launch(
        bundleId: String,
        deviceUDID: String,
        arguments: [String],
        environment: [String: String],
        url: String? = nil,
        line: @escaping @Sendable (String) -> Void
    ) async throws {
        stop()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = PhysicalDeviceApps.launchArguments(
            bundleId: bundleId,
            deviceUDID: deviceUDID,
            arguments: arguments,
            environment: environment,
            url: url,
            console: true
        )
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        let launched = LaunchSignal()
        let said = LineBuffer()
        let errorLines = LineBuffer()
        let myGeneration = lock.withLock { () -> Int in
            generation += 1
            return generation
        }
        // devicectl's own lines before the app runs, then the app's.
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            for text in said.lines(data) {
                if Self.saysLaunched(text) { launched.fire(nil) } else if Self.isDevicectlsOwn(text) { continue } else if launched.isLaunched { line(text) } else { said.keep(text) }
            }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            for text in errorLines.lines(data) {
                if launched.isLaunched { line(text) } else { said.keep(text) }
            }
        }
        process.terminationHandler = { [weak self] ended in
            let failure = launched.isLaunched ? nil : PhysicalDeviceApps.launchFailure(bundleId: bundleId, said: said.kept.suffix(4).joined(separator: " "))
            launched.fire(failure.map { SimToolError($0) } ?? (launched.isLaunched ? nil : SimToolError("devicectl ended (\(ended.terminationStatus)) before \(bundleId) ran")))
            self?.lock.withLock {
                if self?.generation == myGeneration { self?.process = nil }
            }
        }
        try process.run()
        lock.withLock {
            self.process = process
            self.bundleId = bundleId
        }
        // A launch devicectl does not report within a minute is taken as done:
        // the app may print nothing at all.
        Task {
            try? await Task.sleep(for: .seconds(60))
            launched.fire(nil)
        }
        if let failure = await launched.wait() { throw failure }
    }

    /// devicectl's line once the app runs: `Launched application with
    /// com.example.app bundle identifier.` or `… pid 1234`.
    static func saysLaunched(_ text: String) -> Bool {
        text.lowercased().contains("launched application")
    }

    /// devicectl's own lines once the app runs: not the app's.
    static func isDevicectlsOwn(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("waiting for the application to terminate") || lower.hasPrefix("press ctrl-c")
    }

    /// Ends the console; the app ends with it.
    func stop() {
        let running = lock.withLock { () -> Process? in
            defer { process = nil; bundleId = nil }
            return process
        }
        guard let running, running.isRunning else { return }
        running.interrupt()
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if running.isRunning { running.terminate() } }
    }

    /// Fires once: nil when the app runs, the failure when it did not.
    private final class LaunchSignal: @unchecked Sendable {
        private enum State { case pending, launched, failed(SimToolError) }
        private let lock = NSLock()
        private var state = State.pending
        private var waiters: [CheckedContinuation<SimToolError?, Never>] = []

        var isLaunched: Bool {
            lock.withLock { if case .launched = state { return true } else { return false } }
        }

        func fire(_ failure: SimToolError?) {
            let waiting = lock.withLock { () -> [CheckedContinuation<SimToolError?, Never>] in
                guard case .pending = state else { return [] }
                state = failure.map { .failed($0) } ?? .launched
                defer { waiters.removeAll() }
                return waiters
            }
            for waiter in waiting { waiter.resume(returning: failure) }
        }

        func wait() async -> SimToolError? {
            await withCheckedContinuation { continuation in
                let known = lock.withLock { () -> SimToolError?? in
                    switch state {
                    case .pending:
                        waiters.append(continuation)
                        return nil
                    case .launched: return .some(nil)
                    case let .failed(error): return .some(error)
                    }
                }
                if let known { continuation.resume(returning: known) }
            }
        }
    }

    /// Whole lines out of the pipe's chunks, and what devicectl said before
    /// the app ran.
    private final class LineBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var partial = Data()
        private var said: [String] = []

        var kept: [String] { lock.withLock { said } }

        func lines(_ data: Data) -> [String] {
            lock.withLock {
                partial.append(data)
                var out: [String] = []
                while let newline = partial.firstIndex(of: 0x0A) {
                    let chunk = partial[partial.startIndex..<newline]
                    partial = Data(partial[partial.index(after: newline)...])
                    let text = String(decoding: chunk, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                    if !text.isEmpty { out.append(text) }
                }
                return out
            }
        }

        func keep(_ text: String) {
            lock.withLock { if said.count < 40 { said.append(text) } }
        }
    }
}

/// A line of an app's console. With `OS_ACTIVITY_DT_MODE` the unified log is
/// mirrored there, as Xcode shows it: `2026-12-01 12:47:21.800274-0300 My
/// App[40270:22174948] [category] message` — NSLog the same, without the
/// category. Read into a log entry: a line with a category is the app's OSLog,
/// any other its stdout.
enum DeviceConsoleLine {
    private static let pattern = try! NSRegularExpression(
        pattern: #"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+[+-]\d{4}) (.+?)\[(\d+):[0-9a-fx]+\] (?:\[([^\]]+)\] )?(.*)$"#
    )

    private static let input: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        return formatter
    }()

    private static let output: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// The entry `text` makes; `received` stamps a line without a time of its own.
    static func draft(_ text: String, app: String, received: Date = Date()) -> LogEntryDraft {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = pattern.firstMatch(in: text, range: range) else {
            return LogEntryDraft(timestamp: output.string(from: received), source: .stdout, message: text, process: app)
        }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
        let time = group(1).flatMap { input.date(from: $0) } ?? received
        let category = group(4)
        return LogEntryDraft(
            timestamp: output.string(from: time),
            source: category == nil ? .stdout : .oslog,
            message: group(5) ?? text,
            level: category == nil ? nil : "Default",
            category: category,
            process: group(2) ?? app,
            pid: group(3).flatMap { Int($0) }
        )
    }
}

