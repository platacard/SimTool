import Foundation

public struct DescriptorPoolError: Error, CustomStringConvertible, LocalizedError {
    public let message: String
    public var description: String { message }
    public var errorDescription: String? { message }
}

public enum FieldType: Int {
    case double = 1, float, int64, uint64, int32, fixed64, fixed32, bool, string, group, message, bytes
    case uint32, `enum`, sfixed32, sfixed64, sint32, sint64

    /// Whether a repeated field of this type can use the packed encoding.
    public var isPackable: Bool {
        switch self {
        case .string, .group, .message, .bytes: return false
        default: return true
        }
    }
}

public enum FieldLabel: Int {
    case optional = 1, required, repeated
}

public final class FieldDescriptor {
    public let name: String
    public let jsonName: String
    public let number: Int
    public let label: FieldLabel
    public let type: FieldType
    /// Full name of the message or enum type (no leading dot), empty for scalars.
    public let typeName: String
    public let defaultValue: String?
    /// Raw bytes of the field's `FieldOptions` (custom extension values live here).
    public let options: Data
    public let oneofIndex: Int?
    public let proto3Optional: Bool
    /// The explicit `[packed = ...]` option, if any.
    public let packedOption: Bool?
    /// `proto2`, `proto3` or `editions`.
    public let syntax: String

    init(name: String, jsonName: String, number: Int, label: FieldLabel, type: FieldType, typeName: String,
         defaultValue: String?, options: Data, oneofIndex: Int?, proto3Optional: Bool, packedOption: Bool?, syntax: String) {
        self.name = name
        self.jsonName = jsonName
        self.number = number
        self.label = label
        self.type = type
        self.typeName = typeName
        self.defaultValue = defaultValue
        self.options = options
        self.oneofIndex = oneofIndex
        self.proto3Optional = proto3Optional
        self.packedOption = packedOption
        self.syntax = syntax
    }

    public var isRepeated: Bool { label == .repeated }

    /// Whether the wire format of this repeated field is packed by default or by option.
    public var isPacked: Bool {
        guard isRepeated, type.isPackable else { return false }
        if let packedOption { return packedOption }
        return syntax != "proto2"
    }

    /// proto3 scalars without `optional`/oneof: a default value is not written.
    public var hasImplicitPresence: Bool {
        syntax == "proto3" && !isRepeated && type != .message && type != .group && oneofIndex == nil && !proto3Optional
    }
}

public final class MessageDescriptor {
    public let fullName: String
    public let name: String
    /// Fields in declaration order.
    public let fields: [FieldDescriptor]
    public let oneofNames: [String]
    public let isMapEntry: Bool
    public let options: Data
    public let syntax: String
    private let byNumber: [Int: Int]
    private let byJSONName: [String: Int]
    private let byName: [String: Int]

    init(fullName: String, name: String, fields: [FieldDescriptor], oneofNames: [String], isMapEntry: Bool, options: Data, syntax: String) {
        self.fullName = fullName
        self.name = name
        self.fields = fields
        self.oneofNames = oneofNames
        self.isMapEntry = isMapEntry
        self.options = options
        self.syntax = syntax
        var n: [Int: Int] = [:], j: [String: Int] = [:], p: [String: Int] = [:]
        for (i, f) in fields.enumerated() {
            if n[f.number] == nil { n[f.number] = i }
            if j[f.jsonName] == nil { j[f.jsonName] = i }
            if p[f.name] == nil { p[f.name] = i }
        }
        byNumber = n
        byJSONName = j
        byName = p
    }

    public func field(number: Int) -> FieldDescriptor? { byNumber[number].map { fields[$0] } }
    /// Looks a field up by its JSON name first, then by its proto name.
    public func field(jsonOrProtoName key: String) -> FieldDescriptor? {
        if let i = byJSONName[key] { return fields[i] }
        if let i = byName[key] { return fields[i] }
        return nil
    }
}

public final class EnumDescriptor {
    public let fullName: String
    public let values: [(name: String, number: Int)]
    private let byName: [String: Int]
    private let byNumber: [Int: String]

    init(fullName: String, values: [(name: String, number: Int)]) {
        self.fullName = fullName
        self.values = values
        var n: [String: Int] = [:], m: [Int: String] = [:]
        for v in values {
            if n[v.name] == nil { n[v.name] = v.number }
            if m[v.number] == nil { m[v.number] = v.name }
        }
        byName = n
        byNumber = m
    }

    public func number(forName name: String) -> Int? { byName[name] }
    public func name(forNumber number: Int) -> String? { byNumber[number] }
}

public final class MethodDescriptor {
    /// The gRPC `:path`, `/pkg.Service/Method`.
    public let path: String
    public let name: String
    public let serviceFullName: String
    public let inputType: String
    public let outputType: String
    public let clientStreaming: Bool
    public let serverStreaming: Bool
    /// Raw bytes of the method's `MethodOptions`.
    public let options: Data

    init(path: String, name: String, serviceFullName: String, inputType: String, outputType: String,
         clientStreaming: Bool, serverStreaming: Bool, options: Data) {
        self.path = path
        self.name = name
        self.serviceFullName = serviceFullName
        self.inputType = inputType
        self.outputType = outputType
        self.clientStreaming = clientStreaming
        self.serverStreaming = serverStreaming
        self.options = options
    }
}

/// Immutable index of the messages, enums, methods and extensions of one or more descriptor sets.
/// Safe to read from several threads after `init`.
public final class DescriptorPool {
    public private(set) var warnings: [String] = []
    private var messages: [String: MessageDescriptor] = [:]
    private var enums: [String: EnumDescriptor] = [:]
    private var methodsByPath: [String: MethodDescriptor] = [:]
    private var methodOrder: [MethodDescriptor] = []
    private var extensions: [String: (extendee: String, number: Int)] = [:]

    public var messageCount: Int { messages.count }
    public var methodCount: Int { methodOrder.count }

    /// Parses `FileDescriptorSet` blobs (a Buf image works too: unknown fields are ignored).
    /// A file already seen with the same name and identical bytes is skipped silently; any other
    /// repeated full name keeps the first definition and adds a warning.
    public init(descriptorSets: [Data]) throws {
        var seenFiles: [String: [UInt8]] = [:]
        for set in descriptorSets {
            var reader = ProtoReader(set)
            do {
                while let (number, value) = try reader.next() {
                    guard number == 1, case .bytes(let range) = value else { continue }
                    let fileReader = reader.sub(range)
                    let fileName = try Self.fileName(fileReader)
                    let fileBytes = Array(reader.bytes[range])
                    if let previous = seenFiles[fileName], previous == fileBytes { continue }
                    if seenFiles[fileName] == nil { seenFiles[fileName] = fileBytes }
                    try addFile(fileReader)
                }
            } catch let error as ProtoWireError {
                throw DescriptorPoolError(message: "malformed descriptor set: \(error.message)")
            }
        }
    }

    public func message(_ fullName: String) -> MessageDescriptor? { messages[fullName] }
    public func enumType(_ fullName: String) -> EnumDescriptor? { enums[fullName] }
    public func method(path: String) -> MethodDescriptor? { methodsByPath[path] }

    /// Methods whose path matches `glob` entirely; `*` matches any run of characters, the rest is literal.
    public func methods(matching glob: String) -> [MethodDescriptor] {
        let pattern = Array(glob.utf8)
        return methodOrder.filter { Self.globMatches(pattern, Array($0.path.utf8)) }
    }

    public func extensionDeclaration(_ fullName: String) -> (extendee: String, number: Int)? { extensions[fullName] }

    static func globMatches(_ pattern: [UInt8], _ text: [UInt8]) -> Bool {
        var p = 0, t = 0
        var starP = -1, starT = 0
        while t < text.count {
            if p < pattern.count, pattern[p] == UInt8(ascii: "*") {
                starP = p
                starT = t
                p += 1
            } else if p < pattern.count, pattern[p] == text[t] {
                p += 1
                t += 1
            } else if starP >= 0 {
                starT += 1
                t = starT
                p = starP + 1
            } else {
                return false
            }
        }
        while p < pattern.count, pattern[p] == UInt8(ascii: "*") { p += 1 }
        return p == pattern.count
    }

    // MARK: Parsing

    private static func fileName(_ file: ProtoReader) throws -> String {
        var r = file
        while let (n, v) = try r.next() {
            if n == 1, case .bytes(let range) = v { return r.string(range) }
        }
        return ""
    }

    private static func varint(_ v: ProtoWireValue) -> UInt64? {
        if case .varint(let x) = v { return x }
        return nil
    }

    private func addFile(_ file: ProtoReader) throws {
        var r = file
        var package = ""
        var syntaxField = ""
        var messageRanges: [Range<Int>] = []
        var enumRanges: [Range<Int>] = []
        var serviceRanges: [Range<Int>] = []
        var extensionRanges: [Range<Int>] = []
        while let (n, v) = try r.next() {
            guard case .bytes(let range) = v else { continue }
            switch n {
            case 2: package = r.string(range)
            case 4: messageRanges.append(range)
            case 5: enumRanges.append(range)
            case 6: serviceRanges.append(range)
            case 7: extensionRanges.append(range)
            case 12: syntaxField = r.string(range)
            default: break
            }
        }
        let syntax = syntaxField.isEmpty ? "proto2" : syntaxField
        let scope = package
        for range in messageRanges { try addMessage(r.sub(range), scope: scope, syntax: syntax, depth: 0) }
        for range in enumRanges { try addEnum(r.sub(range), scope: scope) }
        for range in extensionRanges { try addExtension(r.sub(range), scope: scope) }
        for range in serviceRanges { try addService(r.sub(range), package: package) }
    }

    private static func qualified(_ scope: String, _ name: String) -> String {
        scope.isEmpty ? name : scope + "." + name
    }

    private static func stripDot(_ name: String) -> String {
        name.hasPrefix(".") ? String(name.dropFirst()) : name
    }

    private func addMessage(_ message: ProtoReader, scope: String, syntax: String, depth: Int) throws {
        guard depth <= 64 else { throw DescriptorPoolError(message: "descriptor messages nested too deeply") }
        var r = message
        var name = ""
        var fieldRanges: [Range<Int>] = []
        var nestedRanges: [Range<Int>] = []
        var enumRanges: [Range<Int>] = []
        var extensionRanges: [Range<Int>] = []
        var oneofRanges: [Range<Int>] = []
        var options = Data()
        var isMapEntry = false
        while let (n, v) = try r.next() {
            guard case .bytes(let range) = v else { continue }
            switch n {
            case 1: name = r.string(range)
            case 2: fieldRanges.append(range)
            case 3: nestedRanges.append(range)
            case 4: enumRanges.append(range)
            case 6: extensionRanges.append(range)
            case 7:
                options = r.data(range)
                var o = r.sub(range)
                while let (on, ov) = try o.next() {
                    if on == 7, let x = Self.varint(ov) { isMapEntry = x != 0 }
                }
            case 8: oneofRanges.append(range)
            default: break
            }
        }
        let fullName = Self.qualified(scope, name)
        if messages[fullName] != nil {
            warnings.append("duplicate message \(fullName) ignored")
            return
        }
        var fields: [FieldDescriptor] = []
        for range in fieldRanges {
            if let f = try Self.parseField(r.sub(range), syntax: syntax) { fields.append(f.field) }
        }
        var oneofNames: [String] = []
        for range in oneofRanges {
            var o = r.sub(range)
            var oneofName = ""
            while let (on, ov) = try o.next() {
                if on == 1, case .bytes(let nr) = ov { oneofName = o.string(nr) }
            }
            oneofNames.append(oneofName)
        }
        messages[fullName] = MessageDescriptor(fullName: fullName, name: name, fields: fields, oneofNames: oneofNames,
                                                isMapEntry: isMapEntry, options: options, syntax: syntax)
        for range in nestedRanges { try addMessage(r.sub(range), scope: fullName, syntax: syntax, depth: depth + 1) }
        for range in enumRanges { try addEnum(r.sub(range), scope: fullName) }
        for range in extensionRanges { try addExtension(r.sub(range), scope: fullName) }
    }

    private static func parseField(_ field: ProtoReader, syntax: String) throws -> (field: FieldDescriptor, extendee: String)? {
        var r = field
        var name = "", jsonName: String?, typeName = "", extendee = ""
        var number = 0, label = FieldLabel.optional, typeRaw = 0
        var defaultValue: String?
        var options = Data()
        var oneofIndex: Int?
        var proto3Optional = false
        var packed: Bool?
        while let (n, v) = try r.next() {
            switch (n, v) {
            case (1, .bytes(let range)): name = r.string(range)
            case (2, .bytes(let range)): extendee = stripDot(r.string(range))
            case (3, .varint(let x)): number = Int(truncatingIfNeeded: x)
            case (4, .varint(let x)): label = FieldLabel(rawValue: Int(truncatingIfNeeded: x)) ?? .optional
            case (5, .varint(let x)): typeRaw = Int(truncatingIfNeeded: x)
            case (6, .bytes(let range)): typeName = stripDot(r.string(range))
            case (7, .bytes(let range)): defaultValue = r.string(range)
            case (8, .bytes(let range)):
                options = r.data(range)
                var o = r.sub(range)
                while let (on, ov) = try o.next() {
                    if on == 2, let x = varint(ov) { packed = x != 0 }
                }
            case (9, .varint(let x)): oneofIndex = Int(truncatingIfNeeded: x)
            case (10, .bytes(let range)): jsonName = r.string(range)
            case (17, .varint(let x)): proto3Optional = x != 0
            default: break
            }
        }
        guard let type = FieldType(rawValue: typeRaw), number > 0 else { return nil }
        let json = (jsonName?.isEmpty == false ? jsonName : nil) ?? defaultJSONName(name)
        let descriptor = FieldDescriptor(name: name, jsonName: json, number: number, label: label, type: type, typeName: typeName,
                                         defaultValue: defaultValue, options: options, oneofIndex: oneofIndex,
                                         proto3Optional: proto3Optional, packedOption: packed, syntax: syntax)
        return (descriptor, extendee)
    }

    /// protoc's lowerCamelCase: drop underscores and upper-case the letter after each.
    static func defaultJSONName(_ name: String) -> String {
        var out = ""
        var capitalizeNext = false
        for ch in name {
            if ch == "_" {
                capitalizeNext = true
            } else if capitalizeNext {
                out.append(contentsOf: ch.uppercased())
                capitalizeNext = false
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private func addEnum(_ enumReader: ProtoReader, scope: String) throws {
        var r = enumReader
        var name = ""
        var valueRanges: [Range<Int>] = []
        while let (n, v) = try r.next() {
            guard case .bytes(let range) = v else { continue }
            if n == 1 { name = r.string(range) } else if n == 2 { valueRanges.append(range) }
        }
        let fullName = Self.qualified(scope, name)
        if enums[fullName] != nil {
            warnings.append("duplicate enum \(fullName) ignored")
            return
        }
        var values: [(name: String, number: Int)] = []
        for range in valueRanges {
            var vr = r.sub(range)
            var valueName = ""
            var number = 0
            while let (n, v) = try vr.next() {
                switch (n, v) {
                case (1, .bytes(let nr)): valueName = vr.string(nr)
                case (2, .varint(let x)): number = Int(Int32(truncatingIfNeeded: x))
                default: break
                }
            }
            values.append((valueName, number))
        }
        enums[fullName] = EnumDescriptor(fullName: fullName, values: values)
    }

    private func addExtension(_ field: ProtoReader, scope: String) throws {
        guard let parsed = try Self.parseField(field, syntax: "proto2") else { return }
        let fullName = Self.qualified(scope, parsed.field.name)
        if extensions[fullName] != nil {
            warnings.append("duplicate extension \(fullName) ignored")
            return
        }
        extensions[fullName] = (parsed.extendee, parsed.field.number)
    }

    private func addService(_ service: ProtoReader, package: String) throws {
        var r = service
        var name = ""
        var methodRanges: [Range<Int>] = []
        while let (n, v) = try r.next() {
            guard case .bytes(let range) = v else { continue }
            if n == 1 { name = r.string(range) } else if n == 2 { methodRanges.append(range) }
        }
        let serviceName = Self.qualified(package, name)
        for range in methodRanges {
            var m = r.sub(range)
            var methodName = "", input = "", output = ""
            var client = false, server = false
            var options = Data()
            while let (n, v) = try m.next() {
                switch (n, v) {
                case (1, .bytes(let br)): methodName = m.string(br)
                case (2, .bytes(let br)): input = Self.stripDot(m.string(br))
                case (3, .bytes(let br)): output = Self.stripDot(m.string(br))
                case (4, .bytes(let br)): options = m.data(br)
                case (5, .varint(let x)): client = x != 0
                case (6, .varint(let x)): server = x != 0
                default: break
                }
            }
            let path = "/\(serviceName)/\(methodName)"
            if methodsByPath[path] != nil {
                warnings.append("duplicate method \(path) ignored")
                continue
            }
            let descriptor = MethodDescriptor(path: path, name: methodName, serviceFullName: serviceName, inputType: input,
                                              outputType: output, clientStreaming: client, serverStreaming: server, options: options)
            methodsByPath[path] = descriptor
            methodOrder.append(descriptor)
        }
    }
}
