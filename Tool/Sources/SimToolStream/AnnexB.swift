import Foundation

/// Splits an H.264 Annex B byte stream — NAL units behind `00 00 01` or
/// `00 00 00 01` start codes, as `axe stream-video --format h264` writes a
/// device's picture — into NAL units, however the pipe cuts it.
public struct AnnexBReader: Sendable {
    private var buffer = Data()

    public init() {}

    /// The NAL units `data` completes: each one up to the next start code.
    /// The last one waits for the start code after it, or for `flush()`.
    public mutating func feed(_ data: Data) -> [Data] {
        buffer.append(data)
        var units: [Data] = []
        var starts = Self.startCodes(in: buffer)
        guard starts.count >= 2 else {
            // Bytes before the first start code are no NAL unit.
            if let first = starts.first, first.offset > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + first.offset)) }
            return []
        }
        let last = starts.removeLast()
        for (index, start) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1].offset : last.offset
            let from = start.offset + start.length
            if end > from { units.append(Data(buffer[(buffer.startIndex + from)..<(buffer.startIndex + end)])) }
        }
        buffer = Data(buffer[(buffer.startIndex + last.offset)...])
        return units
    }

    /// The unit still waiting for its end: the pipe went quiet after a whole
    /// access unit, so it is complete.
    public mutating func flush() -> Data? {
        guard let start = Self.startCodes(in: buffer).first else { return nil }
        let from = start.offset + start.length
        let unit = buffer.count > from ? Data(buffer[(buffer.startIndex + from)...]) : nil
        buffer.removeAll(keepingCapacity: true)
        return unit
    }

    static func startCodes(in data: Data) -> [(offset: Int, length: Int)] {
        var result: [(Int, Int)] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            while index + 2 < bytes.count {
                if bytes[index] == 0, bytes[index + 1] == 0 {
                    if bytes[index + 2] == 1 {
                        if index > 0, bytes[index - 1] == 0 {
                            result.append((index - 1, 4))
                        } else {
                            result.append((index, 3))
                        }
                        index += 3
                        continue
                    }
                }
                index += 1
            }
        }
        return result.map { (offset: $0.0, length: $0.1) }
    }
}

/// Groups NAL units into access units — one picture each — by the start of
/// the next picture: an access unit delimiter, parameter sets or SEI after a
/// slice, or a slice that starts at the first macroblock again.
public struct AccessUnitAssembler: Sendable {
    public struct AccessUnit: Equatable, Sendable {
        public var units: [Data]
        public var sps: Data?
        public var pps: Data?
        public var isKeyframe: Bool
    }

    private var current: [Data] = []
    private var hasSlice = false

    public init() {}

    public static func type(of unit: Data) -> UInt8 {
        unit.first.map { $0 & 0x1F } ?? 0
    }

    /// The access unit `unit` closes, if it starts the next one.
    public mutating func feed(_ unit: Data) -> AccessUnit? {
        guard !unit.isEmpty else { return nil }
        let type = Self.type(of: unit)
        var finished: AccessUnit?
        let startsPicture: Bool = switch type {
        case 9, 7, 8, 6: hasSlice
        case 1, 5: hasSlice && unit.count > 1 && (unit[unit.startIndex + 1] & 0x80) != 0
        default: false
        }
        if startsPicture { finished = flush() }
        current.append(unit)
        if type == 1 || type == 5 { hasSlice = true }
        return finished
    }

    /// The access unit gathered so far, if it holds a picture.
    public mutating func flush() -> AccessUnit? {
        defer {
            current.removeAll()
            hasSlice = false
        }
        guard hasSlice else { return nil }
        let sps = current.last { Self.type(of: $0) == 7 }
        let pps = current.last { Self.type(of: $0) == 8 }
        let slices = current.filter { [1, 5].contains(Self.type(of: $0)) }
        return AccessUnit(units: slices, sps: sps, pps: pps, isKeyframe: slices.contains { Self.type(of: $0) == 5 })
    }

    /// Annex B units as AVCC: each behind its 4-byte big-endian length.
    public static func avcc(_ units: [Data]) -> Data {
        var data = Data()
        for unit in units {
            var length = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(unit)
        }
        return data
    }
}

/// AXe's `raw` stream: a 4-byte big-endian length, then that many bytes of
/// JPEG, frame after frame.
public struct LengthPrefixedFrameReader: Sendable {
    private var buffer = Data()
    /// More than a screen's JPEG ever is: a length past it means the stream is out of step.
    public static let maxFrameBytes = 64 * 1024 * 1024

    public init() {}

    public mutating func feed(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var frames: [Data] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length = Int(buffer[start]) << 24 | Int(buffer[start + 1]) << 16 | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
            guard length > 0, length <= Self.maxFrameBytes else {
                throw StreamFormatError("A frame of \(length) bytes: the stream is out of step")
            }
            guard buffer.count >= 4 + length else { break }
            frames.append(Data(buffer[(start + 4)..<(start + 4 + length)]))
            buffer = Data(buffer[(start + 4 + length)...])
        }
        return frames
    }
}

public struct StreamFormatError: Error, LocalizedError {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
