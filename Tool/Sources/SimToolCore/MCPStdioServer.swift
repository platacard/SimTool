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
/// the stdio transport: one message a line in, one a line out. It answers
/// `tools/list` and `tools/call`; calls run concurrently, a
/// `notifications/cancelled` cancels the call's task, and a call's progress
/// goes out as `notifications/progress`. With skills to serve it also answers
/// `skills/list`, `skills/get` and the `resources/…` methods that read them.
///
/// It serves both kinds of client at once. One opens with `initialize` and
/// speaks the version agreed there (`supportedProtocolVersions`). The other
/// has no handshake: it asks `server/discover`, and every request names its
/// protocol version in `_meta` (`statelessProtocolVersion`). Clients ask only
/// a server of the second kind for skills, so the skills need it.
public final class MCPStdioServer: @unchecked Sendable {
    /// The versions `initialize` agrees on, newest first.
    public static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    /// The version whose requests carry their own metadata.
    public static let statelessProtocolVersion = "2026-07-28"

    private let name: String
    private let version: String
    private let instructions: String?
    private let provider: MCPToolProvider
    private let skills: [MCPSkill]
    private let writeLine: @Sendable (Data) -> Void

    private let lock = NSLock()
    private var calls: [String: Task<Void, Never>] = [:]

    /// `writeLine` gets one encoded message at a time, without its newline.
    public init(
        name: String,
        version: String,
        instructions: String? = nil,
        provider: MCPToolProvider,
        skills: [MCPSkill] = [],
        writeLine: @escaping @Sendable (Data) -> Void
    ) {
        self.name = name
        self.version = version
        self.instructions = instructions
        self.provider = provider
        self.skills = skills
        self.writeLine = writeLine
    }

    /// Serves `input` until it ends, writing to `output`. Calls still running
    /// when the client goes away are cancelled.
    public static func serve(
        name: String,
        version: String,
        instructions: String?,
        provider: MCPToolProvider,
        skills: [MCPSkill] = [],
        input: FileHandle,
        output: FileHandle
    ) async {
        let writeLock = NSLock()
        let server = MCPStdioServer(name: name, version: version, instructions: instructions, provider: provider, skills: skills) { line in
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
        guard let id else {
            if method == "notifications/cancelled", let requestID = params["requestId"] {
                lock.withLock { calls.removeValue(forKey: Self.key(requestID)) }?.cancel()
            }
            // notifications/initialized and any other notification: nothing to answer.
            return
        }
        do {
            try answer(method, id: id, params: params, era: Self.era(of: params))
        } catch let error as RequestError {
            send(Self.errorResponse(id: id, code: error.code, message: error.message, data: error.data))
        } catch {
            send(Self.errorResponse(id: id, code: -32603, message: error.localizedDescription))
        }
    }

    /// Answers one request, or throws what is wrong with it.
    private func answer(_ method: String, id: JSONValue, params: [String: JSONValue], era: Era) throws {
        func answer(_ result: [String: JSONValue], cacheable: Bool = false) {
            send(Self.result(id: id, complete(result, era: era, cacheable: cacheable)))
        }
        switch (method, era) {
        case ("initialize", .handshake):
            answer(initializeResult(requested: params["protocolVersion"]?.stringValue))
        case ("ping", .handshake):
            answer([:])
        case ("server/discover", .stateless):
            var result: [String: JSONValue] = [
                "supportedVersions": .array(Self.allProtocolVersions),
                "capabilities": capabilities,
            ]
            if let instructions { result["instructions"] = .string(instructions) }
            answer(result, cacheable: true)
        case ("tools/list", _):
            track(id, era: era, cacheable: true) { [provider] in
                ["tools": .array(await provider.tools().map(\.json))]
            }
        case ("tools/call", _):
            guard let name = params["name"]?.stringValue else {
                throw RequestError.invalidParams("tools/call needs a tool name")
            }
            let arguments = params["arguments"]?.objectValue ?? [:]
            let token = params["_meta"]?.objectValue?["progressToken"]
            let context = MCPCallContext(report: progressReporter(token: token))
            track(id, era: era) { [provider] in
                await provider.call(name, arguments: arguments, context: context).json.objectValue ?? [:]
            }
        case ("skills/list", _) where !skills.isEmpty:
            answer(["skills": .array(skills.map(\.entry))], cacheable: true)
        case ("skills/get", _) where !skills.isEmpty:
            let uri = try Self.uri(in: params, of: method)
            guard let skill = skills.first(where: { $0.uri == uri }) else {
                throw RequestError.invalidParams("no skill is served at \(uri)")
            }
            answer(["skill": skill.entry], cacheable: true)
        case ("resources/list", _) where !skills.isEmpty:
            answer(["resources": .array(skills.map(\.resource))], cacheable: true)
        case ("resources/templates/list", _) where !skills.isEmpty:
            answer(["resourceTemplates": .array([])], cacheable: true)
        case ("resources/read", _) where !skills.isEmpty:
            let uri = try Self.uri(in: params, of: method)
            guard let skill = skills.first(where: { $0.uri == uri }) else {
                // The code for this changed between the two kinds of protocol.
                throw RequestError(code: era == .stateless ? -32602 : -32002, message: "Resource not found: \(uri)")
            }
            answer(["contents": .array([skill.contents])], cacheable: true)
        default:
            throw RequestError(code: -32601, message: "Method not found: \(method)")
        }
    }

    /// Which kind of client sent a request: one that shook hands, or one whose
    /// requests carry their protocol version.
    private enum Era { case handshake, stateless }

    private static func era(of params: [String: JSONValue]) throws -> Era {
        let meta = params["_meta"]?.objectValue ?? [:]
        guard let requested = meta["io.modelcontextprotocol/protocolVersion"] else { return .handshake }
        guard let requested = requested.stringValue else {
            throw RequestError.invalidParams("_meta's io.modelcontextprotocol/protocolVersion is not a string")
        }
        if supportedProtocolVersions.contains(requested) { return .handshake }
        guard requested == statelessProtocolVersion else {
            throw RequestError(
                code: -32022,
                message: "Unsupported protocol version",
                data: .object(["supported": .array(allProtocolVersions), "requested": .string(requested)])
            )
        }
        guard meta["io.modelcontextprotocol/clientCapabilities"]?.objectValue != nil else {
            throw RequestError.invalidParams("_meta needs io.modelcontextprotocol/clientCapabilities")
        }
        return .stateless
    }

    private static var allProtocolVersions: [JSONValue] {
        ([statelessProtocolVersion] + supportedProtocolVersions).map { .string($0) }
    }

    private static func uri(in params: [String: JSONValue], of method: String) throws -> String {
        guard let uri = params["uri"]?.stringValue else {
            throw RequestError.invalidParams("\(method) needs a uri")
        }
        return uri
    }

    /// What this server offers, told to `initialize` and `server/discover` alike.
    private var capabilities: JSONValue {
        var capabilities: [String: JSONValue] = ["tools": .object(["listChanged": .bool(false)])]
        if !skills.isEmpty {
            capabilities["resources"] = .object([:])
            capabilities["extensions"] = .object([MCPSkill.extensionName: .object([:])])
        }
        return .object(capabilities)
    }

    private var serverInfo: JSONValue {
        .object(["name": .string(name), "version": .string(version)])
    }

    private func initializeResult(requested: String?) -> [String: JSONValue] {
        let agreed = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil } ?? Self.supportedProtocolVersions[0]
        var result: [String: JSONValue] = [
            "protocolVersion": .string(agreed),
            "capabilities": capabilities,
            "serverInfo": serverInfo,
        ]
        if let instructions { result["instructions"] = .string(instructions) }
        return result
    }

    /// Adds what a request without a handshake wants in its result: that it is
    /// complete, who answered, and how long a list may be kept — not at all,
    /// as the tools follow the project's config.
    private func complete(_ result: [String: JSONValue], era: Era, cacheable: Bool) -> JSONValue {
        guard era == .stateless else { return .object(result) }
        var result = result
        result["resultType"] = .string("complete")
        result["_meta"] = .object(["io.modelcontextprotocol/serverInfo": serverInfo])
        if cacheable {
            result["ttlMs"] = .number(0)
            result["cacheScope"] = .string("private")
        }
        return .object(result)
    }

    /// Runs `work` as the request `id`'s task and answers with what it
    /// returns — unless the request was cancelled meanwhile: a cancelled
    /// request gets no response.
    private func track(
        _ id: JSONValue,
        era: Era,
        cacheable: Bool = false,
        _ work: @escaping @Sendable () async -> [String: JSONValue]
    ) {
        let key = Self.key(id)
        // Registered under the lock it is started under: a call that answers
        // at once must still find itself in `calls`.
        lock.withLock {
            calls[key] = Task { [weak self] in
                let result = await work()
                guard let self else { return }
                let wasRunning = self.lock.withLock { self.calls.removeValue(forKey: key) != nil }
                if wasRunning, !Task.isCancelled {
                    self.send(Self.result(id: id, self.complete(result, era: era, cacheable: cacheable)))
                }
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

    static func errorResponse(id: JSONValue, code: Int, message: String, data: JSONValue? = nil) -> JSONValue {
        var error: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
        if let data { error["data"] = data }
        return .object(["jsonrpc": .string("2.0"), "id": id, "error": .object(error)])
    }
}

/// Why a request gets a JSON-RPC error instead of a result.
private struct RequestError: Error {
    var code: Int
    var message: String
    var data: JSONValue?

    static func invalidParams(_ detail: String) -> RequestError {
        RequestError(code: -32602, message: "Invalid params: \(detail)")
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
