import Foundation

/// Schema-less rendering of protobuf bytes: keys are field numbers, values are guessed from the wire format.
public enum RawProtoRenderer {
    static let maxDepth = 32

    /// nil when `bytes` do not parse completely as a message (the caller then shows base64).
    public static func render(_ bytes: Data) -> ProtoJSONValue? {
        let reader = ProtoReader(bytes)
        return renderMessage(reader, depth: 0)
    }

    private static func renderMessage(_ message: ProtoReader, depth: Int) -> ProtoJSONValue? {
        var r = message
        var fields: [(number: Int, value: ProtoWireValue)] = []
        do {
            while let field = try r.next() { fields.append(field) }
        } catch {
            return nil
        }
        return renderFields(fields, reader: message, depth: depth)
    }

    /// Groups fields by number (first appearance order); a repeated number becomes an array in wire order.
    static func renderFields(_ fields: [(number: Int, value: ProtoWireValue)], reader: ProtoReader, depth: Int) -> ProtoJSONValue {
        var order: [Int] = []
        var grouped: [Int: [ProtoJSONValue]] = [:]
        for (number, value) in fields {
            if grouped[number] == nil { order.append(number) }
            grouped[number, default: []].append(renderValue(value, reader: reader, depth: depth))
        }
        return .object(order.map { number in
            let values = grouped[number] ?? []
            return (String(number), values.count == 1 ? values[0] : .array(values))
        })
    }

    static func renderValue(_ value: ProtoWireValue, reader: ProtoReader, depth: Int) -> ProtoJSONValue {
        switch value {
        case .varint(let v):
            return v <= (1 << 53) ? .number(String(v)) : .string(String(v))
        case .fixed32(let v):
            return .number(String(v))
        case .fixed64(let v):
            return .string(String(v))
        case .bytes(let range):
            if range.isEmpty { return .string("") }
            // Text without line breaks reads as text first: a short word such
            // as "hi" also parses as a message (field 13 = 105), while a real
            // nested message almost always carries a length or a small number
            // below 0x20. Text with line breaks comes after a message, since a
            // message's first tag is often 0x0A ("\n").
            if let text = printableText(reader, range, allowingLineBreaks: false) { return .string(text) }
            guard depth < maxDepth else { return base64(reader, range) }
            if let nested = renderMessage(reader.sub(range), depth: depth + 1) { return nested }
            if let text = printableText(reader, range, allowingLineBreaks: true) { return .string(text) }
            return base64(reader, range)
        }
    }

    private static func base64(_ reader: ProtoReader, _ range: Range<Int>) -> ProtoJSONValue {
        .string("base64:" + reader.data(range).base64EncodedString())
    }

    private static func printableText(_ reader: ProtoReader, _ range: Range<Int>, allowingLineBreaks: Bool) -> String? {
        guard let text = String(data: reader.data(range), encoding: .utf8) else { return nil }
        for scalar in text.unicodeScalars {
            if scalar.value < 0x20, scalar != "\t", !(allowingLineBreaks && (scalar == "\n" || scalar == "\r")) { return nil }
            if scalar.value == 0x7F { return nil }
        }
        return text
    }
}
