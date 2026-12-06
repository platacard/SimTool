import Foundation

/// One tool as `tools/list` describes it.
public struct MCPTool: Equatable, Sendable {
    public var name: String
    public var title: String?
    public var description: String
    /// A JSON Schema object: `{"type": "object", "properties": …}`.
    public var inputSchema: JSONValue
    public var annotations: MCPToolAnnotations?

    public init(name: String, title: String? = nil, description: String, inputSchema: JSONValue, annotations: MCPToolAnnotations? = nil) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
        ]
        if let title { object["title"] = .string(title) }
        if let annotations { object["annotations"] = annotations.json }
        return .object(object)
    }
}

/// The hints a client may show or act on: whether a tool only reads, whether
/// what it changes can be undone, whether calling it twice is the same as once.
public struct MCPToolAnnotations: Equatable, Sendable {
    public var readOnly: Bool?
    public var destructive: Bool?
    public var idempotent: Bool?
    public var openWorld: Bool?

    public init(readOnly: Bool? = nil, destructive: Bool? = nil, idempotent: Bool? = nil, openWorld: Bool? = nil) {
        self.readOnly = readOnly
        self.destructive = destructive
        self.idempotent = idempotent
        self.openWorld = openWorld
    }

    public static let reads = MCPToolAnnotations(readOnly: true, destructive: false, idempotent: true, openWorld: false)
    public static let acts = MCPToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: false)

    var json: JSONValue {
        var object: [String: JSONValue] = [:]
        if let readOnly { object["readOnlyHint"] = .bool(readOnly) }
        if let destructive { object["destructiveHint"] = .bool(destructive) }
        if let idempotent { object["idempotentHint"] = .bool(idempotent) }
        if let openWorld { object["openWorldHint"] = .bool(openWorld) }
        return .object(object)
    }
}

/// One item of a tool's answer.
public enum MCPContent: Equatable, Sendable {
    case text(String)
    case image(Data, mimeType: String)

    var json: JSONValue {
        switch self {
        case .text(let text):
            return .object(["type": .string("text"), "text": .string(text)])
        case .image(let data, let mimeType):
            return .object(["type": .string("image"), "data": .string(data.base64EncodedString()), "mimeType": .string(mimeType)])
        }
    }
}

/// What a `tools/call` answers: its content, the same as a JSON object when
/// it has one (`structuredContent`, which code calling the tool reads), and
/// whether the tool failed — a failure the model reads, not a protocol error.
public struct MCPCallResult: Equatable, Sendable {
    public var content: [MCPContent]
    public var structured: [String: JSONValue]?
    public var isError: Bool

    public init(content: [MCPContent], structured: [String: JSONValue]? = nil, isError: Bool = false) {
        self.content = content
        self.structured = structured
        self.isError = isError
    }

    public static func text(_ text: String, isError: Bool = false) -> MCPCallResult {
        MCPCallResult(content: [.text(text)], isError: isError)
    }

    public static func error(_ message: String) -> MCPCallResult {
        .text(message, isError: true)
    }

    /// A JSON object as both text and structured content — the spec asks for
    /// the text too, for clients that read only that.
    public static func json(_ object: [String: JSONValue], notes: [String] = [], isError: Bool = false) -> MCPCallResult {
        let text = (try? String(decoding: JSON.compactEncoder.encode(JSONValue.object(object)), as: UTF8.self)) ?? "{}"
        var content: [MCPContent] = [.text(text)]
        if !notes.isEmpty { content.append(.text(notes.joined(separator: "\n"))) }
        return MCPCallResult(content: content, structured: object, isError: isError)
    }

    var json: JSONValue {
        var object: [String: JSONValue] = ["content": .array(content.map(\.json))]
        if let structured { object["structuredContent"] = .object(structured) }
        if isError { object["isError"] = .bool(true) }
        return .object(object)
    }
}

/// What a running tool call can do besides answer: tell the client how it is
/// going (`notifications/progress`, sent only when the client asked for it
/// with a progress token).
public struct MCPCallContext: Sendable {
    public var report: @Sendable (String) -> Void

    public init(report: @escaping @Sendable (String) -> Void = { _ in }) {
        self.report = report
    }
}

/// The tools a server offers. `tools()` is asked again on every `tools/list`,
/// so a tool set that depends on files the server reads stays current.
public protocol MCPToolProvider: Sendable {
    func tools() async -> [MCPTool]
    func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPCallResult
}

/// A Model Context Protocol server speaking newline-delimited JSON-RPC 2.0 —
/// the stdio transport: one message a line in, one a line out. It answers the
/// handshake (`initialize`), `ping`, `tools/list` and `tools/call`; calls run
/// concurrently, a `notifications/cancelled` cancels the call's task, and a
/// call's progress goes out as `notifications/progress`.
public final class MCPStdioServer: @unchecked Sendable {
    public static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    private let name: String
    private let version: String
    private let instructions: String?
    private let provider: MCPToolProvider
    private let writeLine: @Sendable (Data) -> Void

    private let lock = NSLock()
    private var calls: [String: Task<Void, Never>] = [:]

    /// `writeLine` gets one encoded message at a time, without its newline.
    public init(
        name: String,
        version: String,
        instructions: String? = nil,
        provider: MCPToolProvider,
        writeLine: @escaping @Sendable (Data) -> Void
    ) {
        self.name = name
        self.version = version
        self.instructions = instructions
        self.provider = provider
        self.writeLine = writeLine
    }

    /// Serves `input` until it ends, writing to `output`. Calls still running
    /// when the client goes away are cancelled.
    public static func serve(
        name: String,
        version: String,
        instructions: String?,
        provider: MCPToolProvider,
        input: FileHandle,
        output: FileHandle
    ) async {
        let writeLock = NSLock()
        let server = MCPStdioServer(name: name, version: version, instructions: instructions, provider: provider) { line in
            writeLock.lock()
            defer { writeLock.unlock() }
            try? output.write(contentsOf: line + Data([UInt8(ascii: "\n")]))
        }
        do {
            for try await line in input.bytes.lines {
                server.receive(Data(line.utf8))
            }
        } catch {
            DebugLog.write("mcp", "reading stdin failed: \(error.localizedDescription)")
        }
        server.cancelAll()
    }

    /// Handles one line from the client.
    public func receive(_ line: Data) {
        guard line.contains(where: { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\r") && $0 != UInt8(ascii: "\t") }) else { return }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: line) else {
            send(Self.errorResponse(id: .null, code: -32700, message: "Parse error: not a JSON message"))
            return
        }
        // The 2025-03-26 transport allowed batches; answer each member.
        if let batch = message.arrayValue {
            batch.forEach(handle)
        } else {
            handle(message)
        }
    }

    /// Cancels every call still running.
    public func cancelAll() {
        lock.lock()
        let running = Array(calls.values)
        calls.removeAll()
        lock.unlock()
        running.forEach { $0.cancel() }
    }

    private func handle(_ message: JSONValue) {
        guard let object = message.objectValue else {
            send(Self.errorResponse(id: .null, code: -32600, message: "Invalid request: not a JSON object"))
            return
        }
        let id = object["id"]
        let params = object["params"]?.objectValue ?? [:]
        guard let method = object["method"]?.stringValue else {
            // A response to a request of ours — this server sends none.
            return
        }
        switch (method, id) {
        case ("initialize", let id?):
            send(Self.result(id: id, initializeResult(requested: params["protocolVersion"]?.stringValue)))
        case ("ping", let id?):
            send(Self.result(id: id, .object([:])))
        case ("tools/list", let id?):
            track(id) { [provider] in
                let tools = await provider.tools()
                return .object(["tools": .array(tools.map(\.json))])
            }
        case ("tools/call", let id?):
            guard let name = params["name"]?.stringValue else {
                send(Self.errorResponse(id: id, code: -32602, message: "Invalid params: tools/call needs a tool name"))
                return
            }
            let arguments = params["arguments"]?.objectValue ?? [:]
            let token = params["_meta"]?.objectValue?["progressToken"]
            let context = MCPCallContext(report: progressReporter(token: token))
            track(id) { [provider] in
                await provider.call(name, arguments: arguments, context: context).json
            }
        case ("notifications/cancelled", nil):
            guard let requestID = params["requestId"] else { return }
            lock.lock()
            let task = calls.removeValue(forKey: Self.key(requestID))
            lock.unlock()
            task?.cancel()
        case (_, nil):
            // notifications/initialized and any other notification: nothing to answer.
            return
        case (let method, let id?):
            send(Self.errorResponse(id: id, code: -32601, message: "Method not found: \(method)"))
        }
    }

    private func initializeResult(requested: String?) -> JSONValue {
        let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil } ?? Self.supportedProtocolVersions[0]
        var result: [String: JSONValue] = [
            "protocolVersion": .string(version),
            "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
            "serverInfo": .object(["name": .string(name), "version": .string(self.version)]),
        ]
        if let instructions { result["instructions"] = .string(instructions) }
        return .object(result)
    }

    /// Runs `work` as the request `id`'s task and answers with what it
    /// returns — unless the request was cancelled meanwhile: a cancelled
    /// request gets no response.
    private func track(_ id: JSONValue, _ work: @escaping @Sendable () async -> JSONValue) {
        let key = Self.key(id)
        // Registered under the lock it is started under: a call that answers
        // at once must still find itself in `calls`.
        lock.withLock {
            calls[key] = Task { [weak self] in
                let result = await work()
                guard let self else { return }
                let wasRunning = self.lock.withLock { self.calls.removeValue(forKey: key) != nil }
                if wasRunning, !Task.isCancelled { self.send(Self.result(id: id, result)) }
            }
        }
    }

    private func progressReporter(token: JSONValue?) -> @Sendable (String) -> Void {
        guard let token else { return { _ in } }
        let counter = ProgressCounter()
        return { [weak self] message in
            self?.send(.object([
                "jsonrpc": .string("2.0"),
                "method": .string("notifications/progress"),
                "params": .object([
                    "progressToken": token,
                    "progress": .number(Double(counter.next())),
                    "message": .string(message),
                ]),
            ]))
        }
    }

    private func send(_ message: JSONValue) {
        guard let data = try? JSON.compactEncoder.encode(message) else { return }
        writeLine(data)
    }

    private static func key(_ id: JSONValue) -> String {
        switch id {
        case .string(let value): return "s:" + value
        case .number(let value): return "n:" + String(value)
        default: return "?"
        }
    }

    static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    static func errorResponse(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object(["code": .number(Double(code)), "message": .string(message)]),
        ])
    }
}

/// Progress must only go up; one counter per call.
private final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}
