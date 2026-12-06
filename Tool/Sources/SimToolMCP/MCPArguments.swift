import Foundation
import SimToolCore

/// A call's arguments, checked against the tool's parameters on the way in:
/// the same rules whoever declared the tool, and the same words when a call
/// gets one wrong.
///
/// - A key the tool does not take fails, naming the ones it does.
/// - `kebab-case` is read as `camelCase`; `null` counts as absent.
/// - `"3"` is accepted for an integer, and `3.0` prints as `3`.
/// - An object is accepted where `KEY=VALUE` strings are.
public struct MCPArguments: Sendable {
    /// The tool called, for error messages.
    public let tool: String
    /// What the call gave, by parameter name, coerced to its kind: whole
    /// numbers for integers, strings for strings, `[String]` as arrays of
    /// strings, `KEY=VALUE` lists as an object. Defaults are not in it.
    public let values: [String: JSONValue]
    private let defaults: [String: JSONValue]

    /// Checks `given` against `definition`'s parameters. `waitSeconds` is
    /// taken by a long-running tool without being among them.
    public init(_ given: [String: JSONValue], for definition: MCPToolDefinition) throws {
        let parameters = definition.parameters
        var extra: Set<String> = []
        if definition.longRunning { extra.insert(MCPToolDefinition.waitParameter) }
        var coerced: [String: JSONValue] = [:]
        for (key, value) in given {
            let name = Self.camelCase(key)
            if extra.contains(name) {
                if case .null = value { continue }
                coerced[name] = value
                continue
            }
            guard let parameter = parameters.first(where: { $0.name == name }) else {
                let known = (parameters.map(\.name) + extra.sorted()).joined(separator: ", ")
                throw SimToolError("\(definition.name) has no parameter `\(key)`. It takes: \(known.isEmpty ? "nothing" : known).")
            }
            if case .null = value { continue }
            coerced[name] = try Self.coerce(value, for: parameter)
        }
        for parameter in parameters where parameter.required && coerced[parameter.name] == nil {
            throw SimToolError("`\(parameter.name)` is required.")
        }
        self.tool = definition.name
        self.values = coerced
        self.defaults = parameters.reduce(into: [:]) { result, parameter in
            if let value = parameter.defaultValue { result[parameter.name] = value }
        }
    }

    /// Arguments as the tests build them: values already coerced.
    public init(tool: String, values: [String: JSONValue] = [:], defaults: [String: JSONValue] = [:]) {
        self.tool = tool
        self.values = values
        self.defaults = defaults
    }

    /// Whether the call gave `name` — a default does not count.
    public func isGiven(_ name: String) -> Bool { values[name] != nil }

    private func value(_ name: String) -> JSONValue? { values[name] ?? defaults[name] }

    public func string(_ name: String) -> String? { value(name)?.stringValue }

    public func requiredString(_ name: String) throws -> String {
        guard let value = string(name) else { throw SimToolError("`\(name)` is required.") }
        return value
    }

    public func double(_ name: String) -> Double? { value(name)?.doubleValue }

    /// A whole number; a call's `2.5` for an integer parameter failed before this.
    public func int(_ name: String) throws -> Int? {
        guard let number = double(name) else { return nil }
        guard number.rounded() == number, abs(number) < 1e15 else { throw SimToolError("`\(name)` is a whole number, not \(Self.plain(.number(number))).") }
        return Int(number)
    }

    public func bool(_ name: String) -> Bool? { value(name)?.boolValue }

    public func strings(_ name: String) -> [String] {
        value(name)?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    public func numbers(_ name: String) -> [Double] {
        value(name)?.arrayValue?.compactMap(\.doubleValue) ?? []
    }

    public func keyValues(_ name: String) -> [String: String] {
        value(name)?.objectValue?.compactMapValues(\.stringValue) ?? [:]
    }

    /// A `json` parameter as text: an object or array as compact JSON, a string as given.
    public func jsonText(_ name: String) -> String? {
        guard let value = value(name) else { return nil }
        switch value {
        case .string(let text): return text
        case .null: return nil
        default: return (try? JSON.compactEncoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
        }
    }

    // MARK: - Coercion

    private static func coerce(_ value: JSONValue, for parameter: MCPParameter) throws -> JSONValue {
        let name = parameter.name
        let coerced: JSONValue
        switch parameter.kind {
        case .string:
            if value.arrayValue != nil { throw SimToolError("`\(name)` takes one value, not a list.") }
            if value.objectValue != nil { throw SimToolError("`\(name)` is text, not an object.") }
            coerced = .string(plain(value))
        case .integer:
            switch value {
            case .number(let number):
                guard number.rounded() == number else { throw SimToolError("`\(name)` is a whole number, not \(plain(value)).") }
                coerced = .number(number)
            case .string(let text):
                guard let number = Double(text), number.rounded() == number else { throw SimToolError("`\(name)` is a whole number, not \"\(text)\".") }
                coerced = .number(number)
            default:
                throw SimToolError("`\(name)` is a whole number.")
            }
        case .number:
            switch value {
            case .number: coerced = value
            case .string(let text):
                guard let number = Double(text) else { throw SimToolError("`\(name)` is a number, not \"\(text)\".") }
                coerced = .number(number)
            default:
                throw SimToolError("`\(name)` is a number.")
            }
        case .boolean:
            if let bool = value.boolValue {
                coerced = .bool(bool)
            } else if let text = value.stringValue?.lowercased(), ["true", "false"].contains(text) {
                coerced = .bool(text == "true")
            } else {
                throw SimToolError("`\(name)` is true or false.")
            }
        case .strings:
            coerced = .array(try items(value, name: name).map { .string(plain($0)) })
        case .numbers:
            coerced = .array(try items(value, name: name).map { item in
                switch item {
                case .number: return item
                case .string(let text):
                    guard let number = Double(text) else { throw SimToolError("`\(name)` takes numbers, not \"\(text)\".") }
                    return .number(number)
                default: throw SimToolError("`\(name)` takes numbers.")
                }
            })
        case .keyValues:
            if let object = value.objectValue {
                coerced = .object(object.mapValues { .string(plain($0)) })
            } else {
                var pairs: [String: JSONValue] = [:]
                for item in try items(value, name: name) {
                    let text = plain(item)
                    guard let separator = text.firstIndex(of: "="), separator != text.startIndex else {
                        throw SimToolError("`\(name)` takes KEY=VALUE entries or an object, not \"\(text)\".")
                    }
                    pairs[String(text[..<separator])] = .string(String(text[text.index(after: separator)...]))
                }
                coerced = .object(pairs)
            }
        case .json:
            coerced = value
        }
        if let allowed = parameter.choices, let text = coerced.stringValue, !allowed.contains(text) {
            throw SimToolError("`\(name)` is one of: \(allowed.joined(separator: ", ")) — not \"\(text)\".")
        }
        return coerced
    }

    /// A list parameter's items: an array as it is, an object as its
    /// `KEY=VALUE` pairs, one value as a list of one.
    private static func items(_ value: JSONValue, name: String) throws -> [JSONValue] {
        if let array = value.arrayValue { return array }
        if let object = value.objectValue {
            return object.keys.sorted().map { .string("\($0)=\(object[$0].map(plain) ?? "")") }
        }
        return [value]
    }

    /// A scalar as a person would write it: 3, not 3.0.
    public static func plain(_ value: JSONValue) -> String {
        switch value {
        case .string(let text): return text
        case .number(let number):
            return number.rounded() == number && abs(number) < 1e15 ? String(Int(number)) : String(number)
        case .bool(let bool): return bool ? "true" : "false"
        case .null: return ""
        case .object, .array:
            return (try? JSON.compactEncoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }

    /// `start-x` and `start_x` as `startX`.
    static func camelCase(_ text: String) -> String {
        let parts = text.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        guard parts.count > 1 else { return text }
        return parts[0] + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }
}
