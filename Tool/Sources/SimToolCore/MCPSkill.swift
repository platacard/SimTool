import CryptoKit
import Foundation
import Yams

/// A bundled skill as the MCP Skills extension serves it
/// (https://github.com/modelcontextprotocol/ext-skills): the entry `skills/list`
/// and `skills/get` answer with, and the one file behind it, read with
/// `resources/read`. A client checks what it reads against the entry — size,
/// digest, frontmatter — so all three come from the same text here.
public struct MCPSkill: Equatable, Sendable {
    /// The extension's key under the server's `capabilities.extensions`.
    public static let extensionName = "io.modelcontextprotocol/skills"

    /// `skill://<name>/SKILL.md`.
    public let uri: String
    public let name: String
    public let description: String
    public let markdown: String
    /// The YAML at the top of the file, as JSON.
    public let frontmatter: [String: JSONValue]

    /// Throws when a client could not load the skill: no frontmatter, not
    /// YAML, no name or description, or a name other than the skill's own.
    public init(_ skill: AgentSkill) throws {
        let frontmatter = try Self.frontmatter(of: skill.markdown)
        guard frontmatter["name"]?.stringValue == skill.name else {
            throw SimToolError("The \(skill.name) skill's frontmatter must have `name: \(skill.name)`.")
        }
        guard let description = frontmatter["description"]?.stringValue, !description.isEmpty else {
            throw SimToolError("The \(skill.name) skill's frontmatter has no `description`.")
        }
        self.uri = "skill://\(skill.name)/\(AgentSkill.fileName)"
        self.name = skill.name
        self.description = description
        self.markdown = skill.markdown
        self.frontmatter = frontmatter
    }

    private var bytes: Data { Data(markdown.utf8) }

    /// The entry of `skills/list` and `skills/get`. `resources` names every
    /// file of the skill, SKILL.md included; a bundled skill has no other.
    var entry: JSONValue {
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return .object([
            "uri": .string(uri),
            "frontmatter": .object(frontmatter),
            "resources": .array([
                .object([
                    "uri": .string(uri),
                    "digest": .string("sha256:" + digest),
                    "size": .number(Double(bytes.count)),
                ]),
            ]),
        ])
    }

    /// SKILL.md as `resources/list` describes it.
    var resource: JSONValue {
        .object([
            "uri": .string(uri),
            "name": .string(name),
            "description": .string(description),
            "mimeType": .string("text/markdown"),
            "size": .number(Double(bytes.count)),
        ])
    }

    /// SKILL.md as `resources/read` answers it.
    var contents: JSONValue {
        .object(["uri": .string(uri), "mimeType": .string("text/markdown"), "text": .string(markdown)])
    }

    /// The YAML between the `---` lines that open the file, as a JSON object.
    static func frontmatter(of markdown: String) throws -> [String: JSONValue] {
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else {
            throw SimToolError("A skill opens with YAML frontmatter between two `---` lines.")
        }
        let node: Node?
        do {
            node = try Yams.compose(yaml: lines[1 ..< end].joined(separator: "\n"))
        } catch {
            throw SimToolError("The skill's frontmatter is not YAML: \(error)")
        }
        guard let node, case .object(let object) = try json(node) else {
            throw SimToolError("The skill's frontmatter is not a YAML mapping.")
        }
        return object
    }

    /// Strings, lists and mappings. A plain scalar that YAML reads as anything
    /// else is refused: YAML 1.1 and 1.2 disagree on `yes`, `012` or a date,
    /// and a client that reads it the other way refuses the skill.
    private static func json(_ node: Node) throws -> JSONValue {
        switch node {
        case .scalar(let scalar):
            guard node.tag == Tag(.str) else {
                throw SimToolError("`\(scalar.string)` in a skill's frontmatter is not a string to YAML: put it in quotes.")
            }
            return .string(scalar.string)
        case .sequence(let sequence):
            return .array(try sequence.map(json))
        case .mapping(let mapping):
            var object: [String: JSONValue] = [:]
            for (key, value) in mapping {
                guard case .string(let name) = try json(key) else {
                    throw SimToolError("A key in a skill's frontmatter is not a string.")
                }
                object[name] = try json(value)
            }
            return .object(object)
        default:
            throw SimToolError("A skill's frontmatter cannot use YAML aliases.")
        }
    }
}
