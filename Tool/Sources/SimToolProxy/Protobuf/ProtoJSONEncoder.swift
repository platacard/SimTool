import Foundation

/// JSON to protobuf bytes (the encoding half of `ProtoJSON`).
struct ProtoJSONEncoder {
    let pool: DescriptorPool

    /// One encoded scalar: the wire payload without tag (and without length for length-delimited).
    private struct Encoded {
        var wireType: ProtoWireType
        var payload: [UInt8]
        var isDefault: Bool
    }

    private func fail(_ path: String, _ message: String) -> ProtoJSONError {
        ProtoJSONError("\(path): \(message)")
    }

    private func describe(_ json: ProtoJSONValue) -> String {
        let text = json.rendered(pretty: false)
        return text.count > 60 ? String(text.prefix(57)) + "..." : text
    }

    // MARK: Messages

    func message(_ json: ProtoJSONValue, _ descriptor: MessageDescriptor, path: String, depth: Int) throws -> [UInt8] {
        guard depth <= ProtoJSON.maxDepth else { throw fail(path, "message nesting exceeds \(ProtoJSON.maxDepth) levels") }
        if descriptor.fullName.hasPrefix(WellKnown.prefix), let bytes = try wellKnown(json, descriptor, path: path, depth: depth) {
            return bytes
        }
        guard case .object(let members) = json else {
            throw fail(path, "expected an object for \(descriptor.fullName), got \(describe(json))")
        }
        var chunks: [(number: Int, bytes: [UInt8])] = []
        var givenAs: [Int: String] = [:]
        var oneofSetBy: [Int: String] = [:]
        for (key, value) in members {
            if key == "#unknown" { continue }
            guard let field = descriptor.field(jsonOrProtoName: key) else {
                throw fail("\(path).\(key)", "no such field in \(descriptor.fullName)")
            }
            let fieldPath = "\(path).\(key)"
            if let previous = givenAs[field.number] {
                throw fail(fieldPath, "field given twice (also as \(previous))")
            }
            givenAs[field.number] = key
            if case .null = value, !acceptsNull(field) { continue }
            if let oneof = field.oneofIndex, !field.proto3Optional {
                if let previous = oneofSetBy[oneof] {
                    let name = oneof < descriptor.oneofNames.count ? descriptor.oneofNames[oneof] : "\(oneof)"
                    throw fail(fieldPath, "only one member of oneof \(name) may be set (\(previous) is already set)")
                }
                oneofSetBy[oneof] = key
            }
            var writer = ProtoWriter()
            try encodeField(field, value, path: fieldPath, into: &writer, depth: depth)
            if !writer.bytes.isEmpty { chunks.append((field.number, writer.bytes)) }
        }
        chunks.sort { $0.number < $1.number }
        var out: [UInt8] = []
        for chunk in chunks { out.append(contentsOf: chunk.bytes) }
        return out
    }

    private func acceptsNull(_ field: FieldDescriptor) -> Bool {
        (field.type == .message && field.typeName == "google.protobuf.Value")
            || (field.type == .enum && field.typeName == "google.protobuf.NullValue")
    }

    private func emit(_ number: Int, _ encoded: Encoded, into writer: inout ProtoWriter) {
        writer.writeTag(number, encoded.wireType)
        if encoded.wireType == .lengthDelimited {
            writer.writeLengthDelimited(encoded.payload)
        } else {
            writer.writeRaw(encoded.payload)
        }
    }

    private func encodeField(_ field: FieldDescriptor, _ json: ProtoJSONValue, path: String, into writer: inout ProtoWriter, depth: Int) throws {
        if field.type == .message, field.isRepeated, let entry = pool.message(field.typeName), entry.isMapEntry {
            try encodeMap(field, entry, json, path: path, into: &writer, depth: depth)
            return
        }
        if field.isRepeated {
            guard case .array(let items) = json else { throw fail(path, "expected an array, got \(describe(json))") }
            if field.isPacked {
                var payload: [UInt8] = []
                for (i, item) in items.enumerated() {
                    let encoded = try encodeSingle(field, item, path: "\(path)[\(i)]", depth: depth)
                    payload.append(contentsOf: encoded.payload)
                }
                if !payload.isEmpty { writer.writeField(field.number, bytes: payload) }
            } else {
                for (i, item) in items.enumerated() {
                    emit(field.number, try encodeSingle(field, item, path: "\(path)[\(i)]", depth: depth), into: &writer)
                }
            }
            return
        }
        let encoded = try encodeSingle(field, json, path: path, depth: depth)
        if field.hasImplicitPresence && encoded.isDefault { return }
        emit(field.number, encoded, into: &writer)
    }

    private func encodeMap(_ field: FieldDescriptor, _ entry: MessageDescriptor, _ json: ProtoJSONValue, path: String,
                           into writer: inout ProtoWriter, depth: Int) throws {
        guard case .object(let members) = json else { throw fail(path, "expected an object for a map, got \(describe(json))") }
        guard let keyField = entry.field(number: 1), let valueField = entry.field(number: 2) else {
            throw fail(path, "malformed map entry type \(entry.fullName)")
        }
        for (key, value) in members {
            let entryPath = "\(path)[\"\(key)\"]"
            var entryWriter = ProtoWriter()
            let keyJSON: ProtoJSONValue
            if keyField.type == .bool, key == "true" || key == "false" {
                keyJSON = .bool(key == "true")
            } else {
                keyJSON = .string(key)
            }
            emit(1, try encodeSingle(keyField, keyJSON, path: entryPath, depth: depth), into: &entryWriter)
            emit(2, try encodeSingle(valueField, value, path: entryPath, depth: depth), into: &entryWriter)
            writer.writeField(field.number, bytes: entryWriter.bytes)
        }
    }

    private func encodeSingle(_ field: FieldDescriptor, _ json: ProtoJSONValue, path: String, depth: Int) throws -> Encoded {
        switch field.type {
        case .message:
            guard let descriptor = pool.message(field.typeName) else { throw fail(path, "unknown message type \(field.typeName)") }
            return Encoded(wireType: .lengthDelimited, payload: try message(json, descriptor, path: path, depth: depth + 1), isDefault: false)
        case .group:
            throw fail(path, "group fields are not supported")
        case .enum:
            let number = try enumNumber(json, typeName: field.typeName, path: path)
            return Encoded(wireType: .varint, payload: varintBytes(UInt64(bitPattern: Int64(number))), isDefault: number == 0)
        default:
            return try scalar(field.type, json, path: path)
        }
    }

    private func varintBytes(_ v: UInt64) -> [UInt8] {
        var w = ProtoWriter()
        w.writeVarint(v)
        return w.bytes
    }

    // MARK: Scalars

    private func enumNumber(_ json: ProtoJSONValue, typeName: String, path: String) throws -> Int32 {
        switch json {
        case .string(let name):
            if let number = pool.enumType(typeName)?.number(forName: name) { return Int32(truncatingIfNeeded: number) }
            throw fail(path, "no value \"\(name)\" in enum \(typeName)")
        case .number:
            return try Int32(integer(json, path: path, typeName: "int32"))
        case .null where typeName == "google.protobuf.NullValue":
            return 0
        default:
            throw fail(path, "expected an enum name or number for \(typeName), got \(describe(json))")
        }
    }

    private static let numericCharacters = Set("0123456789.eE+-")

    /// The integer a JSON number or string denotes, as an exact decimal text.
    private func integerText(_ json: ProtoJSONValue, path: String) throws -> String {
        let text: String
        switch json {
        case .number(let t), .string(let t): text = t
        default: throw fail(path, "expected an integer, got \(describe(json))")
        }
        var digits = text
        if digits.hasPrefix("-") { digits.removeFirst() }
        if !digits.isEmpty, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }) { return text }
        if !text.isEmpty, text.allSatisfy({ Self.numericCharacters.contains($0) }), let d = Double(text),
           d.isFinite, d == d.rounded(), abs(d) < 1.9e19 {
            return String(format: "%.0f", d)
        }
        throw fail(path, "expected an integer, got \(describe(json))")
    }

    private func integer(_ json: ProtoJSONValue, path: String, typeName: String) throws -> Int64 {
        let text = try integerText(json, path: path)
        guard let v = Int64(text) else { throw fail(path, "\(text) is out of range for \(typeName)") }
        return v
    }

    private func signed(_ json: ProtoJSONValue, path: String, bits: Int) throws -> Int64 {
        let v = try integer(json, path: path, typeName: "int\(bits)")
        if bits == 32, v < Int64(Int32.min) || v > Int64(Int32.max) { throw fail(path, "\(v) is out of range for int32") }
        return v
    }

    private func unsigned(_ json: ProtoJSONValue, path: String, bits: Int) throws -> UInt64 {
        let text = try integerText(json, path: path)
        guard let v = UInt64(text), bits == 64 || v <= UInt64(UInt32.max) else {
            throw fail(path, "\(text) is out of range for uint\(bits)")
        }
        return v
    }

    private func double(_ json: ProtoJSONValue, path: String) throws -> Double {
        switch json {
        case .number(let t):
            guard let d = Double(t), d.isFinite else { throw fail(path, "\(t) is out of range for a number") }
            return d
        case .string(let s):
            switch s {
            case "NaN": return .nan
            case "Infinity": return .infinity
            case "-Infinity": return -.infinity
            default:
                if !s.isEmpty, s.allSatisfy({ Self.numericCharacters.contains($0) }), let d = Double(s), d.isFinite { return d }
                throw fail(path, "expected a number, got \(describe(json))")
            }
        default:
            throw fail(path, "expected a number, got \(describe(json))")
        }
    }

    private static func base64Data(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.hasSuffix("=") { s.removeLast() }
        if s.count % 4 == 1 { return nil }
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        return Data(base64Encoded: s)
    }

    private func scalar(_ type: FieldType, _ json: ProtoJSONValue, path: String) throws -> Encoded {
        switch type {
        case .double:
            let d = try double(json, path: path)
            var w = ProtoWriter(); w.writeFixed64(d.bitPattern)
            return Encoded(wireType: .fixed64, payload: w.bytes, isDefault: d.bitPattern == 0)
        case .float:
            let d = try double(json, path: path)
            if d.isFinite, abs(d) > Double(Float.greatestFiniteMagnitude) { throw fail(path, "\(describe(json)) is out of range for float") }
            let f = Float(d)
            var w = ProtoWriter(); w.writeFixed32(f.bitPattern)
            return Encoded(wireType: .fixed32, payload: w.bytes, isDefault: f.bitPattern == 0)
        case .int32:
            let v = try signed(json, path: path, bits: 32)
            return Encoded(wireType: .varint, payload: varintBytes(UInt64(bitPattern: v)), isDefault: v == 0)
        case .int64:
            let v = try signed(json, path: path, bits: 64)
            return Encoded(wireType: .varint, payload: varintBytes(UInt64(bitPattern: v)), isDefault: v == 0)
        case .uint32:
            let v = try unsigned(json, path: path, bits: 32)
            return Encoded(wireType: .varint, payload: varintBytes(v), isDefault: v == 0)
        case .uint64:
            let v = try unsigned(json, path: path, bits: 64)
            return Encoded(wireType: .varint, payload: varintBytes(v), isDefault: v == 0)
        case .sint32:
            let v = try signed(json, path: path, bits: 32)
            return Encoded(wireType: .varint, payload: varintBytes(UInt64(ProtoZigZag.encode32(Int32(truncatingIfNeeded: v)))), isDefault: v == 0)
        case .sint64:
            let v = try signed(json, path: path, bits: 64)
            return Encoded(wireType: .varint, payload: varintBytes(ProtoZigZag.encode64(v)), isDefault: v == 0)
        case .fixed32:
            let v = try unsigned(json, path: path, bits: 32)
            var w = ProtoWriter(); w.writeFixed32(UInt32(truncatingIfNeeded: v))
            return Encoded(wireType: .fixed32, payload: w.bytes, isDefault: v == 0)
        case .sfixed32:
            let v = try signed(json, path: path, bits: 32)
            var w = ProtoWriter(); w.writeFixed32(UInt32(bitPattern: Int32(truncatingIfNeeded: v)))
            return Encoded(wireType: .fixed32, payload: w.bytes, isDefault: v == 0)
        case .fixed64:
            let v = try unsigned(json, path: path, bits: 64)
            var w = ProtoWriter(); w.writeFixed64(v)
            return Encoded(wireType: .fixed64, payload: w.bytes, isDefault: v == 0)
        case .sfixed64:
            let v = try signed(json, path: path, bits: 64)
            var w = ProtoWriter(); w.writeFixed64(UInt64(bitPattern: v))
            return Encoded(wireType: .fixed64, payload: w.bytes, isDefault: v == 0)
        case .bool:
            guard case .bool(let b) = json else { throw fail(path, "expected a boolean, got \(describe(json))") }
            return Encoded(wireType: .varint, payload: [b ? 1 : 0], isDefault: !b)
        case .string:
            guard case .string(let s) = json else { throw fail(path, "expected a string, got \(describe(json))") }
            let bytes = Array(s.utf8)
            return Encoded(wireType: .lengthDelimited, payload: bytes, isDefault: bytes.isEmpty)
        case .bytes:
            guard case .string(let s) = json, let data = Self.base64Data(s) else {
                throw fail(path, "expected a base64 string, got \(describe(json))")
            }
            return Encoded(wireType: .lengthDelimited, payload: [UInt8](data), isDefault: data.isEmpty)
        case .message, .group, .enum:
            throw fail(path, "internal error: not a scalar type")
        }
    }

    // MARK: Well-known types

    private func wellKnown(_ json: ProtoJSONValue, _ descriptor: MessageDescriptor, path: String, depth: Int) throws -> [UInt8]? {
        let name = descriptor.fullName
        if let type = WellKnown.wrapperTypes[name] {
            let encoded = try scalar(type, json, path: path)
            var w = ProtoWriter()
            if !encoded.isDefault { emit(1, encoded, into: &w) }
            return w.bytes
        }
        switch name {
        case "google.protobuf.Timestamp":
            guard case .string(let text) = json else { throw fail(path, "expected an RFC 3339 timestamp string, got \(describe(json))") }
            guard let (seconds, nanos) = WellKnown.parseTimestamp(text) else { throw fail(path, "invalid timestamp \"\(text)\"") }
            return secondsAndNanos(seconds, nanos)
        case "google.protobuf.Duration":
            guard case .string(let text) = json else { throw fail(path, "expected a duration string such as \"1.5s\", got \(describe(json))") }
            guard let (seconds, nanos) = WellKnown.parseDuration(text) else { throw fail(path, "invalid duration \"\(text)\"") }
            return secondsAndNanos(seconds, nanos)
        case "google.protobuf.Struct":
            return try structBytes(json, path: path, depth: depth)
        case "google.protobuf.Value":
            return try valueBytes(json, path: path, depth: depth)
        case "google.protobuf.ListValue":
            return try listBytes(json, path: path, depth: depth)
        case "google.protobuf.FieldMask":
            guard case .string(let text) = json else { throw fail(path, "expected a field mask string, got \(describe(json))") }
            var w = ProtoWriter()
            if !text.isEmpty {
                for part in text.split(separator: ",", omittingEmptySubsequences: false) {
                    w.writeField(1, bytes: Array(WellKnown.snakeCase(String(part)).utf8))
                }
            }
            return w.bytes
        case "google.protobuf.Any":
            return try anyBytes(json, path: path, depth: depth)
        default:
            return nil
        }
    }

    private func secondsAndNanos(_ seconds: Int64, _ nanos: Int) -> [UInt8] {
        var w = ProtoWriter()
        if seconds != 0 { w.writeField(1, varint: UInt64(bitPattern: seconds)) }
        if nanos != 0 { w.writeField(2, varint: UInt64(bitPattern: Int64(nanos))) }
        return w.bytes
    }

    private func structBytes(_ json: ProtoJSONValue, path: String, depth: Int) throws -> [UInt8] {
        guard depth <= ProtoJSON.maxDepth else { throw fail(path, "message nesting exceeds \(ProtoJSON.maxDepth) levels") }
        guard case .object(let members) = json else { throw fail(path, "expected an object for a Struct, got \(describe(json))") }
        var w = ProtoWriter()
        for (key, value) in members {
            var entry = ProtoWriter()
            entry.writeField(1, bytes: Array(key.utf8))
            entry.writeField(2, bytes: try valueBytes(value, path: "\(path).\(key)", depth: depth + 1))
            w.writeField(1, bytes: entry.bytes)
        }
        return w.bytes
    }

    private func listBytes(_ json: ProtoJSONValue, path: String, depth: Int) throws -> [UInt8] {
        guard depth <= ProtoJSON.maxDepth else { throw fail(path, "message nesting exceeds \(ProtoJSON.maxDepth) levels") }
        guard case .array(let items) = json else { throw fail(path, "expected an array for a ListValue, got \(describe(json))") }
        var w = ProtoWriter()
        for (i, item) in items.enumerated() {
            w.writeField(1, bytes: try valueBytes(item, path: "\(path)[\(i)]", depth: depth + 1))
        }
        return w.bytes
    }

    private func valueBytes(_ json: ProtoJSONValue, path: String, depth: Int) throws -> [UInt8] {
        guard depth <= ProtoJSON.maxDepth else { throw fail(path, "message nesting exceeds \(ProtoJSON.maxDepth) levels") }
        var w = ProtoWriter()
        switch json {
        case .null:
            w.writeField(1, varint: 0)
        case .number:
            w.writeTag(2, .fixed64)
            w.writeFixed64(try double(json, path: path).bitPattern)
        case .string(let s):
            w.writeField(3, bytes: Array(s.utf8))
        case .bool(let b):
            w.writeField(4, varint: b ? 1 : 0)
        case .object:
            w.writeField(5, bytes: try structBytes(json, path: path, depth: depth + 1))
        case .array:
            w.writeField(6, bytes: try listBytes(json, path: path, depth: depth + 1))
        }
        return w.bytes
    }

    private func anyBytes(_ json: ProtoJSONValue, path: String, depth: Int) throws -> [UInt8] {
        guard case .object(let members) = json else { throw fail(path, "expected an object for an Any, got \(describe(json))") }
        guard let url = json["@type"]?.stringValue else { throw fail(path, "an Any needs a string \"@type\"") }
        let typeName = WellKnown.typeName(fromURL: url)
        var inner: [UInt8]
        if let descriptor = pool.message(typeName) {
            if WellKnown.hasCustomJSON(descriptor.fullName) {
                guard let value = json["value"] else { throw fail(path, "an Any holding \(typeName) needs a \"value\"") }
                inner = try message(value, descriptor, path: "\(path).value", depth: depth + 1)
            } else {
                let rest = members.filter { $0.key != "@type" }
                inner = try message(.object(rest), descriptor, path: path, depth: depth + 1)
            }
        } else if case .string(let text)? = json["#value"], let data = Self.base64Data(text) {
            inner = [UInt8](data)
        } else {
            throw fail("\(path).@type", "cannot resolve type \"\(typeName)\" (give \"#value\" as base64 to pass its bytes through)")
        }
        var w = ProtoWriter()
        if !url.isEmpty { w.writeField(1, bytes: Array(url.utf8)) }
        if !inner.isEmpty { w.writeField(2, bytes: inner) }
        return w.bytes
    }
}
