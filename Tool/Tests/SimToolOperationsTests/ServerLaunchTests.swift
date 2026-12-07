import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

/// The detached server is spawned with what its parent must not hand it: no
/// standard input, and no life beyond a cancelled start.
final class ServerLaunchTests: XCTestCase {
    private func fakeServer(_ body: String) throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ServerLaunchTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("simtool")
        try "#!/bin/sh\nhere=$(cd \"$(dirname \"$0\")\" && pwd)\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (script, directory)
    }

    private let parameters = ServeParameters(device: nil, host: "127.0.0.1", port: 3299)
    private var logsBefore: Set<String> = []

    // A spawn leaves its log in the session store, which every SimTool shares.
    override func setUp() {
        logsBefore = Set((try? FileManager.default.contentsOfDirectory(atPath: SessionStore.shared.root.path)) ?? [])
    }

    override func tearDown() {
        let now = (try? FileManager.default.contentsOfDirectory(atPath: SessionStore.shared.root.path)) ?? []
        for name in now where !logsBefore.contains(name) && name.hasSuffix(".log") {
            try? FileManager.default.removeItem(at: SessionStore.shared.root.appendingPathComponent(name))
        }
    }

    func testTheChildReadsFromDevNull() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/perl"), "perl not available")
        let (script, directory) = try fakeServer("""
        /usr/bin/perl -e '@in = stat(STDIN); @null = stat("/dev/null"); print(($in[1] == $null[1] && $in[0] == $null[0]) ? "stdin-is-null\\n" : "stdin-is-other\\n")'
        """)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try await launchDetachedServer(parameters: parameters, app: nil, verbose: false, reclaimPort: false, executable: script)
            XCTFail("the fake server never reports a session")
        } catch {
            let message = (error as? SimToolError)?.message ?? ""
            let path = try XCTUnwrap(message.components(separatedBy: "See ").last)
            defer { try? FileManager.default.removeItem(atPath: path) }
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "stdin-is-null")
        }
    }

    func testACancelledStartTerminatesTheChild() async throws {
        let (script, directory) = try fakeServer("echo $$ > \"$here/pid\"\nexec sleep 30")
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Task {
            try await launchDetachedServer(parameters: parameters, app: nil, verbose: false, reclaimPort: false, executable: script)
        }
        let pidFile = directory.appendingPathComponent("pid")
        var pid: Int32?
        for _ in 0 ..< 100 where pid == nil {
            pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if pid == nil { try await Task.sleep(for: .milliseconds(50)) }
        }
        let child = try XCTUnwrap(pid)
        start.cancel()
        do {
            _ = try await start.value
            XCTFail("cancelled")
        } catch is CancellationError {}
        var gone = false
        for _ in 0 ..< 100 where !gone {
            gone = kill(child, 0) == -1 && errno == ESRCH
            if !gone { try await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssertTrue(gone, "the child it started stops with the start")
    }

    func testTheArgumentsAServerStartSpawnsNeverReclaimTheirPort() {
        let args = detachedServerArguments(parameters: parameters, sessionId: "abc", app: "com.example.App", verbose: false, reclaimPort: false, config: "/tmp/p/.simtool/config.yml", asleep: true)
        XCTAssertEqual(Array(args.prefix(2)), ["serve", "--port"])
        XCTAssertTrue(args.contains("--no-reclaim"))
        XCTAssertTrue(args.contains("--detached-child"))
        XCTAssertTrue(args.contains("--asleep"))
        XCTAssertEqual(args.firstIndex(of: "--app").map { args[$0 + 1] }, "com.example.App")
        XCTAssertFalse(args.contains("--no-intercept"))
    }

    // `server_start`'s noIntercept: the server starts without its proxy decrypting.
    func testNoInterceptReachesTheDetachedServer() {
        let args = detachedServerArguments(parameters: parameters, sessionId: "abc", app: nil, verbose: false, reclaimPort: false, noIntercept: true, config: nil)
        XCTAssertTrue(args.contains("--no-intercept"))
    }
}
