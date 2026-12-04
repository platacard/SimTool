import Foundation
import SimToolCore
import SimToolOperations

/// One parameter of a tool: what `tools/list` says of it, and how a call's
/// value for it is read (`MCPArguments`).
public struct MCPParameter: Sendable {
    public enum Kind: Sendable {
        case string, integer, number, boolean
        /// A list of strings; one value reads as a list of one.
        case strings
        case numbers
        /// `KEY=VALUE` pairs, given as an object or as `["K=V"]`.
        case keyValues
        /// A JSON object, an array or a string — a mock's body.
        case json
    }

    public var name: String
    public var kind: Kind
    public var help: String
    public var required = false
    public var defaultValue: JSONValue?
    public var choices: [String]?
    /// What the project fills in when the call leaves this out, said in the
    /// description: "This project's: iPhone 17 Pro."
    public var projectHelp: (@Sendable (ProjectContext) -> String?)?
    /// The values the project allows — its launch profiles, its deeplinks.
    public var projectChoices: (@Sendable (ProjectContext) -> [String]?)?

    public init(
        name: String,
        kind: Kind,
        help: String,
        required: Bool = false,
        defaultValue: JSONValue? = nil,
        choices: [String]? = nil,
        projectHelp: (@Sendable (ProjectContext) -> String?)? = nil,
        projectChoices: (@Sendable (ProjectContext) -> [String]?)? = nil
    ) {
        self.name = name
        self.kind = kind
        self.help = help
        self.required = required
        self.defaultValue = defaultValue
        self.choices = choices
        self.projectHelp = projectHelp
        self.projectChoices = projectChoices
    }

    // MARK: - Builders

    public static func string(_ name: String, _ help: String, required: Bool = false, default value: String? = nil) -> MCPParameter {
        MCPParameter(name: name, kind: .string, help: help, required: required, defaultValue: value.map { .string($0) })
    }

    public static func integer(_ name: String, _ help: String, required: Bool = false, default value: Int? = nil) -> MCPParameter {
        MCPParameter(name: name, kind: .integer, help: help, required: required, defaultValue: value.map { .number(Double($0)) })
    }

    public static func number(_ name: String, _ help: String, required: Bool = false, default value: Double? = nil) -> MCPParameter {
        MCPParameter(name: name, kind: .number, help: help, required: required, defaultValue: value.map { .number($0) })
    }

    /// A true/false switch; `default` is what an absent one means.
    public static func flag(_ name: String, _ help: String, default value: Bool? = nil) -> MCPParameter {
        MCPParameter(name: name, kind: .boolean, help: help, defaultValue: value.map { .bool($0) })
    }

    public static func choice(_ name: String, _ help: String, _ choices: [String], required: Bool = false, default value: String? = nil) -> MCPParameter {
        MCPParameter(name: name, kind: .string, help: help, required: required, defaultValue: value.map { .string($0) }, choices: choices)
    }

    public static func strings(_ name: String, _ help: String) -> MCPParameter {
        MCPParameter(name: name, kind: .strings, help: help)
    }

    public static func numbers(_ name: String, _ help: String) -> MCPParameter {
        MCPParameter(name: name, kind: .numbers, help: help)
    }

    public static func keyValues(_ name: String, _ help: String) -> MCPParameter {
        MCPParameter(name: name, kind: .keyValues, help: help)
    }

    public static func json(_ name: String, _ help: String, required: Bool = false) -> MCPParameter {
        MCPParameter(name: name, kind: .json, help: help, required: required)
    }

    // MARK: - Parameters every area shares

    /// `device`: a simulator or a physical device, defaulting to the project's.
    public static var device: MCPParameter {
        MCPParameter(
            name: "device",
            kind: .string,
            help: "Simulator UDID or name, or a physical iPhone or iPad's (devices lists them). Without it: the project's simulator, else the booted one.",
            projectHelp: { project in project.config.map { "This project's: \($0.simulator)." } }
        )
    }

    /// What `app` defaults to when a call leaves it out.
    public enum AppDefault: Sendable {
        case none
        /// The project's own app.
        case projectBundleId
    }

    /// `app`: a bundle id, by default the project's own.
    public static func app(default appDefault: AppDefault = .none, emptyMeansAll: Bool = false, help: String = "Bundle id or subsystem prefix.") -> MCPParameter {
        MCPParameter(
            name: "app",
            kind: .string,
            help: help,
            projectHelp: { project in
                guard appDefault == .projectBundleId, let config = project.config else { return nil }
                return "Defaults to this project's app, \(config.bundleId)" + (emptyMeansAll ? "; pass \"\" for every process." : ".")
            }
        )
    }

    /// `server`, `host` and `port`: which SimTool server a tool talks to,
    /// by default the project's own (`ServerTarget`).
    public static var server: MCPParameter {
        MCPParameter(
            name: "server",
            kind: .string,
            help: "SimTool server URL, for example http://127.0.0.1:3200.",
            projectHelp: { project in project.server.map { "Defaults to this project's running server, \($0.url)." } }
        )
    }

    public static var host: MCPParameter {
        MCPParameter(name: "host", kind: .string, help: "SimTool server host, with `port`, in place of `server`.")
    }

    public static var port: MCPParameter {
        MCPParameter(name: "port", kind: .integer, help: "SimTool server port, with `host`, in place of `server`.")
    }

    // MARK: - Schema

    /// The parameter as a JSON Schema property.
    func schema(project: ProjectContext) -> JSONValue {
        var value: [String: JSONValue]
        switch kind {
        case .string: value = ["type": .string("string")]
        case .integer: value = ["type": .string("integer")]
        case .number: value = ["type": .string("number")]
        case .boolean: value = ["type": .string("boolean")]
        case .strings: value = ["type": .string("array"), "items": .object(["type": .string("string")])]
        case .numbers: value = ["type": .string("array"), "items": .object(["type": .string("number")])]
        case .keyValues:
            value = ["anyOf": .array([
                .object(["type": .string("object"), "additionalProperties": .object(["type": .string("string")])]),
                .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
            ])]
        case .json:
            value = ["anyOf": .array([
                .object(["type": .string("object")]),
                .object(["type": .string("array")]),
                .object(["type": .string("string")]),
            ])]
        }
        var description = help
        if let note = projectHelp?(project), !note.isEmpty {
            description += (description.isEmpty ? "" : " ") + note
        }
        if let allowed = projectChoices?(project).flatMap({ $0.isEmpty ? nil : $0 }) ?? choices {
            let values = JSONValue.array(allowed.map { .string($0) })
            if case .strings = kind {
                value["items"] = .object(["type": .string("string"), "enum": values])
            } else {
                value["enum"] = values
            }
        }
        if let defaultValue { value["default"] = defaultValue }
        if !description.isEmpty { value["description"] = .string(description) }
        return .object(value)
    }
}
