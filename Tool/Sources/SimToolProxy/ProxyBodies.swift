import Foundation
import SimToolNetworkLogger

/// A body as the log shows it.
struct RenderedBody: Sendable, Equatable {
    var text: String?
    /// nil for text, `base64` for bytes that are not.
    var encoding: String?
    /// The message type it was read as, `none` without schemas; nil for HTTP.
    var schema: String?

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
    /// so a mock can replay it without schemas.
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
            return RenderedBody(text: clip(rendered.text), encoding: nil, schema: rendered.type)
        }
        if requireSchema { return RenderedBody(text: nil, encoding: nil, schema: "none") }
        if payload.isEmpty { return RenderedBody(text: "{}", encoding: nil, schema: "none") }
        if var value = RawProtoRenderer.render(Data(payload)) {
            if redactBodies { value = value.redactingKeys(where: isSensitiveKey) }
            return RenderedBody(text: clip(value.rendered(pretty: true)), encoding: nil, schema: "none")
        }
        return RenderedBody(text: Data(payload.prefix(previewBytes)).base64EncodedString(), encoding: "base64", schema: "none")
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
               var value = try? ProtoJSONValue.parse(text) {
                if redactBodies { value = value.redactingKeys(where: isSensitiveKey) }
                return RenderedBody(text: clip(value.rendered(pretty: true)), encoding: nil, schema: nil)
            }
            return RenderedBody(text: clip(text), encoding: nil, schema: nil)
        }
        let preview = NetworkLoggerRedactor.encodedPreview(data: Data(bytes), maxBytes: previewBytes)
        return RenderedBody(text: preview?.text, encoding: preview?.encoding, schema: nil)
    }

    private func clip(_ text: String) -> String {
        guard text.utf8.count > previewBytes else { return text }
        var cut = Substring(text).prefix(previewBytes)
        while cut.utf8.count > previewBytes { cut = cut.dropLast() }
        return String(cut) + "\n…"
    }
}

/// The project's protobuf schemas as the proxy uses them. Filled in by the
/// schema store (stage 2); without it the proxy shows numbered fields.
public final class ProxySchemas: @unchecked Sendable {
    let render: (_ path: String, _ isRequest: Bool, _ payload: [UInt8], _ keyRedaction: ((String) -> Bool)?) -> (text: String, type: String)?
    let sensitive: (_ path: String) -> Bool

    init(
        render: @escaping (_ path: String, _ isRequest: Bool, _ payload: [UInt8], _ keyRedaction: ((String) -> Bool)?) -> (text: String, type: String)?,
        sensitive: @escaping (_ path: String) -> Bool
    ) {
        self.render = render
        self.sensitive = sensitive
    }

    func render(path: String, isRequest: Bool, payload: [UInt8], keyRedaction: ((String) -> Bool)?) -> (text: String, type: String)? {
        render(path, isRequest, payload, keyRedaction)
    }

    func isSensitive(path: String) -> Bool { sensitive(path) }
}
