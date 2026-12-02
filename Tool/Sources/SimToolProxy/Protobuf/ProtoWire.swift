import Foundation

/// A failure while reading protobuf wire bytes. Readers throw this; they never trap.
struct ProtoWireError: Error, CustomStringConvertible, LocalizedError {
    let message: String
    var description: String { message }
    var errorDescription: String? { message }

    static let truncated = ProtoWireError(message: "truncated protobuf data")
    static let overlongVarint = ProtoWireError(message: "varint longer than 10 bytes or overflowing 64 bits")
    static let invalidTag = ProtoWireError(message: "invalid field tag")
    static func unsupportedWireType(_ wireType: Int) -> ProtoWireError {
        ProtoWireError(message: "unsupported wire type \(wireType)")
    }
}

enum ProtoWireType: Int {
    case varint = 0
    case fixed64 = 1
    case lengthDelimited = 2
    case fixed32 = 5
}

/// One decoded value of a field; `bytes` is a range into the reader's buffer.
enum ProtoWireValue {
    case varint(UInt64)
    case fixed64(UInt64)
    case fixed32(UInt32)
    case bytes(Range<Int>)

    var wireType: ProtoWireType {
        switch self {
        case .varint: return .varint
        case .fixed64: return .fixed64
        case .fixed32: return .fixed32
        case .bytes: return .lengthDelimited
        }
    }
}

enum ProtoZigZag {
    static func encode32(_ v: Int32) -> UInt32 { UInt32(bitPattern: (v << 1) ^ (v >> 31)) }
    static func encode64(_ v: Int64) -> UInt64 { UInt64(bitPattern: (v << 1) ^ (v >> 63)) }
    static func decode32(_ v: UInt32) -> Int32 { Int32(bitPattern: (v >> 1) ^ (0 &- (v & 1))) }
    static func decode64(_ v: UInt64) -> Int64 { Int64(bitPattern: (v >> 1) ^ (0 &- (v & 1))) }
}

/// A bounds-checked cursor over a window of a byte buffer.
struct ProtoReader {
    static let maxFieldNumber = (1 << 29) - 1

    let bytes: [UInt8]
    private(set) var position: Int
    let end: Int

    init(_ data: Data) {
        let array = [UInt8](data)
        self.bytes = array
        self.position = 0
        self.end = array.count
    }

    init(bytes: [UInt8], range: Range<Int>) {
        self.bytes = bytes
        let lower = Swift.max(0, Swift.min(range.lowerBound, bytes.count))
        let upper = Swift.max(lower, Swift.min(range.upperBound, bytes.count))
        self.position = lower
        self.end = upper
    }

    var isAtEnd: Bool { position >= end }

    /// A reader over a sub-range of this reader's buffer (shares storage).
    func sub(_ range: Range<Int>) -> ProtoReader { ProtoReader(bytes: bytes, range: range) }

    func data(_ range: Range<Int>) -> Data {
        guard range.lowerBound >= 0, range.upperBound <= bytes.count, range.lowerBound <= range.upperBound else { return Data() }
        return Data(bytes[range])
    }

    func string(_ range: Range<Int>) -> String {
        guard range.lowerBound >= 0, range.upperBound <= bytes.count, range.lowerBound <= range.upperBound else { return "" }
        return String(decoding: bytes[range], as: UTF8.self)
    }

    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var count = 0
        while true {
            guard position < end else { throw ProtoWireError.truncated }
            let byte = bytes[position]
            position += 1
            count += 1
            if count == 10 && byte > 1 { throw ProtoWireError.overlongVarint }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            if count >= 10 { throw ProtoWireError.overlongVarint }
            shift += 7
        }
    }

    mutating func readFixed32() throws -> UInt32 {
        guard end - position >= 4 else { throw ProtoWireError.truncated }
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(bytes[position + i]) << UInt32(8 * i) }
        position += 4
        return v
    }

    mutating func readFixed64() throws -> UInt64 {
        guard end - position >= 8 else { throw ProtoWireError.truncated }
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(bytes[position + i]) << UInt64(8 * i) }
        position += 8
        return v
    }

    /// Reads a length prefix and returns the range of the payload, advancing past it.
    mutating func readLengthDelimited() throws -> Range<Int> {
        let length = try readVarint()
        guard length <= UInt64(end - position) else { throw ProtoWireError.truncated }
        let start = position
        position += Int(length)
        return start..<position
    }

    mutating func readTag() throws -> (number: Int, wireType: ProtoWireType) {
        let tag = try readVarint()
        guard tag >> 32 == 0 else { throw ProtoWireError.invalidTag }
        let number = Int(tag >> 3)
        guard number >= 1, number <= ProtoReader.maxFieldNumber else { throw ProtoWireError.invalidTag }
        let raw = Int(tag & 7)
        guard let wireType = ProtoWireType(rawValue: raw) else { throw ProtoWireError.unsupportedWireType(raw) }
        return (number, wireType)
    }

    /// The next field, or nil at the end of the window.
    mutating func next() throws -> (number: Int, value: ProtoWireValue)? {
        if isAtEnd { return nil }
        let (number, wireType) = try readTag()
        switch wireType {
        case .varint: return (number, .varint(try readVarint()))
        case .fixed64: return (number, .fixed64(try readFixed64()))
        case .fixed32: return (number, .fixed32(try readFixed32()))
        case .lengthDelimited: return (number, .bytes(try readLengthDelimited()))
        }
    }
}

struct ProtoWriter {
    private(set) var bytes: [UInt8] = []

    init() {}

    mutating func writeVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            bytes.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        bytes.append(UInt8(v))
    }

    mutating func writeTag(_ number: Int, _ wireType: ProtoWireType) {
        writeVarint(UInt64(number) << 3 | UInt64(wireType.rawValue))
    }

    mutating func writeFixed32(_ value: UInt32) {
        for i in 0..<4 { bytes.append(UInt8(truncatingIfNeeded: value >> UInt32(8 * i))) }
    }

    mutating func writeFixed64(_ value: UInt64) {
        for i in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(8 * i))) }
    }

    mutating func writeLengthDelimited(_ payload: [UInt8]) {
        writeVarint(UInt64(payload.count))
        bytes.append(contentsOf: payload)
    }

    mutating func writeRaw(_ payload: [UInt8]) { bytes.append(contentsOf: payload) }

    /// Writes `tag` + the wire value, where a `.bytes` payload is given inline.
    mutating func writeField(_ number: Int, varint value: UInt64) {
        writeTag(number, .varint)
        writeVarint(value)
    }

    mutating func writeField(_ number: Int, bytes payload: [UInt8]) {
        writeTag(number, .lengthDelimited)
        writeLengthDelimited(payload)
    }
}
