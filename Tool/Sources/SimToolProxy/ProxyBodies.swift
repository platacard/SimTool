import Foundation
import SimToolNetworkLogger

/// A body as the log shows it.
struct RenderedBody: Sendable, Equatable {
    var text: String?
    /// nil for text, `base64` for bytes that are not.
    var encoding: String?
    /// The message type it was read as, `none` without schemas; nil for HTTP.
    var schema: String?
    /// Whether its bytes may be kept beside the log (`rawMetadata.responseBase64`):
    /// it was read, and nothing in it was hidden as a secret — the bytes tell
    /// no more than the log does.
    var safeToKeep = false

    static let none = RenderedBody()
    /// A method marked sensitive: its bodies are not kept, only their sizes.
    static let withheld = RenderedBody(text: nil, encoding: nil, schema: nil)
}

/// How the proxy reads bodies for the log: gRPC messages through the
/// project's schemas when it has them (`ProxySchemas`), else as numbered
/// fields; HTTP bodies as JSON, text or base64. Secrets are hidden by key
/// name, and with schemas by the project's option marks.
public final class ProxyBodies: @unchecked Sendable {
    /// Rendered text kept per body.
    let previewBytes: Int
    let redaction: NetworkLoggerRedactionConfiguration
    /// Whether body members named like a secret are hidden.
    let redactBodies: Bool
    /// Without schemas, gRPC bodies are not kept at all.
    let requireSchema: Bool
    /// The project's schemas, when they are built; swapped as they change.
    private let lock = NSLock()
    private var _schemas: ProxySchemas?

    /// A response this small keeps its bytes (`rawMetadata.responseBase64`),
    /// so a mock can replay it without schemas — unless something in it was
    /// hidden (`RenderedBody.safeToKeep`).
    static let replayLimit = 16 * 1024

    public init(previewBytes: Int = 16 * 1024, redaction: NetworkLoggerRedactionConfiguration = NetworkLoggerRedactionConfiguration(), redactBodies: Bool = true, requireSchema: Bool = false) {
        self.previewBytes = previewBytes
        self.redaction = redaction
        self.redactBodies = redactBodies
        self.requireSchema = requireSchema
    }

    public var schemas: ProxySchemas? {
        get { lock.withLock { _schemas } }
        set { lock.withLock { _schemas = newValue } }
    }

    func isSensitiveKey(_ key: String) -> Bool {
        NetworkLoggerRedactor.isSensitive(key, sensitiveKeys: redaction.sensitiveKeys)
    }

    /// Whether the method is marked sensitive: its bodies are not kept.
    func isSensitive(path: String) -> Bool {
        schemas?.isSensitive(path: path) ?? false
    }

    func redactedURL(_ text: String) -> String {
        guard let url = URL(string: text) else { return text }
        return NetworkLoggerRedactor.redacted(url: url, configuration: redaction)
    }

    /// The first gRPC message of a body: decompressed, read through the
    /// method's schema or as numbered fields.
    func renderGRPC(path: String, isRequest: Bool, capture: BodyCapture, encoding: String?) -> RenderedBody {
        guard capture.messages > 0 else { return .none }
        var payload = capture.bytes
        if capture.firstMessageCompressed {
            guard let encoding, let unpacked = BodyDecompression.decompress(payload, encoding: encoding) else {
                return RenderedBody(text: "compressed with \(encoding ?? "an unnamed coding") — not unpacked", encoding: nil, schema: "none")
            }
            payload = unpacked
        }
        if let schemas, let rendered = schemas.render(path: path, isRequest: isRequest, payload: payload, keyRedaction: redactBodies ? isSensitiveKey : nil) {
            return RenderedBody(text: clip(rendered.text), encoding: nil, schema: rendered.type, safeToKeep: !rendered.hidden)
        }
        if requireSchema { return RenderedBody(text: nil, encoding: nil, schema: "none") }
        if payload.isEmpty { return RenderedBody(text: "{}", encoding: nil, schema: "none", safeToKeep: true) }
        if let value = RawProtoRenderer.render(Data(payload)) {
            let shown = redactBodies ? value.redactingKeys(where: isSensitiveKey) : value
            return RenderedBody(text: clip(shown.rendered(pretty: true)), encoding: nil, schema: "none", safeToKeep: shown == value)
        }
        return RenderedBody(text: Data(payload.prefix(previewBytes)).base64EncodedString(), encoding: "base64", schema: "none", safeToKeep: true)
    }

    /// An HTTP body: unpacked, JSON pretty-printed with its secrets hidden,
    /// other text as it is, bytes as base64.
    func renderHTTP(capture: BodyCapture, headers: [(String, String)]) -> RenderedBody {
        guard capture.totalBytes > 0 else { return .none }
        var bytes = capture.bytes
        if let coding = ExchangeRecorder.value("content-encoding", in: headers), coding.lowercased() != "identity" {
            guard !capture.truncated, let unpacked = BodyDecompression.decompress(bytes, encoding: coding) else {
                return RenderedBody(text: "\(coding)-compressed body — not unpacked", encoding: nil, schema: nil)
            }
            bytes = unpacked
        }
        let type = (ExchangeRecorder.value("content-type", in: headers) ?? "").lowercased()
        if let text = String(bytes: bytes, encoding: .utf8) {
            if type.contains("json") || text.first == "{" || text.first == "[",
               let value = try? ProtoJSONValue.parse(text) {
                let shown = redactBodies ? value.redactingKeys(where: isSensitiveKey) : value
                return RenderedBody(text: clip(shown.rendered(pretty: true)), encoding: nil, schema: nil, safeToKeep: shown == value)
            }
            return RenderedBody(text: clip(text), encoding: nil, schema: nil, safeToKeep: true)
        }
        let preview = NetworkLoggerRedactor.encodedPreview(data: Data(bytes), maxBytes: previewBytes)
        return RenderedBody(text: preview?.text, encoding: preview?.encoding, schema: nil, safeToKeep: preview != nil)
    }

    /// An HTTP body whole and unpacked; nil when the proxy kept only its
    /// start, or its encoding does not unpack.
    func wholeBody(_ capture: BodyCapture, headers: [(String, String)]) -> [UInt8]? {
        guard capture.totalBytes > 0, !capture.truncated else { return nil }
        if let coding = ExchangeRecorder.value("content-encoding", in: headers), coding.lowercased() != "identity" {
            return BodyDecompression.decompress(capture.bytes, encoding: coding)
        }
        return capture.bytes
    }

    private func clip(_ text: String) -> String {
        guard text.utf8.count > previewBytes else { return text }
        var cut = Substring(text).prefix(previewBytes)
        while cut.utf8.count > previewBytes { cut = cut.dropLast() }
        return String(cut) + "\n…"
    }
}

/// The project's protobuf schemas as the proxy uses them: a gRPC call's
/// messages read and written through its method's descriptors.
public final class ProxySchemas: @unchecked Sendable {
    let pool: DescriptorPool
    let sensitive: SensitiveOptions?
    /// The version the set was built for (`network.protobuf.cacheKey`).
    public let key: String?

    public init(pool: DescriptorPool, sensitive: SensitiveOptions?, key: String?) {
        self.pool = pool
        self.sensitive = sensitive
        self.key = key
    }

    func method(_ path: String) -> MethodDescriptor? {
        pool.method(path: path)
    }

    /// A message as proto3 JSON, its sensitive parts hidden: nil when the
    /// method is unknown or the bytes are not its message. `hidden`: whether
    /// any part was — read off the marker, so a message that says
    /// `"<redacted>"` itself counts as one that hid something.
    func render(path: String, isRequest: Bool, payload: [UInt8], keyRedaction: ((String) -> Bool)?) -> (text: String, type: String, hidden: Bool)? {
        guard let method = method(path) else { return nil }
        let type = isRequest ? method.inputType : method.outputType
        let options = ProtoJSON.DecodeOptions(redaction: sensitive, keyRedaction: keyRedaction)
        guard let value = try? ProtoJSON.decode(Data(payload), messageType: type, pool: pool, options: options) else { return nil }
        let text = value.rendered(pretty: true)
        return (text, type, text.contains("\"\(ProtoJSON.redactedText)\""))
    }

    func isSensitive(path: String) -> Bool {
        guard let sensitive, let method = method(path) else { return false }
        return sensitive.isSensitive(method: method)
    }

    /// Whether the method streams either way; nil when it is unknown.
    func isStreaming(path: String) -> Bool? {
        method(path).map { $0.clientStreaming || $0.serverStreaming }
    }

    /// A request message as JSON, unredacted — what a mock's `matchBody` is
    /// matched against.
    func decodeRequest(path: String, payload: [UInt8]) -> ProtoJSONValue? {
        guard let method = method(path) else { return nil }
        return try? ProtoJSON.decode(Data(payload), messageType: method.inputType, pool: pool)
    }

    /// A response message from a mock's JSON body.
    func encodeResponse(path: String, json: ProtoJSONValue) throws -> Data {
        guard let method = method(path) else { throw ProtoJSONError("no schema for \(path)") }
        return try ProtoJSON.encode(json, messageType: method.outputType, pool: pool)
    }

    func methods(matching glob: String) -> [MethodDescriptor] {
        pool.methods(matching: glob)
    }
}
