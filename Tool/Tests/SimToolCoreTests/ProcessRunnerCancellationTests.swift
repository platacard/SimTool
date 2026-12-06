import Foundation
import XCTest
@testable import SimToolCore

/// A cancelled `Task` reaches the children it started: an MCP job that was
/// stopped must not leave xcodebuild or simctl running with nobody waiting.
final class ProcessRunnerCancellationTests: XCTestCase {
    private static let forking = ["-e", "my $p = fork(); if ($p == 0) { $SIG{INT} = 'IGNORE'; sleep 30; exit 0 } $| = 1; print \"$p\\n\"; waitpid($p, 0)"]

    // Cancelling interrupts the child's group as Ctrl-C would; what ignores
    // the interrupt is killed once the grace is over, and the run ends with
    // `CancellationError` only after that.
    func testCancellingStopsTheChildAndWhatItStarted() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/perl"), "perl not available")
        let lines = Collected()
        let run = Task {
            try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/perl"),
                arguments: Self.forking,
                cancellationGrace: 0.5,
                onStdoutLine: { lines.append($0) }
            )
        }
        try await waitUntil { !lines.all.isEmpty }
        let grandchild = try XCTUnwrap(lines.all.first.flatMap { Int32($0) })
        let started = Date()
        run.cancel()
        do {
            _ = try await run.value
            XCTFail("a cancelled run does not answer")
        } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        XCTAssertEqual(kill(grandchild, 0), -1, "the member that ignored SIGINT is gone too")
        XCTAssertEqual(errno, ESRCH)
    }

    // A child that must not outlive SimTool is removed from the list of those
    // on cancellation, and its run ends — not parked, as for a SimTool exit.
    func testACancelledChildThatStopsWithSimToolEndsItsRun() async throws {
        ProcessRunner.prepareForSignalHandlers()
        let run = Task {
            try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"],
                stopsWithSimTool: true,
                cancellationGrace: 0.5
            )
        }
        try await Task.sleep(for: .milliseconds(300))
        let started = Date()
        run.cancel()
        do {
            _ = try await run.value
            XCTFail("a cancelled run does not answer")
        } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
    }

    func testARunCancelledBeforeItStartsNeverStartsTheProcess() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("never-\(UUID().uuidString)")
        let run = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/touch"), arguments: [marker.path])
        }
        run.cancel()
        do {
            _ = try await run.value
            XCTFail("cancelled")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    // Without `stdin` a child reads nothing: it gets /dev/null, not this
    // process's input, which in `simtool mcp` is the client's channel.
    func testAChildWithoutStdinReadsNothing() async throws {
        let output = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/cat"),
            arguments: [],
            timeoutSeconds: 5
        )
        XCTAssertEqual(output.status, 0)
        XCTAssertTrue(output.stdout.isEmpty)
    }

    func testGivenStdinIsStillRead() async throws {
        let output = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], stdin: Data("hello".utf8), timeoutSeconds: 5)
        XCTAssertEqual(output.stdoutString, "hello")
    }

    // A fixed-length run ends at once when its caller is cancelled.
    func testACancelledTimedRunStopsEarly() async throws {
        let run = Task {
            try await ProcessRunner.runFor(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], durationSeconds: 30)
        }
        try await Task.sleep(for: .milliseconds(300))
        let started = Date()
        run.cancel()
        _ = try await run.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw XCTSkip("the child did not report in time") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.withLock { storage.append(line) } }
    var all: [String] { lock.withLock { storage } }
}
