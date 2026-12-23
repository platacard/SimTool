import Foundation
import SimToolCore

// What a tool is and answers, in SimTool's own terms: the tools and their jobs
// know nothing of the protocol's SDK, and `MCPStdioService` alone translates.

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
}

/// One item of a tool's answer.
public enum MCPContent: Equatable, Sendable {
    case text(String)
    case image(Data, mimeType: String)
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
