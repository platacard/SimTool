import Compression
import Foundation

/// One gRPC message off the wire: the 5-byte prefix (compressed flag, length)
/// stripped.
struct GRPCMessage: Equatable {
    var compressed: Bool
    var payload: [UInt8]

    /// The message with its prefix, as it goes on the wire.
    var framed: [UInt8] {
        let length = UInt32(payload.count)
        return [compressed ? 1 : 0, UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)] + payload
    }
}

/// Cuts a gRPC body into its length-prefixed messages, whatever DATA frames
/// carried them: a message split across frames waits for its rest, several in
/// one frame come out one by one.
struct GRPCMessageReader {
    private var buffer: [UInt8] = []
    /// A message longer than this is not held for the log: it passes through
    /// and the reader only counts it (`oversized`).
    let limit: Int
    private var skipping = 0
    private(set) var oversized = 0

    init(limit: Int = 16 * 1_048_576) {
        self.limit = limit
    }

    /// Bytes held: an incomplete message.
    var pending: Int { buffer.count }

    mutating func append(_ bytes: [UInt8]) -> [GRPCMessage] {
        var input = bytes[...]
        if skipping > 0 {
            let skipped = min(skipping, input.count)
            skipping -= skipped
            input = input.dropFirst(skipped)
        }
        buffer.append(contentsOf: input)
        var messages: [GRPCMessage] = []
        var offset = 0
        while buffer.count - offset >= 5 {
            let length = Int(buffer[offset + 1]) << 24 | Int(buffer[offset + 2]) << 16 | Int(buffer[offset + 3]) << 8 | Int(buffer[offset + 4])
            if length > limit {
                oversized += 1
                let available = buffer.count - offset - 5
                skipping = max(0, length - available)
                offset = min(buffer.count, offset + 5 + length)
                continue
            }
            guard buffer.count - offset - 5 >= length else { break }
            messages.append(GRPCMessage(compressed: buffer[offset] & 1 == 1, payload: Array(buffer[(offset + 5)..<(offset + 5 + length)])))
            offset += 5 + length
        }
        if offset > 0 { buffer.removeFirst(offset) }
        return messages
    }
}

/// gRPC's status codes, by number and by the names mock rules use.
enum GRPCStatus {
    static let names = [
        "ok", "cancelled", "unknown", "invalidArgument", "deadlineExceeded", "notFound", "alreadyExists",
        "permissionDenied", "resourceExhausted", "failedPrecondition", "aborted", "outOfRange",
        "unimplemented", "internal", "unavailable", "dataLoss", "unauthenticated",
    ]

    /// `unavailable`, `UNAVAILABLE`, `14` → 14.
    static func code(named name: String) -> Int? {
        let text = name.trimmingCharacters(in: .whitespaces)
        if let number = Int(text), (0...16).contains(number) { return number }
        let folded = text.replacingOccurrences(of: "_", with: "").lowercased()
        return names.firstIndex { $0.lowercased() == folded }
    }

    /// `grpc-message` is percent-encoded on the wire.
    static func decodeMessage(_ raw: String) -> String {
        raw.removingPercentEncoding ?? raw
    }

    static func encodeMessage(_ text: String) -> String {
        var allowed = CharacterSet(charactersIn: " ")
        allowed.formUnion(CharacterSet(charactersIn: UnicodeScalar(0x20)!...UnicodeScalar(0x7E)!))
        allowed.remove("%")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}

/// Unpacks a compressed body for the log; what goes on is never changed.
enum BodyDecompression {
    /// At most this many bytes come out of one body.
    static let outputLimit = 8 * 1_048_576

    /// `gzip` (RFC 1952) or `deflate` (zlib, RFC 1950, or raw); nil when the
    /// coding is another one or the bytes do not unpack.
    static func decompress(_ bytes: [UInt8], encoding: String) -> [UInt8]? {
        switch encoding.lowercased() {
        case "gzip", "x-gzip":
            guard let start = gzipPayloadStart(bytes), bytes.count >= start + 8 else { return nil }
            return inflate(Array(bytes[start..<(bytes.count - 8)]))
        case "deflate":
            // zlib-wrapped as the RFC says, or raw as some servers send it.
            if bytes.count > 6, bytes[0] & 0x0F == 8, (UInt16(bytes[0]) << 8 | UInt16(bytes[1])) % 31 == 0 {
                return inflate(Array(bytes[2..<(bytes.count - 4)]))
            }
            return inflate(bytes)
        default:
            return nil
        }
    }

    private static func gzipPayloadStart(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var offset = 10
        if flags & 0x04 != 0 {
            guard bytes.count >= offset + 2 else { return nil }
            offset += 2 + (Int(bytes[offset]) | Int(bytes[offset + 1]) << 8)
        }
        if flags & 0x08 != 0 {
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x10 != 0 {
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x02 != 0 { offset += 2 }
        return offset <= bytes.count ? offset : nil
    }

    /// Raw DEFLATE, through the Compression framework.
    static func inflate(_ bytes: [UInt8]) -> [UInt8]? {
        guard !bytes.isEmpty else { return [] }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(stream) }
        let chunk = 64 * 1024
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { output.deallocate() }
        var result: [UInt8] = []
        return bytes.withUnsafeBufferPointer { input -> [UInt8]? in
            guard let base = input.baseAddress else { return nil }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = input.count
            while true {
                stream.pointee.dst_ptr = output
                stream.pointee.dst_size = chunk
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                result.append(contentsOf: UnsafeBufferPointer(start: output, count: chunk - stream.pointee.dst_size))
                if result.count > outputLimit { return nil }
                switch status {
                case COMPRESSION_STATUS_END: return result
                case COMPRESSION_STATUS_OK:
                    if stream.pointee.src_size == 0, stream.pointee.dst_size == chunk { return result }
                default: return nil
                }
            }
        }
    }
}

/// Where a gRPC body passed on stands: inside a message, or between two —
/// where SimTool may put a message of its own without cutting one in half.
struct GRPCBoundaryTracker {
    private var prefix: [UInt8] = []
    private var remaining = 0

    var atBoundary: Bool { prefix.isEmpty && remaining == 0 }

    mutating func consume(_ bytes: [UInt8]) {
        var index = 0
        while index < bytes.count {
            if remaining > 0 {
                let take = min(remaining, bytes.count - index)
                remaining -= take
                index += take
                continue
            }
            prefix.append(bytes[index])
            index += 1
            if prefix.count == 5 {
                remaining = Int(prefix[1]) << 24 | Int(prefix[2]) << 16 | Int(prefix[3]) << 8 | Int(prefix[4])
                prefix.removeAll()
            }
        }
    }
}

/// A stream the proxy holds open: one SimTool may write into, end or cut.
public struct OpenStream: Codable, Equatable, Sendable {
    /// The session's id, as its events carry it (`stream.sessionId`).
    public var session: String
    /// `grpc` or `websocket`.
    public var kind: String = "grpc"
    public var path: String
    public var host: String
    /// Answered by a mock rule, not the backend.
    public var mockRuleId: String?
    /// A WebSocket's subprotocol, as the backend chose it.
    public var subprotocol: String?
    public var since: String
}
