import Foundation

/// What the proxy reads of a TLS ClientHello before it answers it: the name
/// the app asked for (SNI) and the protocols it offers (ALPN). NIO reads the
/// SNI alone; the proxy needs both — it opens TLS to the backend with the
/// app's own offer and gives the app what the backend chose.
struct ClientHello: Equatable {
    var serverName: String?
    var applicationProtocols: [String]

    enum Parse: Equatable {
        /// The first bytes are not a TLS handshake record: another protocol.
        case notTLS
        /// A handshake that is not complete yet.
        case needMore
        /// A handshake record that does not read as a ClientHello.
        case malformed
        case hello(ClientHello)
    }

    /// The most bytes buffered while waiting for a ClientHello.
    static let limit = 64 * 1024

    /// Reads the ClientHello from the start of `bytes`: the records of type
    /// handshake, their fragments put together, up to the end of the first
    /// handshake message.
    static func parse(_ bytes: [UInt8]) -> Parse {
        guard let first = bytes.first else { return .needMore }
        guard first == 0x16 else { return .notTLS }
        var handshake: [UInt8] = []
        var offset = 0
        while true {
            guard bytes.count >= offset + 5 else { return bytes.count > limit ? .malformed : .needMore }
            guard bytes[offset] == 0x16, bytes[offset + 1] == 0x03 else { return offset == 0 ? .notTLS : .malformed }
            let length = Int(bytes[offset + 3]) << 8 | Int(bytes[offset + 4])
            guard length > 0, length <= 16_384 + 2_048 else { return .malformed }
            guard bytes.count >= offset + 5 + length else { return bytes.count > limit ? .malformed : .needMore }
            handshake.append(contentsOf: bytes[(offset + 5)..<(offset + 5 + length)])
            offset += 5 + length
            if handshake.count >= 4 {
                guard handshake[0] == 0x01 else { return .malformed }
                let messageLength = Int(handshake[1]) << 16 | Int(handshake[2]) << 8 | Int(handshake[3])
                guard messageLength <= limit else { return .malformed }
                if handshake.count >= 4 + messageLength {
                    return parseClientHello(Array(handshake[4..<(4 + messageLength)])).map(Parse.hello) ?? .malformed
                }
            }
            if offset > limit { return .malformed }
        }
    }

    /// The body of a ClientHello message.
    static func parseClientHello(_ body: [UInt8]) -> ClientHello? {
        var reader = ByteReader(body)
        guard reader.skip(2), reader.skip(32),      // legacy_version, random
              let sessionLength = reader.u8(), reader.skip(Int(sessionLength)),
              let suitesLength = reader.u16(), reader.skip(Int(suitesLength)),
              let compressionLength = reader.u8(), reader.skip(Int(compressionLength)) else { return nil }
        var hello = ClientHello(serverName: nil, applicationProtocols: [])
        // A ClientHello without extensions is allowed (TLS 1.2 and older).
        guard !reader.isAtEnd else { return hello }
        guard let extensionsLength = reader.u16(), var extensions = reader.sub(Int(extensionsLength)) else { return nil }
        while !extensions.isAtEnd {
            guard let type = extensions.u16(), let length = extensions.u16(), var data = extensions.sub(Int(length)) else { return nil }
            switch type {
            case 0x0000: // server_name
                guard let listLength = data.u16(), var list = data.sub(Int(listLength)) else { return nil }
                while !list.isAtEnd {
                    guard let kind = list.u8(), let nameLength = list.u16(), let name = list.bytes(Int(nameLength)) else { return nil }
                    if kind == 0, hello.serverName == nil, let text = String(bytes: name, encoding: .ascii), !text.isEmpty {
                        hello.serverName = text.lowercased()
                    }
                }
            case 0x0010: // application_layer_protocol_negotiation
                guard let listLength = data.u16(), var list = data.sub(Int(listLength)) else { return nil }
                while !list.isAtEnd {
                    guard let protocolLength = list.u8(), let name = list.bytes(Int(protocolLength)) else { return nil }
                    if let text = String(bytes: name, encoding: .utf8), !text.isEmpty { hello.applicationProtocols.append(text) }
                }
            default:
                break
            }
        }
        return hello
    }
}

/// Bounds-checked reading of untrusted bytes.
struct ByteReader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var isAtEnd: Bool { offset >= bytes.count }
    var remaining: Int { bytes.count - offset }

    mutating func u8() -> UInt8? {
        guard offset < bytes.count else { return nil }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u16() -> UInt16? {
        guard offset + 2 <= bytes.count else { return nil }
        defer { offset += 2 }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    mutating func skip(_ count: Int) -> Bool {
        guard count >= 0, offset + count <= bytes.count else { return false }
        offset += count
        return true
    }

    mutating func bytes(_ count: Int) -> [UInt8]? {
        guard count >= 0, offset + count <= bytes.count else { return nil }
        defer { offset += count }
        return Array(bytes[offset..<(offset + count)])
    }

    mutating func sub(_ count: Int) -> ByteReader? {
        bytes(count).map(ByteReader.init)
    }
}
