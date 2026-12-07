import Foundation

/// Helpers shared by the proto3 JSON decoder and encoder for well-known types.
enum WellKnown {
    static let prefix = "google.protobuf."

    static let wrapperTypes: [String: FieldType] = [
        "google.protobuf.DoubleValue": .double,
        "google.protobuf.FloatValue": .float,
        "google.protobuf.Int64Value": .int64,
        "google.protobuf.UInt64Value": .uint64,
        "google.protobuf.Int32Value": .int32,
        "google.protobuf.UInt32Value": .uint32,
        "google.protobuf.BoolValue": .bool,
        "google.protobuf.StringValue": .string,
        "google.protobuf.BytesValue": .bytes,
    ]

    /// Types whose JSON form is not the generic object mapping (Any embeds them under "value").
    static func hasCustomJSON(_ fullName: String) -> Bool {
        if wrapperTypes[fullName] != nil { return true }
        switch fullName {
        case "google.protobuf.Timestamp", "google.protobuf.Duration", "google.protobuf.FieldMask",
             "google.protobuf.Struct", "google.protobuf.Value", "google.protobuf.ListValue", "google.protobuf.Any":
            return true
        default:
            return false
        }
    }

    static func typeName(fromURL url: String) -> String {
        if let slash = url.lastIndex(of: "/") { return String(url[url.index(after: slash)...]) }
        return url
    }

    // MARK: Numbers

    static func doubleJSON(_ d: Double) -> ProtoJSONValue {
        if d.isNaN { return .string("NaN") }
        if d.isInfinite { return .string(d < 0 ? "-Infinity" : "Infinity") }
        return .number(trimmed(d.description))
    }

    static func floatJSON(_ f: Float) -> ProtoJSONValue {
        if f.isNaN { return .string("NaN") }
        if f.isInfinite { return .string(f < 0 ? "-Infinity" : "Infinity") }
        return .number(trimmed(f.description))
    }

    private static func trimmed(_ text: String) -> String {
        if text.hasSuffix(".0") { return String(text.dropLast(2)) }
        return text
    }

    // MARK: Civil dates (proleptic Gregorian, days relative to 1970-01-01)

    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097 + doe - 719468
    }

    static func civilFromDays(_ days: Int) -> (year: Int, month: Int, day: Int) {
        let z = days + 719468
        let era = (z >= 0 ? z : z - 146096) / 146097
        let doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (m <= 2 ? y + 1 : y, m, d)
    }

    static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        default: return (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
        }
    }

    static let minTimestampSeconds: Int64 = -62_135_596_800
    static let maxTimestampSeconds: Int64 = 253_402_300_799
    static let maxDurationSeconds: Int64 = 315_576_000_000

    private static func pad(_ value: Int, _ width: Int) -> String {
        let s = String(value)
        return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
    }

    /// 0, 3, 6 or 9 fractional digits (with the leading dot), or "" for zero.
    static func fraction(_ nanos: Int) -> String {
        if nanos == 0 { return "" }
        if nanos % 1_000_000 == 0 { return "." + pad(nanos / 1_000_000, 3) }
        if nanos % 1000 == 0 { return "." + pad(nanos / 1000, 6) }
        return "." + pad(nanos, 9)
    }

    static func formatTimestamp(seconds: Int64, nanos: Int) -> String? {
        guard seconds >= minTimestampSeconds, seconds <= maxTimestampSeconds, nanos >= 0, nanos <= 999_999_999 else { return nil }
        let s = Int(seconds)
        let days = s >= 0 ? s / 86400 : -((-s + 86399) / 86400)
        let rem = s - days * 86400
        let (y, m, d) = civilFromDays(days)
        return "\(pad(y, 4))-\(pad(m, 2))-\(pad(d, 2))T\(pad(rem / 3600, 2)):\(pad(rem % 3600 / 60, 2)):\(pad(rem % 60, 2))\(fraction(nanos))Z"
    }

    static func formatDuration(seconds: Int64, nanos: Int) -> String? {
        guard seconds >= -maxDurationSeconds, seconds <= maxDurationSeconds, nanos >= -999_999_999, nanos <= 999_999_999 else { return nil }
        if (seconds > 0 && nanos < 0) || (seconds < 0 && nanos > 0) { return nil }
        let negative = seconds < 0 || nanos < 0
        return "\(negative ? "-" : "")\(abs(seconds))\(fraction(abs(nanos)))s"
    }

    private static func digitsValue(_ bytes: ArraySlice<UInt8>) -> Int? {
        guard !bytes.isEmpty else { return nil }
        var v = 0
        for b in bytes {
            guard b >= 0x30, b <= 0x39 else { return nil }
            v = v * 10 + Int(b - 0x30)
        }
        return v
    }

    private static func parseFraction(_ bytes: ArraySlice<UInt8>) -> Int? {
        guard !bytes.isEmpty, bytes.count <= 9, let v = digitsValue(bytes) else { return nil }
        var n = v
        for _ in 0..<(9 - bytes.count) { n *= 10 }
        return n
    }

    /// RFC 3339 with `Z` or a numeric offset, optional fraction of 1...9 digits.
    static func parseTimestamp(_ text: String) -> (seconds: Int64, nanos: Int)? {
        let b = Array(text.utf8)
        guard b.count >= 20 else { return nil }
        guard b[4] == 0x2D, b[7] == 0x2D, b[10] == 0x54 || b[10] == 0x74, b[13] == 0x3A, b[16] == 0x3A else { return nil }
        guard let year = digitsValue(b[0..<4]), let month = digitsValue(b[5..<7]), let day = digitsValue(b[8..<10]),
              let hour = digitsValue(b[11..<13]), let minute = digitsValue(b[14..<16]), let second = digitsValue(b[17..<19]) else { return nil }
        guard year >= 1, month >= 1, month <= 12, day >= 1, day <= daysInMonth(year: year, month: month),
              hour <= 23, minute <= 59, second <= 59 else { return nil }
        var i = 19
        var nanos = 0
        if b[i] == 0x2E {
            var j = i + 1
            while j < b.count, b[j] >= 0x30, b[j] <= 0x39 { j += 1 }
            guard let n = parseFraction(b[(i + 1)..<j]) else { return nil }
            nanos = n
            i = j
        }
        guard i < b.count else { return nil }
        var offset = 0
        if (b[i] == 0x5A || b[i] == 0x7A), i == b.count - 1 {
            offset = 0
        } else if (b[i] == 0x2B || b[i] == 0x2D), b.count - i == 6, b[i + 3] == 0x3A,
                  let oh = digitsValue(b[(i + 1)..<(i + 3)]), let om = digitsValue(b[(i + 4)..<(i + 6)]), oh <= 23, om <= 59 {
            offset = (oh * 3600 + om * 60) * (b[i] == 0x2D ? -1 : 1)
        } else {
            return nil
        }
        let days = daysFromCivil(year: year, month: month, day: day)
        let seconds = Int64(days) * 86400 + Int64(hour * 3600 + minute * 60 + second - offset)
        guard seconds >= minTimestampSeconds, seconds <= maxTimestampSeconds else { return nil }
        return (seconds, nanos)
    }

    /// `-?digits[.digits]s`, up to nine fractional digits.
    static func parseDuration(_ text: String) -> (seconds: Int64, nanos: Int)? {
        var b = Array(text.utf8)
        guard b.count >= 2, b.last == 0x73 else { return nil }
        b.removeLast()
        var negative = false
        if b.first == 0x2D {
            negative = true
            b.removeFirst()
        }
        var whole = b[...], frac: ArraySlice<UInt8> = []
        if let dot = b.firstIndex(of: 0x2E) {
            whole = b[..<dot]
            frac = b[(dot + 1)...]
            guard !frac.isEmpty else { return nil }
        }
        guard whole.count <= 12, let secs = digitsValue(whole), Int64(secs) <= maxDurationSeconds else { return nil }
        var nanos = 0
        if !frac.isEmpty {
            guard let n = parseFraction(frac) else { return nil }
            nanos = n
        }
        if Int64(secs) == maxDurationSeconds, nanos != 0 { return nil }
        return negative ? (-Int64(secs), -nanos) : (Int64(secs), nanos)
    }

    // MARK: FieldMask paths

    static func camelCase(_ path: String) -> String {
        var out = ""
        var upperNext = false
        for ch in path {
            if ch == "_" {
                upperNext = true
            } else if upperNext {
                out.append(contentsOf: ch.uppercased())
                upperNext = false
            } else {
                out.append(ch)
            }
        }
        return out
    }

    static func snakeCase(_ path: String) -> String {
        var out = ""
        for ch in path {
            if ch.isUppercase {
                out.append("_")
                out.append(contentsOf: ch.lowercased())
            } else {
                out.append(ch)
            }
        }
        return out
    }
}
