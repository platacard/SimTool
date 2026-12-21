import Foundation
import XCTest
@testable import SimToolCore

final class ProcessRunnerTests: XCTestCase {
    func testRunReturnsTheOutput() async throws {
        let output = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'plain\\n'"]
        )
        XCTAssertEqual(output.stdoutString, "plain\n")
    }

    func testATimedOutRunSaysSoByType() async throws {
        do {
            _ = try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                timeoutSeconds: 0.2
            )
            XCTFail("sleep 5 outlived a 0.2 s limit")
        } catch let timeout as ProcessTimeoutError {
            XCTAssertEqual(timeout.seconds, 0.2)
            XCTAssertEqual(timeout.command, "/bin/sleep 5")
            XCTAssertEqual(timeout.localizedDescription, "Process timed out after 0.2 seconds: /bin/sleep 5")
        }
    }

    // A grandchild that traps Ctrl-C outlives its parent's exit: after the
    // grace, what is left of the group is killed.
    func testStoppingKillsWhatIsLeftOfTheGroupOnceItsLeaderHasGone() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/perl"), "perl not available")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "my $p = fork(); if ($p == 0) { $SIG{INT} = 'IGNORE'; sleep 30; exit 0 } $| = 1; print \"$p\\n\"; waitpid($p, 0)"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let child = try XCTUnwrap(Int32(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let started = Date()
        ProcessRunner.stop([process], grace: 0.5)
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(kill(child, 0), -1, "the member that ignored SIGINT is gone too")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }
}
