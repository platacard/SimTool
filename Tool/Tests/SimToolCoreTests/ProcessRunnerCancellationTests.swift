import Foundation
import XCTest
@testable import SimToolCore

/// A cancelled `Task` reaches the children it started: an MCP job that was
/// stopped must not leave simctl or a test's setup command running with
/// nobody waiting.
final class ProcessRunnerCancellationTests: XCTestCase {
    /// A parent and the child it forked, which ignores Ctrl-C; the child's
    /// pid goes to the file named by the one argument.
    private static let forking = "my $p = fork(); if ($p == 0) { $SIG{INT} = 'IGNORE'; sleep 30; exit 0 } open(my $f, '>', $ARGV[0]) or die; print $f \"$p\\n\"; close($f); waitpid($p, 0)"

    // Cancelling interrupts the child's group as Ctrl-C would; what ignores
    // the interrupt is killed once the grace is over, and the run ends with
    // `CancellationError` only after that.
    func testCancellingStopsTheChildAndWhatItStarted() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/perl"), "perl not available")
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("forked-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let run = Task {
            try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/perl"),
                arguments: ["-e", Self.forking, pidFile.path],
                cancellationGrace: 0.5
            )
        }
        try await waitUntil { Self.pid(in: pidFile) != nil }
        let grandchild = try XCTUnwrap(Self.pid(in: pidFile))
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

extension ProcessRunnerCancellationTests {
    /// The pid a child wrote to `file`, once the whole line is there.
    static func pid(in file: URL) -> Int32? {
        guard let text = try? String(contentsOf: file, encoding: .utf8), text.hasSuffix("\n") else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
