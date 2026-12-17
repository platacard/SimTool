import Foundation
import SimToolCore
import SimToolOperations

/// One tool call, running as a Swift `Task` of its own. It is not a child of
/// the request that started it, so a call that outlives its wait budget — a
/// test run — goes on, and `job_wait` collects the answer later; cancelling the
/// job cancels the task, and what the task started (`ProcessRunner`'s
/// children) stops with it.
final class MCPJob: @unchecked Sendable {
    let id: String
    let tool: String
    let startedAt = Date()

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var finalResult: MCPCallResult?
    private var progressLines: [String] = []
    private var noteLines: [String] = []
    private var listener: (@Sendable (String) -> Void)?
    private var isListed: Bool
    /// Set once the answer has been handed to the client.
    var collected: Bool {
        get { lock.withLock { wasCollected } }
        set { lock.withLock { wasCollected = newValue } }
    }
    private var wasCollected = false

    static let keptProgressLines = 400
    static let keptNotes = 20

    init(id: String, tool: String, listed: Bool) {
        self.id = id
        self.tool = tool
        self.isListed = listed
    }

    /// Whether `job_wait` and `project_status` show it: a short call is not
    /// until it outruns its wait.
    var listed: Bool {
        get { lock.withLock { isListed } }
        set { lock.withLock { isListed = newValue } }
    }

    var result: MCPCallResult? { lock.withLock { finalResult } }
    var isFinished: Bool { result != nil }
    var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }
    var recentProgress: [String] { lock.withLock { progressLines } }

    /// Starts `body`; its answer is the job's result, with the notes the
    /// body made along the way.
    func launch(_ body: @escaping @Sendable () async -> MCPCallResult) {
        lock.withLock {
            task = Task.detached { [self] in
                let answer = await body()
                let notes = lock.withLock { Array(noteLines.suffix(Self.keptNotes)) }
                lock.withLock {
                    finalResult = answer.appendingNotes(notes)
                    task = nil
                }
            }
        }
    }

    /// Stops the task. What it started stops with it, in its own time.
    func cancel() {
        lock.withLock { task }?.cancel()
    }

    /// Receives each progress line from now on; nil stops it.
    func listen(_ handler: (@Sendable (String) -> Void)?) {
        lock.withLock { listener = handler }
    }

    func progress(_ line: String) {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let handler: (@Sendable (String) -> Void)? = lock.withLock {
            progressLines.append(text)
            if progressLines.count > Self.keptProgressLines { progressLines.removeFirst(progressLines.count - Self.keptProgressLines) }
            return listener
        }
        handler?(text)
    }

    func note(_ line: String) {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lock.withLock { noteLines.append(text) }
        // A note is also news while the call is still being waited for.
        progress(text)
    }
}

/// The jobs of one `simtool mcp` session. A call waits for its job up to a
/// budget — under the minute some clients give a tool call — and hands back
/// the job's id when it runs longer, to wait for with `job_wait`; nothing
/// holds a call open for the length of a test run.
final class MCPJobRunner: @unchecked Sendable {
    let executable: URL
    private let lock = NSLock()
    private var jobs: [String: MCPJob] = [:]
    private var order: [String] = []
    private var counter = 0

    /// Finished jobs kept for `job_wait` after their answer was handed out.
    static let keptFinishedJobs = 20

    /// A tool quiet for this long still reports that it runs: an install of a
    /// large app says nothing until it is done.
    static let heartbeat: TimeInterval = 10

    init(executable: URL = SelfExecutable.url) {
        self.executable = executable
    }

    /// Starts `body` as a job of `tool`. `waitBudget` and the jobs listing go
    /// into the context the body gets.
    func start(
        tool: String,
        listed: Bool = false,
        project: ProjectContext,
        waitBudget: TimeInterval,
        body: @escaping @Sendable (MCPToolContext) async -> MCPCallResult
    ) -> MCPJob {
        let job = MCPJob(id: nextID(), tool: tool, listed: listed)
        let operation = OperationContext(
            project: project,
            caller: tool,
            progress: { [job] in job.progress($0) },
            note: { [job] in job.note($0) },
            executable: executable
        )
        let context = MCPToolContext(operation: operation, waitBudget: waitBudget, jobs: { [weak self] in self?.summaries() ?? [] })
        lock.withLock {
            jobs[job.id] = job
            order.append(job.id)
        }
        job.launch { await body(context) }
        prune()
        return job
    }

    func job(_ id: String) -> MCPJob? {
        lock.withLock { jobs[id] }
    }

    /// The jobs `job_wait` can find: the ones a call outran, in order.
    var all: [MCPJob] {
        lock.withLock { order.compactMap { jobs[$0] }.filter(\.listed) }
    }

    func summaries() -> [MCPJobSummary] {
        all.filter { !$0.collected || !$0.isFinished }.map {
            MCPJobSummary(id: $0.id, tool: $0.tool, running: !$0.isFinished, elapsedSeconds: Int($0.elapsed))
        }
    }

    /// Waits until `job` finishes or `seconds` pass, sending its progress to
    /// `report` meanwhile. True when it finished. A cancelled caller stops
    /// waiting at once; the job is the caller's to stop.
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
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// Cancels every job still running and waits up to `grace` for them to
    /// end — the client went away, or SimTool was told to stop. What they
    /// started leads a process group of its own, so exiting first would
    /// orphan it.
    func cancelAll(grace: TimeInterval) async {
        let running = lock.withLock { order.compactMap { jobs[$0] }.filter { !$0.isFinished } }
        running.forEach { $0.cancel() }
        let deadline = Date().addingTimeInterval(max(0, grace))
        while running.contains(where: { !$0.isFinished }), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func nextID() -> String {
        lock.withLock {
            counter += 1
            return "job-\(counter)"
        }
    }

    /// Drops the oldest finished, collected jobs beyond what is kept.
    private func prune() {
        lock.withLock {
            let done = order.filter { id in jobs[id].map { $0.collected && $0.isFinished } ?? true }
            for id in done.dropLast(Self.keptFinishedJobs) {
                jobs.removeValue(forKey: id)
                order.removeAll { $0 == id }
            }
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
