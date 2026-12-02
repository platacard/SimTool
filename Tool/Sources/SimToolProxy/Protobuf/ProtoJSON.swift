import Foundation

public struct ProtoJSONError: Error, CustomStringConvertible, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}

/// proto3 JSON mapping, driven by a `DescriptorPool`.
public enum ProtoJSON {
    public static let maxDepth = 64
    public static let redactedText = "<redacted>"

    public struct DecodeOptions {
        /// Fields, messages and methods marked by custom options are replaced by `"<redacted>"`.
        public var redaction: SensitiveOptions?
        /// Values of object members whose JSON key matches are replaced by `"<redacted>"`.
        public var keyRedaction: ((String) -> Bool)?

        public init(redaction: SensitiveOptions? = nil, keyRedaction: ((String) -> Bool)? = nil) {
            self.redaction = redaction
            self.keyRedaction = keyRedaction
        }
    }

    /// Binary protobuf to JSON. Only what is on the wire is emitted; members follow field declaration
    /// order, then `"#unknown"` holds fields the descriptor does not know.
    public static func decode(_ bytes: Data, messageType: String, pool: DescriptorPool,
                              options: DecodeOptions = DecodeOptions()) throws -> ProtoJSONValue {
        guard let descriptor = pool.message(messageType) else {
            throw ProtoJSONError("unknown message type \(messageType)")
        }
        let decoder = ProtoJSONDecoder(pool: pool, redaction: options.redaction)
        let value: ProtoJSONValue
        do {
            value = try decoder.message(descriptor, ProtoReader(bytes), depth: 0)
        } catch let error as ProtoWireError {
            throw ProtoJSONError("malformed protobuf: \(error.message)")
        }
        if let isSensitive = options.keyRedaction {
            return value.redactingKeys(where: isSensitive, replacement: redactedText)
        }
        return value
    }

    /// JSON to canonical binary protobuf (fields in ascending number order).
    public static func encode(_ json: ProtoJSONValue, messageType: String, pool: DescriptorPool,
                              path: String = "body") throws -> Data {
        guard let descriptor = pool.message(messageType) else {
            throw ProtoJSONError("\(path): unknown message type \(messageType)")
        }
        let encoder = ProtoJSONEncoder(pool: pool)
        return Data(try encoder.message(json, descriptor, path: path, depth: 0))
    }
}

/// Accumulates object members, a repeated key replacing the earlier value in place.
private struct OrderedMembers {
    var members: [(key: String, value: ProtoJSONValue)] = []
    private var index: [String: Int] = [:]

    mutating func set(_ key: String, _ value: ProtoJSONValue) {
        if let i = index[key] {
            members[i].value = value
        } else {
            index[key] = members.count
            members.append((key, value))
        }
    }
}

struct ProtoJSONDecoder {
    let pool: DescriptorPool
    let redaction: SensitiveOptions?

    private var redacted: ProtoJSONValue { .string(ProtoJSON.redactedText) }

    func message(_ descriptor: MessageDescriptor, _ reader: ProtoReader, depth: Int) throws -> ProtoJSONValue {
        guard depth <= ProtoJSON.maxDepth else { throw ProtoJSONError("message nesting exceeds \(ProtoJSON.maxDepth) levels") }
        if redaction?.isSensitive(message: descriptor) == true { return redacted }
        if descriptor.fullName.hasPrefix(WellKnown.prefix), let value = try wellKnown(descriptor, reader, depth: depth) {
            return value
        }
        return try generic(descriptor, reader, depth: depth)
    }

    // MARK: Generic messages

    private func accepts(_ field: FieldDescriptor, _ value: ProtoWireValue) -> Bool {
        switch value {
        case .bytes:
            return field.type == .string || field.type == .bytes || field.type == .message || (field.isRepeated && field.type.isPackable)
        case .varint:
            switch field.type {
            case .int32, .int64, .uint32, .uint64, .sint32, .sint64, .bool, .enum: return true
            default: return false
            }
        case .fixed32:
            return field.type == .fixed32 || field.type == .sfixed32 || field.type == .float
        case .fixed64:
            return field.type == .fixed64 || field.type == .sfixed64 || field.type == .double
        }
    }

    private func generic(_ descriptor: MessageDescriptor, _ reader: ProtoReader, depth: Int) throws -> ProtoJSONValue {
        var r = reader
        var known: [Int: [ProtoWireValue]] = [:]
        var unknown: [(number: Int, value: ProtoWireValue)] = []
        var lastInOneof: [Int: Int] = [:]
        while let (number, value) = try r.next() {
            guard let field = descriptor.field(number: number), accepts(field, value) else {
                unknown.append((number, value))
                continue
            }
            known[number, default: []].append(value)
            if let oneof = field.oneofIndex, !field.isRepeated { lastInOneof[oneof] = number }
        }
        var members: [(key: String, value: ProtoJSONValue)] = []
        for field in descriptor.fields {
            guard let values = known[field.number] else { continue }
            if let oneof = field.oneofIndex, !field.isRepeated, lastInOneof[oneof] != field.number { continue }
            let sensitive = redaction?.isSensitive(field: field) == true
            members.append((field.jsonName, try fieldValue(field, values, reader, sensitive: sensitive, depth: depth)))
        }
        if !unknown.isEmpty {
            members.append(("#unknown", RawProtoRenderer.renderFields(unknown, reader: reader, depth: 0)))
        }
        return .object(members)
    }

    private func fieldValue(_ field: FieldDescriptor, _ values: [ProtoWireValue], _ reader: ProtoReader,
                            sensitive: Bool, depth: Int) throws -> ProtoJSONValue {
        if field.type == .message, field.isRepeated, let entry = pool.message(field.typeName), entry.isMapEntry {
            return try mapValue(entry, values, reader, sensitive: sensitive, depth: depth)
        }
        if field.isRepeated {
            var items: [ProtoJSONValue] = []
            for value in values {
                if case .bytes(let range) = value, field.type.isPackable {
                    var packed = reader.sub(range)
                    while !packed.isAtEnd {
                        let element = try Self.readPackedElement(field.type, &packed)
                        items.append(sensitive ? redacted : try elementJSON(field, element, reader, depth: depth))
                    }
                } else {
                    items.append(sensitive ? redacted : try elementJSON(field, value, reader, depth: depth))
                }
            }
            return .array(items)
        }
        if sensitive { return redacted }
        if field.type == .message {
            var ranges: [Range<Int>] = []
            for value in values { if case .bytes(let range) = value { ranges.append(range) } }
            return try mergedMessage(field, ranges, reader, depth: depth)
        }
        guard let last = values.last else { return .null }
        return try elementJSON(field, last, reader, depth: depth)
    }

    /// Several occurrences of a singular message field merge, which equals decoding the concatenated bytes.
    private func mergedMessage(_ field: FieldDescriptor, _ ranges: [Range<Int>], _ reader: ProtoReader, depth: Int) throws -> ProtoJSONValue {
        guard let descriptor = pool.message(field.typeName) else { throw ProtoJSONError("unknown message type \(field.typeName)") }
        if ranges.count == 1 { return try message(descriptor, reader.sub(ranges[0]), depth: depth + 1) }
        var joined: [UInt8] = []
        for range in ranges { joined.append(contentsOf: reader.bytes[range]) }
        return try message(descriptor, ProtoReader(bytes: joined, range: 0..<joined.count), depth: depth + 1)
    }

    private static func readPackedElement(_ type: FieldType, _ reader: inout ProtoReader) throws -> ProtoWireValue {
        switch type {
        case .fixed32, .sfixed32, .float: return .fixed32(try reader.readFixed32())
        case .fixed64, .sfixed64, .double: return .fixed64(try reader.readFixed64())
        default: return .varint(try reader.readVarint())
        }
    }

    private func elementJSON(_ field: FieldDescriptor, _ value: ProtoWireValue, _ reader: ProtoReader, depth: Int) throws -> ProtoJSONValue {
        switch field.type {
        case .message:
            guard case .bytes(let range) = value else { return .null }
            guard let descriptor = pool.message(field.typeName) else { throw ProtoJSONError("unknown message type \(field.typeName)") }
            return try message(descriptor, reader.sub(range), depth: depth + 1)
        case .enum:
            guard case .varint(let v) = value else { return .null }
            return enumJSON(field.typeName, Int(Int32(truncatingIfNeeded: v)))
        default:
            return Self.scalarJSON(field.type, value, reader)
        }
    }

    private func enumJSON(_ typeName: String, _ number: Int) -> ProtoJSONValue {
        if typeName == "google.protobuf.NullValue" { return .null }
        if let name = pool.enumType(typeName)?.name(forNumber: number) { return .string(name) }
        return .number(String(number))
    }

    static func scalarJSON(_ type: FieldType, _ value: ProtoWireValue, _ reader: ProtoReader) -> ProtoJSONValue {
        switch value {
        case .varint(let v):
            switch type {
            case .int32: return .number(String(Int32(truncatingIfNeeded: v)))
            case .int64: return .string(String(Int64(bitPattern: v)))
            case .uint32: return .number(String(UInt32(truncatingIfNeeded: v)))
            case .uint64: return .string(String(v))
            case .sint32: return .number(String(ProtoZigZag.decode32(UInt32(truncatingIfNeeded: v))))
            case .sint64: return .string(String(ProtoZigZag.decode64(v)))
            default: return .bool(v != 0)
            }
        case .fixed32(let v):
            switch type {
            case .sfixed32: return .number(String(Int32(bitPattern: v)))
            case .float: return WellKnown.floatJSON(Float(bitPattern: v))
            default: return .number(String(v))
            }
        case .fixed64(let v):
            switch type {
            case .sfixed64: return .string(String(Int64(bitPattern: v)))
            case .double: return WellKnown.doubleJSON(Double(bitPattern: v))
            default: return .string(String(v))
            }
        case .bytes(let range):
            if type == .bytes { return .string(reader.data(range).base64EncodedString()) }
            return .string(reader.string(range))
        }
    }

    /// The JSON of a field left at its default, used for absent map keys and values and wrapper contents.
    static func defaultJSON(_ type: FieldType) -> ProtoJSONValue {
        switch type {
        case .double, .float, .int32, .uint32, .sint32, .fixed32, .sfixed32, .enum: return .number("0")
        case .int64, .uint64, .sint64, .fixed64, .sfixed64: return .string("0")
        case .bool: return .bool(false)
        default: return .string("")
        }
    }

    private func mapValue(_ entry: MessageDescriptor, _ values: [ProtoWireValue], _ reader: ProtoReader,
                          sensitive: Bool, depth: Int) throws -> ProtoJSONValue {
        guard let keyField = entry.field(number: 1), let valueField = entry.field(number: 2) else {
            throw ProtoJSONError("malformed map entry type \(entry.fullName)")
        }
        var result = OrderedMembers()
        for value in values {
            guard case .bytes(let range) = value else { continue }
            var r = reader.sub(range)
            var keyValue: ProtoWireValue?
            var valueValues: [ProtoWireValue] = []
            while let (number, v) = try r.next() {
                if number == 1, accepts(keyField, v) { keyValue = v }
                if number == 2, accepts(valueField, v) { valueValues.append(v) }
            }
            let keyJSON = keyValue.map { Self.scalarJSON(keyField.type, $0, reader) } ?? Self.defaultJSON(keyField.type)
            let key: String
            switch keyJSON {
            case .number(let s), .string(let s): key = s
            case .bool(let b): key = b ? "true" : "false"
            default: key = ""
            }
            let json: ProtoJSONValue
            if sensitive {
                json = redacted
            } else if valueValues.isEmpty {
                if valueField.type == .message {
                    guard let d = pool.message(valueField.typeName) else { throw ProtoJSONError("unknown message type \(valueField.typeName)") }
                    json = try message(d, ProtoReader(Data()), depth: depth + 1)
                } else if valueField.type == .enum {
                    json = enumJSON(valueField.typeName, 0)
                } else {
                    json = Self.defaultJSON(valueField.type)
                }
            } else if valueField.type == .message {
                json = try mergedMessage(valueField, valueValues.compactMap { if case .bytes(let r) = $0 { return r } else { return nil } },
                                         r, depth: depth)
            } else if let last = valueValues.last {
                json = try elementJSON(valueField, last, r, depth: depth)
            } else {
                json = .null
            }
            result.set(key, json)
        }
        return .object(result.members)
    }

    // MARK: Well-known types

    private func fields(_ reader: ProtoReader) throws -> [(number: Int, value: ProtoWireValue)] {
        var r = reader
        var out: [(number: Int, value: ProtoWireValue)] = []
        while let f = try r.next() { out.append(f) }
        return out
    }

    private func wellKnown(_ descriptor: MessageDescriptor, _ reader: ProtoReader, depth: Int) throws -> ProtoJSONValue? {
        let name = descriptor.fullName
        if let type = WellKnown.wrapperTypes[name] {
            var found: ProtoWireValue?
            for (number, value) in try fields(reader) where number == 1 {
                let probe = FieldDescriptor(name: "value", jsonName: "value", number: 1, label: .optional, type: type, typeName: "",
                                            defaultValue: nil, options: Data(), oneofIndex: nil, proto3Optional: false, packedOption: nil, syntax: "proto3")
                if accepts(probe, value) { found = value }
            }
            guard let found else { return Self.defaultJSON(type) }
            return Self.scalarJSON(type, found, reader)
        }
        switch name {
        case "google.protobuf.Timestamp":
            let (seconds, nanos) = try secondsAndNanos(reader)
            guard let text = WellKnown.formatTimestamp(seconds: seconds, nanos: nanos) else {
                throw ProtoJSONError("invalid google.protobuf.Timestamp (seconds \(seconds), nanos \(nanos))")
            }
            return .string(text)
        case "google.protobuf.Duration":
            let (seconds, nanos) = try secondsAndNanos(reader)
            guard let text = WellKnown.formatDuration(seconds: seconds, nanos: nanos) else {
                throw ProtoJSONError("invalid google.protobuf.Duration (seconds \(seconds), nanos \(nanos))")
            }
            return .string(text)
        case "google.protobuf.Struct":
            return try structJSON(reader, depth: depth)
        case "google.protobuf.Value":
            return try valueJSON(reader, depth: depth)
        case "google.protobuf.ListValue":
            return try listJSON(reader, depth: depth)
        case "google.protobuf.FieldMask":
            var paths: [String] = []
            for (number, value) in try fields(reader) {
                if number == 1, case .bytes(let range) = value { paths.append(WellKnown.camelCase(reader.string(range))) }
            }
            return .string(paths.joined(separator: ","))
        case "google.protobuf.Any":
            return try anyJSON(reader, depth: depth)
        default:
            return nil
        }
    }

    private func secondsAndNanos(_ reader: ProtoReader) throws -> (Int64, Int) {
        var seconds: Int64 = 0
        var nanos = 0
        for (number, value) in try fields(reader) {
            guard case .varint(let v) = value else { continue }
            if number == 1 { seconds = Int64(bitPattern: v) }
            if number == 2 { nanos = Int(Int32(truncatingIfNeeded: v)) }
        }
        return (seconds, nanos)
    }

    private func structJSON(_ reader: ProtoReader, depth: Int) throws -> ProtoJSONValue {
        guard depth <= ProtoJSON.maxDepth else { throw ProtoJSONError("message nesting exceeds \(ProtoJSON.maxDepth) levels") }
        var result = OrderedMembers()
        for (number, value) in try fields(reader) {
            guard number == 1, case .bytes(let range) = value else { continue }
            var key = ""
            var valueRange: Range<Int>?
            for (n, v) in try fields(reader.sub(range)) {
                guard case .bytes(let r) = v else { continue }
                if n == 1 { key = reader.string(r) }
                if n == 2 { valueRange = r }
            }
            let json = try valueRange.map { try valueJSON(reader.sub($0), depth: depth + 1) } ?? .null
            result.set(key, json)
        }
        return .object(result.members)
    }

    private func listJSON(_ reader: ProtoReader, depth: Int) throws -> ProtoJSONValue {
        guard depth <= ProtoJSON.maxDepth else { throw ProtoJSONError("message nesting exceeds \(ProtoJSON.maxDepth) levels") }
        var items: [ProtoJSONValue] = []
        for (number, value) in try fields(reader) {
            guard number == 1, case .bytes(let range) = value else { continue }
            items.append(try valueJSON(reader.sub(range), depth: depth + 1))
        }
        return .array(items)
    }

    private func valueJSON(_ reader: ProtoReader, depth: Int) throws -> ProtoJSONValue {
        guard depth <= ProtoJSON.maxDepth else { throw ProtoJSONError("message nesting exceeds \(ProtoJSON.maxDepth) levels") }
        var result = ProtoJSONValue.null
        for (number, value) in try fields(reader) {
            switch (number, value) {
            case (1, .varint): result = .null
            case (2, .fixed64(let v)): result = WellKnown.doubleJSON(Double(bitPattern: v))
            case (3, .bytes(let r)): result = .string(reader.string(r))
            case (4, .varint(let v)): result = .bool(v != 0)
            case (5, .bytes(let r)): result = try structJSON(reader.sub(r), depth: depth + 1)
            case (6, .bytes(let r)): result = try listJSON(reader.sub(r), depth: depth + 1)
            default: break
            }
        }
        return result
    }

    private func anyJSON(_ reader: ProtoReader, depth: Int) throws -> ProtoJSONValue {
        var url = ""
        var valueRange: Range<Int>?
        for (number, value) in try fields(reader) {
            guard case .bytes(let range) = value else { continue }
            if number == 1 { url = reader.string(range) }
            if number == 2 { valueRange = range }
        }
        var members: [(key: String, value: ProtoJSONValue)] = [("@type", .string(url))]
        let typeName = WellKnown.typeName(fromURL: url)
        if let inner = pool.message(typeName) {
            let innerReader = valueRange.map { reader.sub($0) } ?? ProtoReader(Data())
            let json = try message(inner, innerReader, depth: depth + 1)
            if case .object(let innerMembers) = json, !WellKnown.hasCustomJSON(inner.fullName) {
                members.append(contentsOf: innerMembers)
            } else {
                members.append(("value", json))
            }
        } else if let range = valueRange {
            members.append(("#value", .string(reader.data(range).base64EncodedString())))
        }
        return .object(members)
    }
}
