import Darwin
import Foundation

public struct ProcessOutput: Sendable, Equatable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data

    public init(status: Int32, stdout: Data = Data(), stderr: Data = Data()) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }

    public var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    public var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }
}

/// A process `ProcessRunner` stopped for running past its time limit.
public struct ProcessTimeoutError: Error, LocalizedError, Sendable {
    public var seconds: TimeInterval
    public var command: String

    public init(seconds: TimeInterval, command: String) {
        self.seconds = seconds
        self.command = command
    }

    public var errorDescription: String? {
        "Process timed out after \(seconds) seconds: \(command)"
    }
}

public enum ProcessRunner {
    /// Runs a process to completion and returns its status and output.
    ///
    /// A child gets a process group of its own, so Ctrl-C at the terminal
    /// reaches SimTool alone.
    ///
    /// Cancelling the calling task stops the child as Ctrl-C would — SIGINT to
    /// its process group, SIGKILL for what is left after `cancellationGrace` —
    /// and the run throws `CancellationError` once it and its pipes are gone.
    /// Without this a cancelled `Task` — an MCP job that was stopped — would
    /// leave simctl or a test's setup command running with nobody waiting for it.
    ///
    /// A child reads no standard input unless given `stdin`: it gets
    /// `/dev/null`, not this process's, which may be a protocol's channel.
    public static func run(
        executable: URL,
        arguments: [String],
        stdin: Data? = nil,
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        timeoutSeconds: TimeInterval? = nil,
        cancellationGrace: TimeInterval = 10
    ) async throws -> ProcessOutput {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        // Tools whose output depends on where they run from — `zip` stores paths
        // relative to the working directory — need it set rather than inherited.
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }

        let stdout = Pipe()
        let stderr = Pipe()
        let stdoutBuffer = ProcessOutputBuffer()
        let stderrBuffer = ProcessOutputBuffer()
        process.standardOutput = stdout
        process.standardError = stderr
        // EOF signals serialize the final flush with in-flight readability-handler invocations.
        let pipeEOF = DispatchGroup()
        pipeEOF.enter()
        pipeEOF.enter()
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                pipeEOF.leave()
            } else {
                stdoutBuffer.append(data)
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                pipeEOF.leave()
            } else {
                stderrBuffer.append(data)
            }
        }

        if let stdin {
            let input = Pipe()
            process.standardInput = input
            try input.fileHandleForWriting.write(contentsOf: stdin)
            try? input.fileHandleForWriting.close()
        } else {
            process.standardInput = FileHandle.nullDevice
        }

        let cancellation = ProcessCancellation(grace: cancellationGrace)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let completion = ProcessCompletion()
                process.terminationHandler = { proc in
                    pipeEOF.wait()
                    completion.resumeOnce {
                        if cancellation.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        continuation.resume(returning: ProcessOutput(
                            status: proc.terminationStatus,
                            stdout: stdoutBuffer.data(),
                            stderr: stderrBuffer.data()
                        ))
                    }
                }

                do {
                    try process.run()
                    cancellation.started(process)
                    if let timeoutSeconds {
                        Task.detached {
                            try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                            completion.resumeOnce {
                                if process.isRunning { process.terminate() }
                                continuation.resume(throwing: ProcessTimeoutError(
                                    seconds: timeoutSeconds,
                                    command: "\(executable.path) \(arguments.joined(separator: " "))"
                                ))
                            }
                        }
                    }
                } catch {
                    // The two pipeEOF.enter()s are deliberately abandoned here: the child
                    // never started, no EOF will arrive, and nothing waits on the group.
                    completion.resumeOnce { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Interrupts `processes` as Ctrl-C at their terminal would — SIGINT to
    /// each one's process group, so what each started stops too — then kills what is left of each group
    /// after `grace`, even when the child itself has already gone.
    static func stop(_ processes: [Process], grace: TimeInterval = 10) {
        let targets = processes.filter(\.isRunning).map { (process: $0, target: signalTarget(for: $0)) }
        guard !targets.isEmpty else { return }
        func alive(_ entry: (process: Process, target: pid_t)) -> Bool {
            entry.process.isRunning || (entry.target < 0 && kill(entry.target, 0) == 0)
        }
        for entry in targets { kill(entry.target, SIGINT) }
        let deadline = Date().addingTimeInterval(grace)
        while targets.contains(where: alive), Date() < deadline {
            usleep(50_000)
        }
        for entry in targets where alive(entry) { kill(entry.target, SIGKILL) }
        let killed = Date().addingTimeInterval(2)
        while targets.contains(where: alive), Date() < killed {
            usleep(20_000)
        }
    }

    /// What `kill` signals to reach a child and what it started: its process
    /// group (`-pgid`) when it leads one, as `Process` children do, else itself.
    static func signalTarget(for process: Process) -> pid_t {
        let pid = process.processIdentifier
        guard pid > 0 else { return 0 }
        return getpgid(pid) == pid ? -pid : pid
    }

    public static func runXcrun(_ arguments: [String]) async throws -> ProcessOutput {
        try await run(executable: URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments)
    }

    public static func runFor(
        executable: URL,
        arguments: [String],
        durationSeconds: TimeInterval,
        environment: [String: String]? = nil
    ) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice

        let stdout = Pipe()
        let stderr = Pipe()
        let stdoutBuffer = ProcessOutputBuffer()
        let stderrBuffer = ProcessOutputBuffer()
        process.standardOutput = stdout
        process.standardError = stderr
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { stdoutBuffer.append(data) }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { stderrBuffer.append(data) }
        }

        // A cancelled caller no longer waits out the duration: the process is
        // stopped now and what it wrote so far is the answer.
        let cancellation = ProcessCancellation(grace: 2)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let completion = ProcessCompletion()
                process.terminationHandler = { proc in
                    stdout.fileHandleForReading.readabilityHandler = nil
                    stderr.fileHandleForReading.readabilityHandler = nil
                    stdoutBuffer.append(stdout.fileHandleForReading.readDataToEndOfFile())
                    stderrBuffer.append(stderr.fileHandleForReading.readDataToEndOfFile())
                    completion.resumeOnce {
                        continuation.resume(returning: ProcessOutput(
                            status: proc.terminationStatus,
                            stdout: stdoutBuffer.data(),
                            stderr: stderrBuffer.data()
                        ))
                    }
                }
                do {
                    try process.run()
                    cancellation.started(process)
                    Task.detached {
                        try? await Task.sleep(for: .milliseconds(Int(durationSeconds * 1000)))
                        if process.isRunning { process.terminate() }
                        try? await Task.sleep(for: .milliseconds(500))
                        if process.isRunning { process.interrupt() }
                        try? await Task.sleep(for: .milliseconds(500))
                        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
                    }
                } catch {
                    completion.resumeOnce { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}

/// What `ProcessRunner.run` does when its task is cancelled: stops the child
/// once it runs — or at once when it is not yet started, which the caller
/// finds out as soon as `started` is told of it.
private final class ProcessCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private let grace: TimeInterval
    private var process: Process?
    private var cancelled = false

    init(grace: TimeInterval) {
        self.grace = grace
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    func started(_ process: Process) {
        let late = lock.withLock { () -> Bool in
            self.process = process
            return cancelled
        }
        if late { stop(process) }
    }

    func cancel() {
        let running = lock.withLock { () -> Process? in
            cancelled = true
            return process
        }
        if let running { stop(running) }
    }

    /// `ProcessRunner.stop` blocks its thread until the group is gone: not
    /// the cooperative pool's, nor the canceller's.
    private func stop(_ process: Process) {
        let grace = grace
        DispatchQueue.global(qos: .utility).async {
            ProcessRunner.stop([process], grace: grace)
        }
    }
}

/// A stream's output, gathered as it arrives.
private final class ProcessOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        storage.append(data)
        lock.unlock()
    }

    func data() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class ProcessCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func resumeOnce(_ work: () -> Void) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        work()
    }
}
