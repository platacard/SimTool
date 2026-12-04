import Foundation
import SimToolCore

/// What a tool answers with; the job runner turns it into the protocol's
/// `tools/call` result, so a tool never builds protocol content itself.
public enum MCPToolOutput: Sendable {
    /// A value as JSON, encoded as SimTool's other JSON is (`JSON.compactEncoder`:
    /// sorted keys, ISO 8601 dates). It answers as `structuredContent` and as
    /// text; a value that is not an object is wrapped as `{"result": …}`.
    case payload(any Encodable & Sendable, notes: [String] = [], isError: Bool = false)
    /// An image, with a line saying what it is.
    case image(Data, mimeType: String, caption: String)
    case text(String)

    /// The protocol's result, with `extraNotes` — what the tool said to
    /// `OperationContext.note` meanwhile — after its own notes.
    public func callResult(extraNotes: [String] = []) throws -> MCPCallResult {
        switch self {
        case .payload(let value, let notes, let isError):
            let data = try JSON.compactEncoder.encode(value)
            let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
            let object = decoded.objectValue ?? ["result": decoded]
            return .json(object, notes: notes + extraNotes, isError: isError)
        case .image(let data, let mimeType, let caption):
            return MCPCallResult(content: [.image(data, mimeType: mimeType), .text(caption)]).appendingNotes(extraNotes)
        case .text(let text):
            return MCPCallResult.text(text).appendingNotes(extraNotes)
        }
    }
}

extension MCPCallResult {
    /// The same result with `notes` as one more line of text.
    func appendingNotes(_ notes: [String]) -> MCPCallResult {
        guard !notes.isEmpty else { return self }
        var result = self
        result.content.append(.text(notes.joined(separator: "\n")))
        return result
    }
}
