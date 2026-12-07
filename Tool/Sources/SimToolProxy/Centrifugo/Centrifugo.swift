import Foundation
import SimToolCore
import SimToolNetworkLogger

/// Centrifugo's client protocol on a WebSocket, as the proxy reads and writes
/// it: with the `centrifuge-protobuf` subprotocol a binary frame carries
/// varint-delimited `Command`s (app → server) or `Reply`s (server → app),
/// read through the descriptor of Centrifugo's public `client.proto`; the
/// JSON protocol sends the same as JSON objects, one per line.
enum Centrifugo {
    static let subprotocol = "centrifuge-protobuf"
    static let commandType = "centrifugal.centrifuge.protocol.Command"
    static let replyType = "centrifugal.centrifuge.protocol.Reply"

    static let pool: DescriptorPool? = Data(base64Encoded: CentrifugoDescriptor.descriptorSetBase64).flatMap { try? DescriptorPool(descriptorSets: [$0]) }

    /// One event of the protocol, as a session shows it.
    struct Event: Equatable {
        var kind: NetworkLoggerStreamEventKind
        var channel: String?
        /// A publication's data, or the whole command or reply as JSON.
        var payload: String?
        var payloadEncoding: String?
        var code: Int?
        var reason: String?
        var metadata: [String: String] = [:]
    }

    // MARK: - Frames

    /// The varint-delimited messages of a binary frame; nil when it is not one.
    static func split(_ bytes: [UInt8]) -> [[UInt8]]? {
        var messages: [[UInt8]] = []
        var offset = 0
        while offset < bytes.count {
            var length = 0, shift = 0
            while true {
                guard offset < bytes.count, shift < 35 else { return nil }
                let byte = bytes[offset]
                offset += 1
                length |= Int(byte & 0x7F) << shift
                if byte & 0x80 == 0 { break }
                shift += 7
            }
            guard length >= 0, offset + length <= bytes.count else { return nil }
            messages.append(Array(bytes[offset..<(offset + length)]))
            offset += length
        }
        return messages
    }

    static func delimited(_ message: [UInt8]) -> [UInt8] {
        var prefix: [UInt8] = []
        var value = message.count
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value > 0 { byte |= 0x80 }
            prefix.append(byte)
        } while value > 0
        return prefix + message
    }

    /// A publication on `channel` as the server pushes it — no offset, so
    /// the client's position in the channel's history does not move.
    static func publication(channel: String, data: [UInt8], tags: [String: String], json: Bool) throws -> [UInt8] {
        if json {
            let payload = (try? ProtoJSONValue.parse(String(decoding: data, as: UTF8.self))) ?? .string(String(decoding: data, as: UTF8.self))
            var pub: [(key: String, value: ProtoJSONValue)] = [("data", payload)]
            if !tags.isEmpty { pub.append(("tags", .object(tags.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) }))) }
            let reply = ProtoJSONValue.object([("push", .object([("channel", .string(channel)), ("pub", .object(pub))]))])
            return Array(reply.rendered(pretty: false).utf8)
        }
        guard let pool else { throw SimToolError("Centrifugo's protocol did not load") }
        var pub: [(key: String, value: ProtoJSONValue)] = [("data", .string(Data(data).base64EncodedString()))]
        if !tags.isEmpty { pub.append(("tags", .object(tags.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) }))) }
        let reply = ProtoJSONValue.object([("push", .object([("channel", .string(channel)), ("pub", .object(pub))]))])
        return delimited(Array(try ProtoJSON.encode(reply, messageType: replyType, pool: pool)))
    }

    // MARK: - Reading

    /// Reads one session's frames, both ways: what each command was, so its
    /// reply is told by its id.
    final class Reader {
        /// Command id → what it asked and on which channel.
        private var asked: [Int: (method: String, channel: String?)] = [:]
        let json: Bool
        let isSensitiveKey: (String) -> Bool

        init(json: Bool, isSensitiveKey: @escaping (String) -> Bool) {
            self.json = json
            self.isSensitiveKey = isSensitiveKey
        }

        /// The events of a frame from the app; nil when it does not read.
        func commands(_ bytes: [UInt8]) -> [Event]? {
            values(bytes, type: commandType)?.map(command)
        }

        /// The events of a frame from the server; nil when it does not read.
        func replies(_ bytes: [UInt8]) -> [Event]? {
            values(bytes, type: replyType)?.map(reply)
        }

        private func values(_ bytes: [UInt8], type: String) -> [ProtoJSONValue]? {
            if json {
                let lines = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
                let parsed = lines.compactMap { try? ProtoJSONValue.parse(String($0)) }
                return parsed.count == lines.count ? parsed : nil
            }
            guard let pool, let messages = split(bytes) else { return nil }
            var values: [ProtoJSONValue] = []
            for message in messages {
                guard let value = try? ProtoJSON.decode(Data(message), messageType: type, pool: pool) else { return nil }
                values.append(value)
            }
            return values
        }

        private func rendered(_ value: ProtoJSONValue) -> String {
            value.redactingKeys(where: isSensitiveKey).rendered(pretty: true)
        }

        private func command(_ value: ProtoJSONValue) -> Event {
            let id = value["id"].flatMap { Int($0.stringValue ?? "") ?? $0.numberValue }
            let members = value.memberKeys.filter { $0 != "id" }
            // An empty command answers the server's ping.
            guard let method = members.first else { return Event(kind: "pong") }
            let body = value[method]
            let channel = body?["channel"]?.stringValue
            if let id { asked[id] = (method, channel) }
            switch method {
            case "subscribe": return Event(kind: .subscribing, channel: channel, payload: rendered(value))
            case "unsubscribe": return Event(kind: "unsubscribe", channel: channel, payload: rendered(value))
            case "publish": return publicationEvent(kind: "publish", channel: channel, data: body?["data"], tags: nil, offset: nil, info: nil)
            default: return Event(kind: NetworkLoggerStreamEventKind(method), channel: channel, payload: rendered(value))
            }
        }

        private func reply(_ value: ProtoJSONValue) -> Event {
            let id = value["id"].flatMap { Int($0.stringValue ?? "") ?? $0.numberValue }
            let members = value.memberKeys.filter { $0 != "id" }
            // An empty reply is the server's ping.
            guard let key = members.first else { return Event(kind: "ping") }
            let asked = id.flatMap { self.asked.removeValue(forKey: $0) }
            let body = value[key]
            switch key {
            case "push":
                return push(body ?? .object([]))
            case "error":
                let code = body?["code"]?.numberValue
                let message = body?["message"]?.stringValue
                if asked?.method == "subscribe" {
                    return Event(kind: .subscriptionError, channel: asked?.channel, payload: rendered(value), code: code, reason: message)
                }
                return Event(kind: "replyError", channel: asked?.channel, payload: rendered(value), code: code, reason: message)
            case "connect":
                var metadata: [String: String] = [:]
                for field in ["client", "version", "ping", "pong", "expires", "ttl"] {
                    if let text = body?[field]?.scalarText { metadata[field] = text }
                }
                return Event(kind: .connected, payload: rendered(value), metadata: metadata)
            case "subscribe":
                var metadata: [String: String] = [:]
                for field in ["recoverable", "recovered", "offset", "epoch", "positioned"] {
                    if let text = body?[field]?.scalarText { metadata[field] = text }
                }
                return Event(kind: .subscribed, channel: asked?.channel, payload: rendered(value), metadata: metadata)
            case "unsubscribe":
                return Event(kind: .unsubscribed, channel: asked?.channel, payload: rendered(value))
            default:
                return Event(kind: NetworkLoggerStreamEventKind(key), channel: asked?.channel, payload: rendered(value))
            }
        }

        private func push(_ push: ProtoJSONValue) -> Event {
            let channel = push["channel"]?.stringValue
            if let pub = push["pub"] {
                return publicationEvent(kind: "publication", channel: channel, data: pub["data"], tags: pub["tags"], offset: pub["offset"], info: pub["info"])
            }
            if let disconnect = push["disconnect"] {
                return Event(kind: "disconnect", channel: channel, payload: disconnect.rendered(pretty: true), code: disconnect["code"]?.numberValue, reason: disconnect["reason"]?.stringValue)
            }
            for (key, kind) in [("join", "join"), ("leave", "leave"), ("unsubscribe", "unsubscribed"), ("subscribe", "subscribed"), ("message", "message"), ("refresh", "refresh"), ("connect", "connect")] {
                if let body = push[key] {
                    return Event(kind: NetworkLoggerStreamEventKind(kind), channel: channel, payload: rendered(body))
                }
            }
            return Event(kind: "push", channel: channel, payload: rendered(push))
        }

        /// A publication's data as text when it is text — the application's
        /// own JSON, usually — else base64.
        private func publicationEvent(kind: NetworkLoggerStreamEventKind, channel: String?, data: ProtoJSONValue?, tags: ProtoJSONValue?, offset: ProtoJSONValue?, info: ProtoJSONValue?) -> Event {
            var event = Event(kind: kind, channel: channel)
            if json {
                event.payload = data.map { $0.redactingKeys(where: isSensitiveKey).rendered(pretty: true) }
            } else if let base64 = data?.stringValue, let bytes = Data(base64Encoded: base64) {
                if let text = String(data: bytes, encoding: .utf8) {
                    event.payload = (try? ProtoJSONValue.parse(text)).map { $0.redactingKeys(where: isSensitiveKey).rendered(pretty: true) } ?? text
                } else {
                    event.payload = base64
                    event.payloadEncoding = "base64"
                }
            }
            if let offset = offset?.scalarText { event.metadata["offset"] = offset }
            if case let .object(members)? = tags {
                for member in members { event.metadata["tag." + member.key] = member.value.scalarText ?? member.value.rendered(pretty: false) }
            }
            if let client = info?["client"]?.stringValue { event.metadata["info.client"] = client }
            if let user = info?["user"]?.stringValue { event.metadata["info.user"] = user }
            return event
        }
    }
}

extension ProtoJSONValue {
    var memberKeys: [String] {
        if case let .object(members) = self { return members.map(\.key) }
        return []
    }

    var numberValue: Int? {
        switch self {
        case let .number(text): return Int(text) ?? Double(text).map { Int($0) }
        case let .string(text): return Int(text)
        default: return nil
        }
    }

    /// A scalar as text: a number's or a bool's literal, a string as it is.
    var scalarText: String? {
        switch self {
        case let .string(text): return text
        case let .number(text): return text
        case let .bool(value): return value ? "true" : "false"
        default: return nil
        }
    }
}
