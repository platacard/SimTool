import ArgumentParser
import SimToolCore

/// SimTool's binary has two public modes: `mcp`, local control by a coding
/// agent, and `serve`, the viewer and the HTTP API. The hidden commands are
/// what the binary starts from itself (`SelfExecutable`): the lease reaper
/// and the Duo 3D renderer. `serve --detached-child` is `serve` with a flag.
@main
struct SimTool: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "simtool",
        abstract: "Stream and automate Apple Simulators: an MCP server for coding agents, and a viewer server for people.",
        discussion: """
        simtool mcp — started by a coding agent (.mcp.json, Codex mcp_servers); see docs/mcp.md.
        simtool serve — the browser viewer and the HTTP API, locally or on a shared Mac; see docs/usage.md.
        """,
        version: SimToolVersion.current,
        // No default subcommand: a bare `simtool` prints this help and exits 0.
        subcommands: [MCP.self, Serve.self, Reaper.self, DuoRender.self]
    )
}
