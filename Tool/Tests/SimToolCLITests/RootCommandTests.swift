import ArgumentParser
import XCTest
@testable import SimToolCLI
import SimToolCore

/// The binary's command surface: two public modes, and the hidden commands it
/// starts from itself.
final class RootCommandTests: XCTestCase {
    private func name(_ command: ParsableCommand.Type) -> String {
        command.configuration.commandName ?? String(describing: command).lowercased()
    }

    func testTheVisibleSubcommandsAreMcpAndServe() {
        let visible = SimTool.configuration.subcommands.filter { $0.configuration.shouldDisplay }.map(name)
        XCTAssertEqual(visible, ["mcp", "serve"])
    }

    func testTheHiddenInternalsAreTheReaperAndTheDuoRenderer() {
        let hidden = SimTool.configuration.subcommands.filter { !$0.configuration.shouldDisplay }.map(name)
        XCTAssertEqual(hidden.sorted(), ["duo-render", "reap"])
    }

    func testThereIsNoDefaultSubcommand() {
        XCTAssertNil(SimTool.configuration.defaultSubcommand, "a bare `simtool` prints help")
    }

    func testBareSimtoolParsesToHelp() throws {
        // ArgumentParser answers a command with subcommands and no default by
        // asking for one; `main` prints the help and exits 0 for that.
        let message = SimTool.helpMessage()
        XCTAssertTrue(message.contains("Stream and automate Apple Simulators"), "the Formula test greps this phrase")
        XCTAssertTrue(message.contains("mcp"))
        XCTAssertTrue(message.contains("serve"))
        XCTAssertFalse(message.contains("duo-render"))
        XCTAssertFalse(message.contains("reap"))
    }

    func testTheVersionIsTheReleasesVersion() {
        XCTAssertEqual(SimTool.configuration.version, SimToolVersion.current)
    }

    func testTheReaperTakesOnlyWatch() throws {
        XCTAssertTrue(try Reaper.parse(["--watch"]).watch)
        XCTAssertThrowsError(try Reaper.parse([]))
        XCTAssertThrowsError(try Reaper.parse(["--all"]))
    }

    func testTheDuoRendererTakesEachPanelsFramebuffer() throws {
        XCTAssertFalse(DuoRender.configuration.shouldDisplay, "the server starts it; nobody types it")
        let render = try DuoRender.parse(["--device", "U", "--model", "/tmp/m.usdz", "--cover", "100x200", "--inner", "300x400"])
        XCTAssertEqual(render.model, "/tmp/m.usdz")
        XCTAssertTrue(try DuoRender.parse(["--check", "--model", "/tmp/m.usdz"]).check)
        XCTAssertEqual(DuoRender.size("2007x2853")?.width, 2007)
        XCTAssertNil(DuoRender.size("2007"))
        XCTAssertNil(DuoRender.size(nil))
    }

    func testMcpTakesItsOptionsAndTheOldAlias() throws {
        let mcp = try MCP.parse(["--config", "c.yml", "--wait", "30", "--all-tools", "--list-tools", "--verbose"])
        XCTAssertEqual(mcp.config, "c.yml")
        XCTAssertEqual(mcp.wait, 30)
        XCTAssertTrue(mcp.allTools)
        XCTAssertTrue(mcp.listTools)
        XCTAssertTrue(mcp.verbose)
        XCTAssertTrue(try MCP.parse(["--all-commands"]).allCommands, "`.mcp.json` files still pass it")
        XCTAssertFalse(MCP.helpMessage().contains("--all-commands"))
    }
}
