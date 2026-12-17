import Foundation
import SimToolNetworkLogger

/// One event the proxy saw, with the launch its connection came from: the
/// user name in the app's `SIMTOOL_PROXY_URL`. The server attributes it.
public struct ProxyRecord: Sendable {
    public var event: NetworkLoggerEvent
    public var launchLabel: String?

    public init(event: NetworkLoggerEvent, launchLabel: String?) {
        self.event = event
        self.launchLabel = launchLabel
    }
}

/// How long the parts of a connection's setup took, attached to the first
/// call on it (`rawMetadata.timing`).
struct ConnectionTiming: Sendable, Equatable {
    var connectMs: Double?
    var upstreamTLSMs: Double?
    var clientTLSMs: Double?
    var leafMs: Double?
}

/// Where a connection came from and goes to.
struct ConnectionFacts: Sendable {
    var host: String
    var port: Int
    var launchLabel: String?
    var httpVersion: String
    /// The backend's IP address the proxy reached (IPv6 or IPv4): what a
    /// host's DNS gave is not always what answers.
    var address: String? = nil
}

/// A body as seen on one side of an exchange: the first bytes (or gRPC
/// messages) for the log, and how much passed in all.
struct BodyCapture: Sendable {
    /// What is kept to render: an HTTP body's first bytes, or the first gRPC
    /// message's payload.
    var bytes: [UInt8] = []
    var totalBytes = 0
    var messages = 0
    var firstMessageCompressed = false
    /// The size of the first gRPC message, without its prefix.
    var firstSize = 0
    var truncated = false

    static let limit = 1_048_576

    mutating func append(_ chunk: [UInt8]) {
        totalBytes += chunk.count
        let room = Self.limit - bytes.count
        if room > 0 { bytes.append(contentsOf: chunk.prefix(room)) }
        if chunk.count > room { truncated = true }
    }
}

/// A finished exchange on HTTP/2: what the app asked and what it was answered.
struct ExchangeFacts: Sendable {
    var id: String
    var connection: ConnectionFacts
    var timing: ConnectionTiming?
    var startedAt: Date
    var endedAt: Date
    /// When the request went to the backend and its last frame came back.
    var upstreamStart: Date?
    var upstreamEnd: Date?
    var requestHeaders: [(String, String)]
    var responseHeaders: [(String, String)]?
    var trailers: [(String, String)]?
    var request = BodyCapture()
    var response = BodyCapture()
    var error: String?
    var mockRuleId: String?
    /// The request's fields as they went to the backend, when a rule changed
    /// them (`requestHeaders` is what the app sent), and what it changed.
    var sentHeaders: [(String, String)]? = nil
    var headerChanges: [HeaderChange] = []
}

/// One gRPC message of a stream, or its lifecycle.
struct StreamFacts: Sendable {
    enum Kind: Sendable {
        case connected
        case message(direction: NetworkLoggerStreamDirection, payload: [UInt8], compressed: Bool, size: Int)
        case disconnected(code: Int?, reason: String?)
        case error(String)
    }

    var exchangeId: String
    var sequence: Int
    var connection: ConnectionFacts
    var path: String
    var requestHeaders: [(String, String)]
    var responseHeaders: [(String, String)]?
    var at: Date
    var since: Date?
    var kind: Kind
    var mockRuleId: String?
    /// What the session's event says beyond the wire: a message SimTool put
    /// in, an end it made.
    var metadata: [String: String] = [:]
    /// The request's fields as they went to the backend, when a rule changed
    /// them, and what it changed: said where the session starts.
    var sentHeaders: [(String, String)]? = nil
    var headerChanges: [HeaderChange] = []
}

/// Builds the log's events from what the proxy saw, off the event loops: the
/// bytes are passed on before anything here is rendered. Events leave in
/// batches about every 50 ms.
final class ExchangeRecorder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "simtool.proxy.recorder", qos: .utility)
    private let deliver: @Sendable ([ProxyRecord]) -> Void
    private let bodies: ProxyBodies
    let images: KeptImages
    private var pending: [ProxyRecord] = []
    private var flushScheduled = false

    init(bodies: ProxyBodies, images: KeptImages = KeptImages(), deliver: @escaping @Sendable ([ProxyRecord]) -> Void) {
        self.bodies = bodies
        self.images = images
        self.deliver = deliver
    }

    func exchange(_ facts: ExchangeFacts) {
        queue.async { [self] in emit(ProxyRecord(event: event(for: facts), launchLabel: facts.connection.launchLabel)) }
    }

    func stream(_ facts: StreamFacts) {
        queue.async { [self] in emit(ProxyRecord(event: event(for: facts), launchLabel: facts.connection.launchLabel)) }
    }

    /// A connection that went through as it is: to a host the proxy does not
    /// decrypt, or could not.
    func tunnel(_ connection: ConnectionFacts, startedAt: Date, endedAt: Date, bytesUp: Int, bytesDown: Int, mode: String, note: String?, error: String?) {
        queue.async { [self] in
            var raw: [String: NetworkLoggerJSONValue] = [
                "source": .string("proxy"),
                "mode": .string(mode),
                "bytesUp": .number(Double(bytesUp)),
                "bytesDown": .number(Double(bytesDown)),
            ]
            if let note { raw["note"] = .string(note) }
            if let address = connection.address { raw["address"] = .string(address) }
            let authority = Self.authority(connection.host, connection.port)
            // Stamped when it ended, as a logger stamps a call: the viewer
            // works the start out from the duration.
            let event = NetworkLoggerEvent(
                timestamp: NetworkLoggerTimestamp.string(from: endedAt),
                networkProtocol: "tunnel",
                durationMilliseconds: endedAt.timeIntervalSince(startedAt) * 1000,
                request: NetworkLoggerRequest(method: "CONNECT", host: connection.host, path: authority, bodyByteCount: bytesUp),
                response: error == nil ? NetworkLoggerResponse(statusCode: 200, bodyByteCount: bytesDown) : nil,
                error: error.map { NetworkLoggerError(domain: "proxy", message: $0) },
                rawMetadata: raw
            )
            emit(ProxyRecord(event: event, launchLabel: connection.launchLabel))
        }
    }

    /// One event of a WebSocket session: the upgrade (with its headers), a
    /// message, a ping, the close.
    func websocket(_ connection: ConnectionFacts, url: String, path: String, headers: [(String, String)], stream: NetworkLoggerStream, since: Date?, error: String?) {
        let now = Date()
        queue.async { [self] in
            var request = NetworkLoggerRequest(method: "GET", url: bodies.redactedURL(url), host: connection.host, path: path)
            if !headers.isEmpty { request.headers = fields(headers) }
            let event = NetworkLoggerEvent(
                timestamp: NetworkLoggerTimestamp.string(from: now),
                networkProtocol: .websocket,
                durationMilliseconds: since.map { now.timeIntervalSince($0) * 1000 } ?? 0,
                request: request,
                error: error.map { NetworkLoggerError(domain: "proxy", message: $0) },
                rawMetadata: ["source": .string("proxy"), "httpVersion": .string("1.1")],
                stream: stream
            )
            emit(ProxyRecord(event: event, launchLabel: connection.launchLabel))
        }
    }

    /// The app refused the proxy's certificate for a host it decrypts.
    func tlsFailure(_ connection: ConnectionFacts, at: Date, reason: String) {
        queue.async { [self] in
            let event = NetworkLoggerEvent(
                timestamp: NetworkLoggerTimestamp.string(from: at),
                networkProtocol: "tls",
                durationMilliseconds: 0,
                request: NetworkLoggerRequest(host: connection.host, path: Self.authority(connection.host, connection.port)),
                error: NetworkLoggerError(domain: "tls", message: reason),
                rawMetadata: ["source": .string("proxy")]
            )
            emit(ProxyRecord(event: event, launchLabel: connection.launchLabel))
        }
    }

    /// Waits for what was handed in so far to be delivered (tests, stop).
    func drain() {
        queue.sync { flush() }
    }

    private func emit(_ record: ProxyRecord) {
        pending.append(record)
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [self] in flush() }
    }

    private func flush() {
        flushScheduled = false
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll()
        deliver(batch)
    }

    // MARK: - Events

    static func authority(_ host: String, _ port: Int) -> String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    static func value(_ name: String, in headers: [(String, String)]) -> String? {
        headers.first { $0.0.lowercased() == name }?.1
    }

    /// Fields without the pseudo-headers, repeated names joined as HTTP does.
    func fields(_ headers: [(String, String)]) -> [String: String] {
        var result: [String: String] = [:]
        for (name, value) in headers where !name.hasPrefix(":") {
            let key = name.lowercased()
            result[key] = result[key].map { $0 + ", " + value } ?? value
        }
        return NetworkLoggerRedactor.redacted(result, configuration: bodies.redaction)
    }

    /// A rule's changes to a request's headers, by name: `from` what the app
    /// sent, `to` what went on — null for a header it did not send, or one
    /// dropped. A secret's values are hidden as its header is.
    func rewrittenHeaders(_ changes: [HeaderChange]) -> NetworkLoggerJSONValue {
        func shown(_ value: String?, of name: String) -> NetworkLoggerJSONValue {
            guard let value else { return .null }
            return .string(bodies.isSensitiveKey(name) ? bodies.redaction.replacement : value)
        }
        var object: [String: NetworkLoggerJSONValue] = [:]
        for change in changes {
            object[change.name] = .object(["from": shown(change.from, of: change.name), "to": shown(change.to, of: change.name)])
        }
        return .object(object)
    }

    static func isGRPC(_ headers: [(String, String)]) -> Bool {
        (value("content-type", in: headers) ?? "").lowercased().hasPrefix("application/grpc")
    }

    /// `/pkg.Service/Method` → (`pkg.Service`, `Method`).
    static func grpcParts(_ path: String) -> (service: String?, method: String?) {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return (nil, nil) }
        return (parts.dropLast().joined(separator: "/"), String(parts[parts.count - 1]))
    }

    func timingValue(_ facts: ExchangeFacts) -> NetworkLoggerJSONValue {
        var timing: [String: NetworkLoggerJSONValue] = [:]
        let total = facts.endedAt.timeIntervalSince(facts.startedAt) * 1000
        if let start = facts.upstreamStart, let end = facts.upstreamEnd {
            let upstream = max(0, end.timeIntervalSince(start) * 1000)
            timing["upstreamMs"] = .number(Self.rounded(upstream))
            timing["proxyMs"] = .number(Self.rounded(max(0, total - upstream)))
        }
        if let connection = facts.timing {
            if let value = connection.connectMs { timing["connectMs"] = .number(Self.rounded(value)) }
            if let value = connection.upstreamTLSMs { timing["upstreamTLSMs"] = .number(Self.rounded(value)) }
            if let value = connection.clientTLSMs { timing["clientTLSMs"] = .number(Self.rounded(value)) }
            if let value = connection.leafMs { timing["leafMs"] = .number(Self.rounded(value)) }
        }
        timing["measuredOn"] = .string("mac")
        return .object(timing)
    }

    static func rounded(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }

    /// A call, stamped when it ended — as the logger in an app stamps one;
    /// the viewer works its start out from the duration.
    func event(for facts: ExchangeFacts) -> NetworkLoggerEvent {
        let headers = facts.requestHeaders
        let path = Self.value(":path", in: headers) ?? "/"
        let authority = Self.value(":authority", in: headers) ?? Self.authority(facts.connection.host, facts.connection.port)
        let method = Self.value(":method", in: headers) ?? "GET"
        let status = facts.responseHeaders.flatMap { Self.value(":status", in: $0) }.flatMap(Int.init)
        var raw: [String: NetworkLoggerJSONValue] = [
            "source": .string("proxy"),
            "httpVersion": .string(facts.connection.httpVersion),
            "timing": timingValue(facts),
        ]
        if let address = facts.connection.address { raw["address"] = .string(address) }
        if !facts.headerChanges.isEmpty { raw["rewrittenHeaders"] = rewrittenHeaders(facts.headerChanges) }
        // The request's fields as they went to the backend; its body is read
        // by what the app sent (its encoding, its type).
        let sent = facts.sentHeaders ?? headers
        let duration = facts.endedAt.timeIntervalSince(facts.startedAt) * 1000
        let error = facts.error.map { NetworkLoggerError(domain: "proxy", message: $0) }

        if Self.isGRPC(headers) {
            let (service, grpcMethod) = Self.grpcParts(path)
            let sensitive = bodies.isSensitive(path: path)
            let requestEncoding = Self.value("grpc-encoding", in: headers)
            let responseEncoding = facts.responseHeaders.flatMap { Self.value("grpc-encoding", in: $0) }
            let requestBody = sensitive ? RenderedBody.withheld : bodies.renderGRPC(path: path, isRequest: true, capture: facts.request, encoding: requestEncoding)
            let responseBody = sensitive ? RenderedBody.withheld : bodies.renderGRPC(path: path, isRequest: false, capture: facts.response, encoding: responseEncoding)
            raw["schema"] = .string(responseBody.schema ?? requestBody.schema ?? "none")
            if let encoding = requestEncoding ?? responseEncoding { raw["compression"] = .string(encoding) }
            if sensitive { raw["redacted"] = .string("method") }
            // The bytes only when the log hides nothing of them: a secret
            // hidden in the body is not kept beside it in the clear.
            if !sensitive, responseBody.safeToKeep, facts.response.messages == 1, facts.response.bytes.count <= ProxyBodies.replayLimit, !facts.response.truncated {
                raw["responseBase64"] = .string(Data(facts.response.bytes).base64EncodedString())
            }
            let trailers = facts.trailers ?? []
            let statusHeaders = trailers.isEmpty ? (facts.responseHeaders ?? []) : trailers
            let grpcStatus = Self.value("grpc-status", in: statusHeaders)
            let grpcMessage = Self.value("grpc-message", in: statusHeaders).map(GRPCStatus.decodeMessage)
            let response: NetworkLoggerResponse? = facts.responseHeaders.map { responseHeaders in
                NetworkLoggerResponse(
                    statusCode: status,
                    bodyByteCount: facts.response.totalBytes,
                    bodyPreview: responseBody.text,
                    bodyPreviewEncoding: responseBody.encoding,
                    grpcStatusCode: grpcStatus,
                    grpcStatusMessage: grpcMessage,
                    metadata: fields(responseHeaders + trailers),
                    messageByteCount: facts.response.messages > 0 ? facts.response.firstMessageSize : nil
                )
            }
            return NetworkLoggerEvent(
                id: facts.id,
                timestamp: NetworkLoggerTimestamp.string(from: facts.endedAt),
                networkProtocol: .grpc,
                durationMilliseconds: duration,
                request: NetworkLoggerRequest(
                    method: method,
                    url: "https://\(authority)\(path)",
                    host: facts.connection.host,
                    path: path,
                    bodyByteCount: facts.request.totalBytes,
                    bodyPreview: requestBody.text,
                    bodyPreviewEncoding: requestBody.encoding,
                    grpcService: service,
                    grpcMethod: grpcMethod,
                    grpcAuthority: authority,
                    metadata: fields(sent),
                    messageByteCount: facts.request.messages > 0 ? facts.request.firstMessageSize : nil
                ),
                response: response,
                error: error,
                rawMetadata: raw,
                mocked: facts.mockRuleId != nil,
                mockRuleId: facts.mockRuleId
            )
        }

        let url = bodies.redactedURL("https://\(authority)\(path)")
        let requestBody = bodies.renderHTTP(capture: facts.request, headers: headers)
        let responseBody = facts.responseHeaders.map { bodies.renderHTTP(capture: facts.response, headers: $0) } ?? .none
        if responseBody.safeToKeep, facts.response.bytes.count <= ProxyBodies.replayLimit, !facts.response.truncated, facts.response.totalBytes > 0,
           Self.value("content-encoding", in: facts.responseHeaders ?? []) == nil {
            raw["responseBase64"] = .string(Data(facts.response.bytes).base64EncodedString())
        }
        // A picture is kept whole beside the log, which holds only its start,
        // for the viewer to show; `images` names the sides it was kept for.
        var kept: [NetworkLoggerJSONValue] = []
        let sides: [(String, BodyCapture, [(String, String)])] = [("request", facts.request, headers)] + (facts.responseHeaders.map { [("response", facts.response, $0)] } ?? [])
        for (side, capture, sideHeaders) in sides {
            guard let body = bodies.wholeBody(capture, headers: sideHeaders), let type = ImageKind.mimeType(of: body) else { continue }
            images.keep(KeptImages.Image(mimeType: type, data: Data(body)), id: facts.id, side: side)
            kept.append(.string(side))
        }
        if !kept.isEmpty { raw["images"] = .array(kept) }
        let pathOnly = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        return NetworkLoggerEvent(
            id: facts.id,
            timestamp: NetworkLoggerTimestamp.string(from: facts.endedAt),
            networkProtocol: .http,
            durationMilliseconds: duration,
            request: NetworkLoggerRequest(
                method: method,
                url: url,
                host: facts.connection.host,
                path: pathOnly,
                headers: fields(sent),
                bodyByteCount: facts.request.totalBytes,
                bodyPreview: requestBody.text,
                bodyPreviewEncoding: requestBody.encoding
            ),
            response: facts.responseHeaders.map { responseHeaders in
                NetworkLoggerResponse(
                    statusCode: status,
                    headers: fields(responseHeaders + (facts.trailers ?? [])),
                    bodyByteCount: facts.response.totalBytes,
                    bodyPreview: responseBody.text,
                    bodyPreviewEncoding: responseBody.encoding
                )
            },
            error: error,
            rawMetadata: raw,
            mocked: facts.mockRuleId != nil,
            mockRuleId: facts.mockRuleId
        )
    }

    func event(for facts: StreamFacts) -> NetworkLoggerEvent {
        let path = Self.value(":path", in: facts.requestHeaders) ?? "/"
        let authority = Self.value(":authority", in: facts.requestHeaders) ?? Self.authority(facts.connection.host, facts.connection.port)
        let (service, grpcMethod) = Self.grpcParts(path)
        var request = NetworkLoggerRequest(
            method: Self.value(":method", in: facts.requestHeaders) ?? "POST",
            url: "https://\(authority)\(path)",
            host: facts.connection.host,
            path: path,
            grpcService: service,
            grpcMethod: grpcMethod,
            grpcAuthority: authority
        )
        var stream = NetworkLoggerStream(sessionId: facts.exchangeId, sequence: facts.sequence, kind: .message)
        var error: NetworkLoggerError?
        var raw: [String: NetworkLoggerJSONValue] = ["source": .string("proxy"), "httpVersion": .string(facts.connection.httpVersion)]
        if let address = facts.connection.address { raw["address"] = .string(address) }
        switch facts.kind {
        case .connected:
            stream.kind = .connected
            stream.metadata = facts.metadata
            request.metadata = fields(facts.sentHeaders ?? facts.requestHeaders)
            if !facts.headerChanges.isEmpty { raw["rewrittenHeaders"] = rewrittenHeaders(facts.headerChanges) }
            if let response = facts.responseHeaders { stream.metadata = fields(response) }
        case let .message(direction, payload, compressed, size):
            stream.direction = direction
            stream.payloadByteCount = size
            stream.metadata = facts.metadata
            if bodies.isSensitive(path: path) {
                raw["redacted"] = .string("method")
            } else {
                let encoding = compressed ? Self.value("grpc-encoding", in: direction == .outgoing ? facts.requestHeaders : (facts.responseHeaders ?? [])) : nil
                var capture = BodyCapture()
                capture.appendMessage(GRPCMessage(compressed: compressed, payload: payload))
                let rendered = bodies.renderGRPC(path: path, isRequest: direction == .outgoing, capture: capture, encoding: encoding)
                stream.payloadPreview = rendered.text
                stream.payloadEncoding = rendered.encoding
                raw["schema"] = .string(rendered.schema ?? "none")
            }
        case let .disconnected(code, reason):
            stream.kind = .disconnected
            stream.code = code
            stream.reason = reason
            stream.metadata = facts.metadata
        case let .error(message):
            stream.kind = .error
            stream.reason = message
            stream.metadata = facts.metadata
            error = NetworkLoggerError(domain: "proxy", message: message)
        }
        let duration: Double
        if let since = facts.since { duration = facts.at.timeIntervalSince(since) * 1000 } else { duration = 0 }
        return NetworkLoggerEvent(
            timestamp: NetworkLoggerTimestamp.string(from: facts.at),
            networkProtocol: .grpc,
            durationMilliseconds: duration,
            request: request,
            error: error,
            rawMetadata: raw,
            mocked: facts.mockRuleId != nil,
            mockRuleId: facts.mockRuleId,
            stream: stream
        )
    }
}

extension BodyCapture {
    var firstMessageSize: Int? { messages > 0 ? firstSize : nil }

    /// Records one gRPC message: the first one is kept to render.
    mutating func appendMessage(_ message: GRPCMessage) {
        totalBytes += message.payload.count + 5
        messages += 1
        if messages == 1 {
            firstSize = message.payload.count
            firstMessageCompressed = message.compressed
            if message.payload.count <= Self.limit { bytes = message.payload } else { truncated = true }
        }
    }
}
