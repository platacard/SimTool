import Foundation
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

/// Calls as in-process jobs: answered inline, left pending at the budget,
/// waited for and cancelled — and what a cancelled job started gone with it.
final class MCPJobTests: XCTestCase {
    /// Where the sleeper's child writes its grandchild's pid.
    private let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("sleeper-\(UUID().uuidString).pid")

    override func tearDown() {
        try? FileManager.default.removeItem(at: pidFile)
        super.tearDown()
    }

    /// A tool that runs `sh -c 'sleep 60 & echo $! > <file>; wait'` — a child
    /// and the grandchild it started, as a test's setup command may.
    private var sleeper: MCPToolDefinition {
        let pidFile = self.pidFile
        return MCPToolDefinition(
            name: "sleeper",
            title: "Sleeper",
            summary: "Sleeps.",
            annotations: .acts,
            run: { _, context in
                context.progress("sleeping")
                _ = try await ProcessRunner.run(
                    executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "sleep 60 & echo $! > \"$1\"; wait", "sh", pidFile.path],
                    cancellationGrace: 0.5
                )
                return .text("woke")
            }
        )
    }

    private var quick: MCPToolDefinition {
        MCPToolDefinition(
            name: "quick",
            title: "Quick",
            summary: "Answers at once.",
            annotations: .reads,
            parameters: [.string("name", "A name.", required: true)],
            run: { arguments, context in
                context.note("a note")
                context.progress("a step")
                return .payload(["hello": try arguments.requiredString("name")], notes: ["its own note"])
            }
        )
    }

    private var failing: MCPToolDefinition {
        MCPToolDefinition(name: "failing", title: "Failing", summary: "Fails.", annotations: .reads, run: { _, _ in throw SimToolError("it failed") })
    }

    private func server(wait: TimeInterval = 0.4) -> SimToolMCPServer {
        SimToolMCPServer(
            definitions: [sleeper, quick, failing],
            explicitConfig: nil,
            directory: FileManager.default.temporaryDirectory,
            waitBudget: wait
        )
    }

    private func gone(_ pid: Int32) async throws -> Bool {
        for _ in 0 ..< 100 {
            if kill(pid, 0) == -1, errno == ESRCH { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func sleeperPID() async throws -> Int32 {
        for _ in 0 ..< 100 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8), text.hasSuffix("\n"),
               let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw XCTSkip("the child did not report its pid")
    }

    func testAShortCallAnswersInline() async throws {
        let lines = Lines()
        let result = await server().call("quick", arguments: ["name": "Ana"], context: MCPCallContext(report: { lines.append($0) }))
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.structured?["hello"], .string("Ana"))
        XCTAssertTrue(result.content.contains(.text("its own note")), "\(result.content)")
        XCTAssertTrue(result.content.contains(.text("a note")), "what the tool said to `note` goes along: \(result.content)")
    }

    func testAToolsErrorsAreAnswersTheModelReads() async throws {
        let server = server()
        let failed = await server.call("failing", arguments: [:], context: MCPCallContext())
        XCTAssertTrue(failed.isError)
        XCTAssertEqual(failed.content, [.text("it failed")])

        let unknown = await server.call("quick", arguments: ["nope": 1], context: MCPCallContext())
        XCTAssertTrue(unknown.isError)
        XCTAssertEqual(unknown.content.first.flatMap { if case .text(let text) = $0 { return text } else { return nil } }?.hasPrefix("quick has no parameter `nope`"), true)

        let missing = await server.call("quick", arguments: [:], context: MCPCallContext())
        XCTAssertEqual(missing.content, [.text("`name` is required.")])

        let none = await server.call("nothing", arguments: [:], context: MCPCallContext())
        XCTAssertEqual(none.content, [.text("No tool named nothing.")])

        // A tool an older SimTool had says why it is gone and what to do.
        for name in ["app_build", "app_test", "app_cache_prune"] {
            let gone = await server.call(name, arguments: ["scheme": "App"], context: MCPCallContext())
            XCTAssertTrue(gone.isError)
            let text = gone.content.first.flatMap { if case .text(let text) = $0 { return text } else { return nil } } ?? ""
            XCTAssertTrue(text.hasPrefix("\(name) is gone") && text.contains("does not build apps"), text)
            XCTAssertFalse(MCPToolRegistry.declared.contains { $0.name == name }, name)
        }
    }

    func testACallPastItsBudgetAnswersWithAJobThatJobWaitFindsAndJobCancelStops() async throws {
        let server = server()
        let pending = await server.call("sleeper", arguments: [:], context: MCPCallContext())
        XCTAssertFalse(pending.isError)
        XCTAssertEqual(pending.structured?["status"], .string("running"))
        let job = try XCTUnwrap(pending.structured?["job"]?.stringValue)
        XCTAssertEqual(pending.structured?["recent"], .array([.string("sleeping")]))
        let pid = try await sleeperPID()

        let still = await server.call("job_wait", arguments: ["job": .string(job), "seconds": 0.2], context: MCPCallContext())
        XCTAssertEqual(still.structured?["status"], .string("running"), "still running after its wait")

        let status = await server.runner.summaries()
        XCTAssertEqual(status.map(\.id), [job])
        XCTAssertEqual(status.first?.running, true)

        let cancelled = await server.call("job_cancel", arguments: ["job": .string(job)], context: MCPCallContext())
        XCTAssertEqual(cancelled.structured?["stopped"], .bool(true))
        var answer = await server.call("job_wait", arguments: ["job": .string(job)], context: MCPCallContext())
        // A wait is capped by the budget; stopping takes a moment longer.
        for _ in 0 ..< 20 where answer.structured?["status"] == .string("running") {
            answer = await server.call("job_wait", arguments: ["job": .string(job)], context: MCPCallContext())
        }
        XCTAssertTrue(answer.isError)
        XCTAssertEqual(answer.content, [.text("Cancelled.")])
        let isGone = try await gone(pid)
        XCTAssertTrue(isGone, "what the job started is gone with it")

        let unknown = await server.call("job_wait", arguments: ["job": "job-99"], context: MCPCallContext())
        XCTAssertTrue(unknown.isError)
    }

    func testAFinishedJobsAnswerComesFromJobWait() async throws {
        let definition = MCPToolDefinition(name: "slowish", title: "Slowish", summary: "Takes a moment.", annotations: .reads, run: { _, _ in
            try await Task.sleep(for: .milliseconds(350))
            return .payload(["done": true])
        })
        let server = SimToolMCPServer(definitions: [definition], explicitConfig: nil, directory: FileManager.default.temporaryDirectory, waitBudget: 0.25)
        let pending = await server.call("slowish", arguments: [:], context: MCPCallContext())
        let job = try XCTUnwrap(pending.structured?["job"]?.stringValue)
        let answer = await server.call("job_wait", arguments: ["job": .string(job), "seconds": 5], context: MCPCallContext())
        XCTAssertEqual(answer.structured?["done"], .bool(true))
    }

    func testCancellingTheRequestStopsTheJobAndWhatItStarted() async throws {
        let server = server(wait: 30)
        let request = Task { await server.call("sleeper", arguments: [:], context: MCPCallContext()) }
        let pid = try await sleeperPID()
        request.cancel()
        let result = await request.value
        XCTAssertTrue(result.isError)
        let isGone = try await gone(pid)
        XCTAssertTrue(isGone, "a cancelled request kills the process group")
    }

    func testTheClientLeavingCancelsEveryJob() async throws {
        let server = server()
        _ = await server.call("sleeper", arguments: [:], context: MCPCallContext())
        let pid = try await sleeperPID()
        let started = Date()
        await server.shutdown(grace: 10)
        XCTAssertLessThan(Date().timeIntervalSince(started), 9, "it waits for the jobs, not for the grace")
        let isGone = try await gone(pid)
        XCTAssertTrue(isGone)
    }

    func testAQuietJobStillSaysItRuns() async throws {
        let runner = MCPJobRunner()
        let job = runner.start(tool: "quiet", project: ProjectContext(directory: FileManager.default.temporaryDirectory), waitBudget: 1) { _ in
            try? await Task.sleep(for: .milliseconds(300))
            return .text("done")
        }
        let lines = Lines()
        let finished = await runner.wait(for: job, upTo: 5) { lines.append($0) }
        XCTAssertTrue(finished)
        XCTAssertEqual(job.result, .text("done"))
        XCTAssertEqual(lines.all, [], "under the heartbeat there is nothing to say")
    }

    func testTheProjectsContextReachesTheTool() async throws {
        let runner = MCPJobRunner(executable: URL(fileURLWithPath: "/bin/echo"))
        let directory = FileManager.default.temporaryDirectory
        let job = runner.start(tool: "ctx", project: ProjectContext(directory: directory), waitBudget: 7) { context in
            .text("\(context.operation.caller) \(context.project.directory.path) \(context.waitBudget) \(context.operation.executable.path)")
        }
        _ = await runner.wait(for: job, upTo: 5) { _ in }
        XCTAssertEqual(job.result, .text("ctx \(directory.path) 7.0 /bin/echo"))
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

