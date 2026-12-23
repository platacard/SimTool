import Darwin
import Foundation
import Logging
import MCP
import SimToolCore
import System

/// SimTool's tools and skills on the official SDK's server, over a pair of
/// pipes. The SDK speaks the protocol — both kinds of client, the one that
/// opens with `initialize` and the one whose every request names its version,
/// cancellation, the Skills extension — and this gives it what to serve.
public enum MCPStdioService {
    /// Serves `input` until it ends, writing to `output`. Calls still running
    /// when the client goes away are cancelled. Throws, before it serves
    /// anything, when a skill cannot be served.
    public static func serve(
        name: String,
        version: String,
        instructions: String?,
        provider: any MCPToolProvider,
        skills: [AgentSkill] = [],
        input: FileHandle,
        output: FileHandle
    ) async throws {
        let server = try await makeServer(name: name, version: version, instructions: instructions, provider: provider, skills: skills)
        let requests = relay(input)
        // The handles close their descriptors when they go; the transport only borrows them.
        defer { withExtendedLifetime((requests, output)) {} }
        let transport = StdioTransport(
            input: FileDescriptor(rawValue: requests.fileDescriptor),
            output: FileDescriptor(rawValue: output.fileDescriptor),
            // The client started this process: what it sends needs no limit.
            maximumMessageLength: .max,
            logger: DebugLog.isEnabled ? Logger(label: "mcp") { StreamLogHandler.standardError(label: $0) } : nil
        )
        try await server.start(transport: transport)
        do {
            try await server.waitUntilFinished()
        } catch {
            DebugLog.error("mcp", "the connection failed: \(error.localizedDescription)")
        }
        await server.stop()
    }

    /// `input` through a pipe of our own, closed when `input` ends. The SDK
    /// waits for input with kqueue, which on macOS does not tell when the last
    /// writer of a named pipe (`mkfifo`, as in `Scripts/mcp-call.sh`) goes: the
    /// server would outlive its client. A blocking read does tell.
    private static func relay(_ input: FileHandle) -> FileHandle {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        // A child some tool starts must not hold the pipe open; a write to it
        // once the server has stopped must fail, not kill the process.
        for end in [pipe.fileHandleForReading, writer] { _ = fcntl(end.fileDescriptor, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(input.fileDescriptor, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                if count < 0 { DebugLog.write("mcp", "reading stdin failed: \(String(cString: strerror(errno)))") }
                guard count > 0, (try? writer.write(contentsOf: buffer[..<count])) != nil else { break }
            }
            try? writer.close()
        }
        return pipe.fileHandleForReading
    }

    /// What `tools/list` answers, for `--list-tools`.
    public static func toolList(of provider: any MCPToolProvider) async -> some Encodable & Sendable {
        ListTools.Result(tools: await provider.tools().map(MCP.Tool.init))
    }

    static func makeServer(
        name: String,
        version: String,
        instructions: String?,
        provider: any MCPToolProvider,
        skills: [AgentSkill]
    ) async throws -> MCP.Server {
        let server = MCP.Server(name: name, version: version, instructions: instructions, capabilities: [.tools])
        // Asked again on every request: the tools follow the project's config.
        await server.setHandler(for: ListTools.self) { _, _ in
            ListTools.Result(tools: await provider.tools().map(MCP.Tool.init))
        }
        // Not the SDK's own tool registry: it refuses an unknown name as a
        // protocol error, where SimTool tells the model what became of a tool.
        await server.setHandler(for: CallTool.self) { params, context in
            let arguments = (params.arguments ?? [:]).mapValues(JSONValue.init)
            return CallTool.Result(await reportingProgress(to: context) { report in
                await provider.call(params.name, arguments: arguments, context: MCPCallContext(report: report))
            })
        }
        guard !skills.isEmpty else { return server }
        await server.serveSkills(from: InMemorySkillCatalog(try skills.map(package)))
        // Clients that list resources ask for templates too.
        await server.setHandler(for: ListResourceTemplates.self) { _, _ in ListResourceTemplates.Result(templates: []) }
        return server
    }

    /// A skill as the SDK serves it. It checks what a client would — the
    /// frontmatter, the name — and computes what a client compares: every
    /// file's size and digest.
    static func package(_ skill: AgentSkill) throws -> SkillPackage {
        try SkillPackage(path: skill.name, files: [AgentSkill.fileName: Data(skill.markdown.utf8)])
    }

    /// Runs `body`, sending each line it reports before its answer, in order:
    /// a tool reports from anywhere and does not wait, the SDK sends one
    /// notification at a time and none after the answer.
    private static func reportingProgress(
        to context: MCP.Server.HandlerContext,
        _ body: (@escaping @Sendable (String) -> Void) async -> MCPCallResult
    ) async -> MCPCallResult {
        let (lines, reports) = AsyncStream.makeStream(of: String.self)
        let sender = Task {
            var count = 0.0
            for await line in lines {
                count += 1
                // Fails once the call is cancelled or the client gone: nobody is left to tell.
                try? await context.reportProgress(count, message: line)
            }
        }
        let result = await body { reports.yield($0) }
        reports.finish()
        await sender.value
        return result
    }
}

// MARK: - SimTool's types as the SDK's

extension MCP.Tool {
    init(_ tool: MCPTool) {
        self.init(
            name: tool.name,
            description: tool.description,
            inputSchema: Value(tool.inputSchema),
            title: tool.title,
            annotations: Annotations(
                readOnlyHint: tool.annotations?.readOnly,
                destructiveHint: tool.annotations?.destructive,
                idempotentHint: tool.annotations?.idempotent,
                openWorldHint: tool.annotations?.openWorld
            )
        )
    }
}

extension CallTool.Result {
    init(_ result: MCPCallResult) {
        self.init(
            content: result.content.map { item in
                switch item {
                case .text(let text): .text(text)
                case .image(let data, let mimeType): .image(data, mimeType: mimeType)
                }
            },
            structuredContent: result.structured.map { .object($0.mapValues(Value.init)) },
            isError: result.isError
        )
    }
}

extension Value {
    init(_ json: JSONValue) {
        switch json {
        case .string(let value): self = .string(value)
        case .number(let value): self = Int(exactly: value).map(Value.int) ?? .double(value)
        case .bool(let value): self = .bool(value)
        case .object(let value): self = .object(value.mapValues(Value.init))
        case .array(let value): self = .array(value.map(Value.init))
        case .null: self = .null
        }
    }
}

extension JSONValue {
    init(_ value: MCP.Value) {
        switch value {
        case .string(let value): self = .string(value)
        case .int(let value): self = .number(Double(value))
        case .double(let value): self = .number(value)
        case .bool(let value): self = .bool(value)
        case .object(let value): self = .object(value.mapValues(JSONValue.init))
        case .array(let value): self = .array(value.map(JSONValue.init))
        case .null: self = .null
        }
    }
}
