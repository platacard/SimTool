import Foundation
import XCTest
import SimToolOperations
@testable import SimToolCLI

/// The command line's side of what the operations layer spawns: the argv a
/// detached child gets must be one `serve` parses, and `reap --watch` must
/// stay the reaper's own.
final class DetachedChildTests: XCTestCase {
    func testTheChildParsesTheIdleTimeoutItWasGiven() throws {
        let args = detachedServerArguments(
            parameters: ServeParameters(device: nil, host: "127.0.0.1", port: 3200),
            sessionId: "abc", app: nil, verbose: false, reclaimPort: true, config: nil, idleTimeout: "2m"
        )
        XCTAssertEqual(try Serve.parse(args.dropFirst().map { $0 }).idleTimeout, "2m")
    }

    func testTheChildParsesTheLoggersLeftOff() throws {
        let args = detachedServerArguments(
            parameters: ServeParameters(device: nil, host: "127.0.0.1", port: 3200),
            sessionId: "abc", app: "com.example.app", verbose: false, reclaimPort: true, noNetwork: true, config: nil
        )
        XCTAssertEqual(try Serve.parse(args.dropFirst().map { $0 }).noNetwork, true)
    }

    func testTheServerAnAutostartSpawnsParses() throws {
        // `server_start`: never reclaims, asleep when asked, a config and an app.
        let args = detachedServerArguments(
            parameters: ServeParameters(device: nil, host: "127.0.0.1", port: 3201),
            sessionId: "abc", app: "com.example.app", verbose: false, reclaimPort: false, config: "/tmp/p/.simtool/config.yml", asleep: true
        )
        let serve = try Serve.parse(args.dropFirst().map { $0 })
        XCTAssertTrue(serve.noReclaim)
        XCTAssertTrue(serve.asleep)
    }

    func testReapParses() throws {
        let reap = try Reap.parse(["--all", "--dry-run", "--json"])
        XCTAssertTrue(reap.all)
        XCTAssertTrue(reap.dryRun)
        XCTAssertFalse(try Reap.parse([]).watch)
        XCTAssertEqual(try Run.parse(["--idle-timeout", "off"]).idleTimeout, "off")
    }

    func testNamesTheCommandAsItWasTypedWithoutItsOptions() {
        XCTAssertEqual(typedCommand(["/opt/bin/simtool", "input", "tap", "--x", "10", "--device", "My iPhone"]), "simtool input tap")
        XCTAssertEqual(typedCommand(["simtool", "ax", "tree"]), "simtool ax tree")
        XCTAssertEqual(typedCommand(["simtool", "install", "--device", "My iPhone", "App.app"]), "simtool install")
        XCTAssertEqual(typedCommand(["simtool"]), "simtool")
    }
}
