import ArgumentParser
@testable import SimToolCLI
import SimToolCore
import SimToolOperations
import XCTest

// serve's slimming options: --slim, --slim-keep (repeatable, implies --slim)
// and --slim-all, applied before the server boots or adopts the simulator.
final class ServeSlimOptionsTests: XCTestCase {
    func testNoSlimmingUnlessAsked() throws {
        let serve = try Serve.parse([])
        XCTAssertEqual(serve.slimFlags, SlimFlags())
        XCTAssertFalse(serve.slimFlags.isRequested)
    }

    func testSlimAloneKeepsTheDefaults() throws {
        let serve = try Serve.parse(["--slim"])
        XCTAssertEqual(serve.slimFlags, SlimFlags(slim: true))
        XCTAssertEqual(try serve.slimFlags.request(), SimulatorSlimRequest())
    }

    func testSlimKeepRepeatsAndImpliesSlim() throws {
        let serve = try Serve.parse(["--slim-keep", "widgets", "--slim-keep", "siri,search"])
        XCTAssertEqual(serve.slimFlags.keep, ["widgets", "siri,search"])
        XCTAssertTrue(serve.slimFlags.isRequested)
        XCTAssertEqual(try serve.slimFlags.request()?.keep, ["widgets", "siri,search"])
    }

    func testSlimAllImpliesSlim() throws {
        let serve = try Serve.parse(["--slim-all"])
        XCTAssertEqual(try serve.slimFlags.request()?.all, true)
    }

    func testTheFlagsGoToADetachedChildAsGiven() throws {
        let serve = try Serve.parse(["--slim", "--slim-keep", "push", "--slim-all", "--detach"])
        XCTAssertEqual(serve.slimFlags.arguments, ["--slim", "--slim-keep", "push", "--slim-all"])
    }

    func testTheOtherServeFlagsStillParse() throws {
        let serve = try Serve.parse(["--no-open", "--asleep", "--slim", "--port", "3300"])
        XCTAssertTrue(serve.noOpen)
        XCTAssertTrue(serve.asleep)
        XCTAssertEqual(serve.port, 3300)
    }
}
