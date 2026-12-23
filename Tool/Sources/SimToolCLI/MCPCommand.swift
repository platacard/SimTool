import ArgumentParser
import Darwin
import Foundation
import SimToolCore
import SimToolMCP
import SimToolOperations

/// `simtool mcp`: SimTool as a Model Context Protocol server on stdio, for a
/// coding agent to start (`.mcp.json`, Codex's `mcp_servers`). Its tools are
/// declared in `SimToolMCP` and run in this process.
struct MCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve SimTool to a coding agent as an MCP server over stdio.",
        discussion: """
        Started by the agent, not by hand: `simtool mcp` speaks the Model \
        Context Protocol on stdin and stdout. Its tools — launch the app, tap, \
        type, read the accessibility tree, take a screenshot, mock the \
        backend, run a YAML test — work with the project's .simtool/config.yml \
        and the personal config.local.yml over it: its simulator, app, launch \
        profiles and deeplinks. A call that takes \
        longer than --wait seconds answers with a job to wait for (job_wait). \
        It also serves the simtool-test skill, to agents that take skills from \
        MCP servers. \
        See docs/mcp.md.
        """
    )

    @Option(help: "Path to the project config; its .local pair beside it (foo.yml → foo.local.yml) is read over it. Defaults to .simtool/config.yml and config.local.yml discovered from the working directory upward.")
    var config: String?

    @Flag(name: .customLong("all-tools"), help: "Offer every tool, not only the most used ones.")
    var allTools = false

    /// The name `--all-tools` had; `.mcp.json` files still pass it.
    @Flag(name: .customLong("all-commands"), help: .hidden)
    var allCommands = false

    @Option(help: "Seconds a tool call waits for its answer before it answers with a job to wait for (default 45, under the minute some agents allow a tool call).")
    var wait: Double = 45

    @Flag(name: .customLong("list-tools"), help: "Print the tools as tools/list would answer, then exit.")
    var listTools = false

    @Flag(help: "Log what the server does to stderr.")
    var verbose = false

    func run() async throws {
        DebugLog.isEnabled = verbose
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let waitBudget = max(1, wait)
        let definitions = MCPToolRegistry.definitions(allTools: allTools || allCommands)
        let project = ProjectContext.load(explicitConfig: config, directory: directory)
        // Once, here: code that still defaults to the working directory finds
        // the project; the tools themselves read `ProjectContext`.
        FileManager.default.changeCurrentDirectoryPath(project.directory.path)
        let server = SimToolMCPServer(
            definitions: definitions,
            explicitConfig: config.map { URL(fileURLWithPath: $0, relativeTo: directory).standardizedFileURL.path },
            directory: project.directory,
            waitBudget: waitBudget
        )
        if listTools {
            let tools = await server.tools()
            try printJSON(JSONValue.object(["tools": .array(tools.map(\.json))]))
            return
        }
        if let error = project.configError {
            FileHandle.standardError.write(Data("simtool mcp: \(error)\n".utf8))
        }

        let skills = try AgentSkill.all.map(MCPSkill.init)

        // The protocol's channels first, before anything can read or print on them.
        let streams = try MCPStandardStreams.takeOver()

        // A client that kills the server stops what its calls started.
        SignalTrap.shared.installCleanup { await server.shutdown(grace: 8) }
        await MCPStdioServer.serve(
            name: "simtool",
            version: SimToolVersion.current,
            instructions: SimToolMCPServer.instructions(waitBudget: waitBudget),
            provider: server,
            skills: skills,
            input: streams.input,
            output: streams.output
        )
        // The client closed its end: what its calls started must stop before
        // this process goes — each child leads a process group of its own.
        await server.shutdown(grace: 12)
    }
}
