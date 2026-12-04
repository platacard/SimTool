import ArgumentParser
import Foundation
import SimToolCore

/// The CLI's command tree as data, for `simtool mcp` to turn into tools: what
/// `--help` says, read from ArgumentParser's own description of the tree
/// (`_dumpHelp()`, the `--experimental-dump-help` JSON), plus the Swift type
/// of each option, which that description does not carry and a JSON Schema
/// needs — a coordinate is a number, not a string. Nothing here is written
/// by hand per command: a new option or a reworded help reaches the tools
/// with the next build.
struct IntrospectedCommand: Equatable {
    var path: [String]
    var abstract: String
    var discussion: String
    var shouldDisplay: Bool
    var parameters: [CommandParameter]
    var subcommands: [IntrospectedCommand]

    /// `--json` is how a tool call gets output it can hand back as data.
    var takesJSON: Bool { parameters.contains { $0.cliName == "json" } }
}

/// One argument of a command, as a tool parameter.
struct CommandParameter: Equatable {
    enum Kind: Equatable {
        case flag
        case option
        case positional
        /// Everything after `--` (`app launch`'s launch arguments).
        case postTerminator
    }

    enum ValueType: String, Equatable {
        case string, integer, number, boolean
    }

    /// The JSON property name: the long option or the positional's name, in camelCase.
    var name: String
    /// The long option's name without dashes; nil for a positional.
    var cliName: String?
    var kind: Kind
    var valueType: ValueType
    var isRepeating: Bool
    var isOptional: Bool
    var isHidden: Bool
    var defaultValue: String?
    var allowedValues: [String]?
    var help: String
}

enum CommandIntrospection {
    /// The whole tree below `root`, read once.
    static func tree(of root: ParsableCommand.Type = SimTool.self) throws -> IntrospectedCommand {
        let dump = try JSONDecoder().decode(DumpedTool.self, from: Data(root._dumpHelp().utf8))
        return command(dump.command, type: root, path: [])
    }

    /// The command at `path` (`["input", "tap"]`), or nil when there is none.
    static func command(at path: [String], in tree: IntrospectedCommand) -> IntrospectedCommand? {
        guard let first = path.first else { return tree }
        guard let next = tree.subcommands.first(where: { $0.path.last == first }) else { return nil }
        return command(at: Array(path.dropFirst()), in: next)
    }

    /// Every command that runs something: the leaves of the tree.
    static func leaves(of tree: IntrospectedCommand) -> [IntrospectedCommand] {
        tree.subcommands.isEmpty ? [tree] : tree.subcommands.flatMap(leaves)
    }

    private static func command(_ dumped: DumpedCommand, type: ParsableCommand.Type, path: [String]) -> IntrospectedCommand {
        let arguments = (dumped.arguments ?? []).filter { !Self.isBuiltIn($0) }
        // The dump lists a command's arguments in the order ArgumentParser
        // reads its properties, which is the order Mirror walks them; a
        // count that does not agree (a flag declared through EnumerableFlag
        // makes several) leaves the types to the dump's kinds.
        let types = Self.valueTypes(of: type)
        let typed = types.count == arguments.count
        let parameters = arguments.enumerated().map { index, argument in
            Self.parameter(argument, valueType: typed ? types[index] : nil)
        }
        let children = type.configuration.subcommands
        let subcommands: [IntrospectedCommand] = (dumped.subcommands ?? []).compactMap { sub in
            guard let subType = children.first(where: { $0._commandName == sub.commandName }) else { return nil }
            return command(sub, type: subType, path: path + [sub.commandName])
        }
        return IntrospectedCommand(
            path: path,
            abstract: dumped.abstract ?? "",
            discussion: dumped.discussion ?? "",
            shouldDisplay: dumped.shouldDisplay ?? true,
            parameters: parameters,
            subcommands: subcommands
        )
    }

    /// `--help`, `-h` and `--version`, which ArgumentParser adds to every command.
    private static func isBuiltIn(_ argument: DumpedArgument) -> Bool {
        let names = Set((argument.names ?? []).map(\.name))
        return argument.kind == "flag" && (names == ["help", "h"] || names == ["help"] || names == ["version"])
    }

    private static func parameter(_ argument: DumpedArgument, valueType: CommandParameter.ValueType?) -> CommandParameter {
        let kind: CommandParameter.Kind = switch argument.kind {
        case "flag": .flag
        case "positional": argument.parsingStrategy == "postTerminator" ? .postTerminator : .positional
        default: .option
        }
        let long = argument.preferredName.flatMap { $0.kind == "short" ? nil : $0.name }
            ?? (argument.names ?? []).first { $0.kind != "short" }?.name
        let cliName = kind == .positional || kind == .postTerminator ? nil : (long ?? argument.valueName)
        let source = cliName ?? argument.valueName ?? "value"
        let help = [argument.abstract, argument.discussion].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " ")
        return CommandParameter(
            name: camelCase(source),
            cliName: cliName,
            kind: kind,
            valueType: kind == .flag ? .boolean : (valueType ?? .string),
            isRepeating: argument.isRepeating ?? false,
            isOptional: argument.isOptional ?? true,
            isHidden: !(argument.shouldDisplay ?? true),
            defaultValue: argument.defaultValue,
            allowedValues: argument.allValues?.isEmpty == false ? argument.allValues : nil,
            help: help
        )
    }

    /// `start-x` → `startX`.
    static func camelCase(_ kebab: String) -> String {
        let parts = kebab.split(separator: "-")
        guard let first = parts.first else { return kebab }
        return String(first) + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    /// The value type of each argument `type` declares, in declaration order,
    /// with option groups expanded where they stand — as ArgumentParser
    /// builds its argument set.
    static func valueTypes(of type: ParsableArguments.Type) -> [CommandParameter.ValueType] {
        Mirror(reflecting: type.init()).children.flatMap { child -> [CommandParameter.ValueType] in
            guard child.label != nil else { return [] }
            if let group = child.value as? IntrospectableOptionGroup {
                return valueTypes(of: Swift.type(of: group).groupType)
            }
            if let argument = child.value as? IntrospectableArgument {
                return [classify(argument.introspectedValueType)]
            }
            return []
        }
    }

    static func classify(_ type: Any.Type) -> CommandParameter.ValueType {
        var type = type
        while true {
            if let optional = type as? IntrospectableOptional.Type { type = optional.wrappedType; continue }
            if let array = type as? IntrospectableArray.Type { type = array.elementType; continue }
            break
        }
        switch type {
        case is Double.Type, is Float.Type: return .number
        case is Int.Type, is Int32.Type, is Int64.Type, is UInt.Type, is UInt16.Type, is UInt32.Type, is UInt8.Type: return .integer
        case is Bool.Type: return .boolean
        default: return .string
        }
    }
}

// MARK: - Reading the property wrappers

protocol IntrospectableArgument {
    var introspectedValueType: Any.Type { get }
}

extension Option: IntrospectableArgument {
    var introspectedValueType: Any.Type { Value.self }
}

extension Argument: IntrospectableArgument {
    var introspectedValueType: Any.Type { Value.self }
}

extension Flag: IntrospectableArgument {
    var introspectedValueType: Any.Type { Value.self }
}

protocol IntrospectableOptionGroup {
    static var groupType: ParsableArguments.Type { get }
}

extension OptionGroup: IntrospectableOptionGroup {
    static var groupType: ParsableArguments.Type { Value.self }
}

protocol IntrospectableOptional {
    static var wrappedType: Any.Type { get }
}

extension Optional: IntrospectableOptional {
    static var wrappedType: Any.Type { Wrapped.self }
}

protocol IntrospectableArray {
    static var elementType: Any.Type { get }
}

extension Array: IntrospectableArray {
    static var elementType: Any.Type { Element.self }
}

// MARK: - The dump's shape (ArgumentParser's ToolInfoV0, the fields used here)

private struct DumpedTool: Decodable {
    var command: DumpedCommand
}

private struct DumpedCommand: Decodable {
    var commandName: String
    var abstract: String?
    var discussion: String?
    var shouldDisplay: Bool?
    var subcommands: [DumpedCommand]?
    var arguments: [DumpedArgument]?
}

private struct DumpedArgument: Decodable {
    struct Name: Decodable {
        var kind: String
        var name: String
    }

    var kind: String
    var shouldDisplay: Bool?
    var isOptional: Bool?
    var isRepeating: Bool?
    var parsingStrategy: String?
    var names: [Name]?
    var preferredName: Name?
    var valueName: String?
    var defaultValue: String?
    var allValues: [String]?
    var abstract: String?
    var discussion: String?
}
