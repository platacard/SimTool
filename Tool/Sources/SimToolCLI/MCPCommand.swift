import ArgumentParser
import Darwin
import Foundation
import SimToolCore

/// `simtool mcp`: SimTool as a Model Context Protocol server on stdio, for a
/// coding agent to start (`.mcp.json`, Codex's `mcp_servers`). Its tools are
/// the CLI's commands, generated from the command tree — help text, options
/// and their types — and run as the CLI with `--json`, so a tool and its
/// command cannot say different things.
struct MCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve SimTool to a coding agent as an MCP server over stdio.",
        discussion: """
        Started by the agent, not by hand: `simtool mcp` speaks the Model \
        Context Protocol on stdin and stdout. Its tools are SimTool's commands \
        — launch the app, tap, type, read the accessibility tree, take a \
        screenshot, mock the backend, run a YAML test — each run as the CLI \
        with --json in the project's directory, so it works with the \
        project's .simtool/config.yml: its simulator, app, launch profiles and \
        deeplinks. A call that takes longer than --wait seconds answers with a \
        job to wait for (job_wait). See docs/mcp.md.
        """
    )

    @Option(help: "Path to the project config. Defaults to .simtool/config.yml discovered from the working directory upward; the tools run in its project's directory.")
    var config: String?

    @Flag(name: .customLong("all-commands"), help: "Offer every command as a tool, not only the most used ones.")
    var allCommands = false

    @Option(help: "Seconds a tool call waits for its command before it answers with a job to wait for (default 45, under the minute some agents allow a tool call).")
    var wait: Double = 45

    @Flag(name: .customLong("list-tools"), help: "Print the tools as tools/list would answer, then exit.")
    var listTools = false

    func run() async throws {
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let tree = try CommandIntrospection.tree()
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let project = MCPProject.load(explicitConfig: config, directory: directory)
        // In-process tools (the screenshot) find the project as the commands do.
        FileManager.default.changeCurrentDirectoryPath(project.directory.path)
        let provider = SimToolMCPProvider(
            tree: tree,
            allCommands: allCommands,
            executable: executable,
            explicitConfig: config.map { URL(fileURLWithPath: $0, relativeTo: directory).standardizedFileURL.path },
            directory: project.directory,
            waitBudget: max(1, wait)
        )
        if listTools {
            let tools = await provider.tools()
            try printJSON(JSONValue.object(["tools": .array(tools.map(\.json))]))
            return
        }
        if let error = project.configError {
            FileHandle.standardError.write(Data("simtool mcp: \(error)\n".utf8))
        }

        // stdout is the protocol's from here on: anything else printed — a
        // stray print, a library's warning — goes to stderr instead.
        let protocolOutput = dup(STDOUT_FILENO)
        guard protocolOutput >= 0 else { throw SimToolError("simtool mcp could not take over stdout.") }
        dup2(STDERR_FILENO, STDOUT_FILENO)
        let output = FileHandle(fileDescriptor: protocolOutput, closeOnDealloc: true)

        // A client that kills the server stops what its calls started.
        let runner = provider.runner
        SignalTrap.shared.installCleanup { runner.terminateAll() }
        await MCPStdioServer.serve(
            name: "simtool",
            version: SimToolVersion.current,
            instructions: SimToolMCPProvider.instructions(waitBudget: provider.waitBudget),
            provider: provider,
            input: .standardInput,
            output: output
        )
        runner.terminateAll()
    }
}
