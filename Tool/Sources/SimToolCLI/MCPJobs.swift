import Darwin
import Foundation
import SimToolCore

/// One `simtool` command a tool call started, running as a process of its own
/// — the CLI exactly as a person runs it, with `--json`. Its stdout is the
/// answer; its stderr, line by line, is how it is going.
final class MCPJob: @unchecked Sendable {
    let id: String
    let tool: String
    let arguments: [String]
    let startedAt = Date()

    private let lock = NSLock()
    private let process: Process
    private var output = Data()
    private var errorLines: [String] = []
    private var partialError = Data()
    private var stdoutClosed = false
    private var stderrClosed = false
    private var status: Int32?
    private var exitedAt: Date?
    private var listener: (@Sendable (String) -> Void)?
    /// Set once the answer has been handed to the client.
    var collected = false

    static let keptErrorLines = 400

    init(id: String, tool: String, arguments: [String], process: Process) {
        self.id = id
        self.tool = tool
        self.arguments = arguments
        self.process = process
    }

    var stdout: Data { locked { output } }
    var stderrLines: [String] { locked { errorLines } }
    var exitStatus: Int32? { locked { status } }
    var pid: Int32 { process.processIdentifier }

    /// Exited, and its output read to the end — or the end is two seconds
    /// late: something it started may hold the pipes open.
    var isFinished: Bool {
        locked {
            guard status != nil, let exitedAt else { return false }
            return (stdoutClosed && stderrClosed) || Date().timeIntervalSince(exitedAt) > 2
        }
    }

    var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }

    /// Receives each stderr line from now on; nil stops it.
    func listen(_ handler: (@Sendable (String) -> Void)?) {
        locked { listener = handler }
    }

    /// SIGTERM, which a SimTool command answers by stopping what it started —
    /// a build's xcodebuild included — then SIGKILL if it is still there.
    func terminate() {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.exitStatus == nil else { return }
            kill(pid, SIGKILL)
        }
    }

    func appendOutput(_ data: Data) {
        locked {
            if data.isEmpty { stdoutClosed = true } else { output.append(data) }
        }
    }

    func appendError(_ data: Data) {
        var complete: [String] = []
        let handler: (@Sendable (String) -> Void)? = locked {
            if data.isEmpty {
                stderrClosed = true
                if !partialError.isEmpty { complete.append(String(decoding: partialError, as: UTF8.self)) }
                partialError.removeAll()
            } else {
                partialError.append(data)
                while let newline = partialError.firstIndex(of: UInt8(ascii: "\n")) {
                    complete.append(String(decoding: partialError[partialError.startIndex ..< newline], as: UTF8.self))
                    partialError.removeSubrange(partialError.startIndex ... newline)
                }
            }
            let lines = complete.map(Self.plain).filter { !$0.isEmpty }
            complete = lines
            errorLines.append(contentsOf: lines)
            if errorLines.count > Self.keptErrorLines { errorLines.removeFirst(errorLines.count - Self.keptErrorLines) }
            return listener
        }
        if let handler { complete.forEach(handler) }
    }

    func exited(_ code: Int32) {
        locked {
            status = code
            exitedAt = Date()
        }
    }

    /// A line without the terminal's colours and cursor moves.
    static func plain(_ line: String) -> String {
        line.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// The jobs of one `simtool mcp` session. A call waits for its job up to a
/// budget — under the minute some clients give a tool call — and hands back
/// the job's id when it runs longer, to wait for with `job_wait`; nothing
/// holds a call open for the length of a build.
final class MCPJobRunner: @unchecked Sendable {
    let executable: URL
    private let lock = NSLock()
    private var jobs: [String: MCPJob] = [:]
    private var order: [String] = []
    private var counter = 0

    /// Finished jobs kept for `job_wait` after their answer was handed out.
    static let keptFinishedJobs = 20

    init(executable: URL) {
        self.executable = executable
    }

    /// Starts `simtool <arguments>` in `directory`, with stdin closed: the
    /// server's stdin is the client's channel, and nothing it starts may read it.
    /// An unlisted job — a step of a tool made here — is not one `job_wait`
    /// or `project_status` shows.
    func start(tool: String, arguments: [String], directory: URL?, listed: Bool = true) throws -> MCPJob {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        var environment = ProcessInfo.processInfo.environment
        environment["NO_COLOR"] = "1"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors

        let id = nextID()
        let job = MCPJob(id: id, tool: tool, arguments: arguments, process: process)
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            job.appendOutput(data)
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            job.appendError(data)
        }
        process.terminationHandler = { process in
            job.exited(process.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            throw SimToolError("Could not start \(executable.path): \(error.localizedDescription)")
        }
        guard listed else { return job }
        lock.lock()
        jobs[id] = job
        order.append(id)
        lock.unlock()
        prune()
        return job
    }

    func job(_ id: String) -> MCPJob? {
        lock.lock()
        defer { lock.unlock() }
        return jobs[id]
    }

    var all: [MCPJob] {
        lock.lock()
        defer { lock.unlock() }
        return order.compactMap { jobs[$0] }
    }

    /// Waits until `job` finishes or `seconds` pass, sending its stderr lines
    /// to `report` meanwhile. True when it finished. A cancelled caller stops
    /// waiting at once; the job is the caller's to stop.
    /// A command quiet for this long — a build under `--json` says nothing
    /// until it is done — still reports that it runs.
    static let heartbeat: TimeInterval = 10

    func wait(for job: MCPJob, upTo seconds: TimeInterval, report: @escaping @Sendable (String) -> Void) async -> Bool {
        let lastWord = LastWord()
        job.listen { line in
            lastWord.touch()
            report(line)
        }
        defer { job.listen(nil) }
        let deadline = Date().addingTimeInterval(max(0, seconds))
        while !job.isFinished {
            if Task.isCancelled || Date() >= deadline { return job.isFinished }
            if lastWord.silence >= Self.heartbeat {
                lastWord.touch()
                report("\(job.tool) (\(job.id)) still running, \(Int(job.elapsed)) s")
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    /// Stops every job still running — the client went away.
    func terminateAll() {
        all.filter { !$0.isFinished }.forEach { $0.terminate() }
    }

    private func nextID() -> String {
        lock.lock()
        defer { lock.unlock() }
        counter += 1
        return "job-\(counter)"
    }

    /// Drops the oldest finished, collected jobs beyond what is kept.
    private func prune() {
        lock.lock()
        defer { lock.unlock() }
        let done = order.filter { id in jobs[id].map { $0.collected && $0.isFinished } ?? true }
        for id in done.dropLast(Self.keptFinishedJobs) {
            jobs.removeValue(forKey: id)
            order.removeAll { $0 == id }
        }
    }
}

/// When a waited-for job last said something.
private final class LastWord: @unchecked Sendable {
    private let lock = NSLock()
    private var at = Date()

    func touch() { lock.withLock { at = Date() } }
    var silence: TimeInterval { lock.withLock { Date().timeIntervalSince(at) } }
}
