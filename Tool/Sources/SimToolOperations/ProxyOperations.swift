import Foundation
import SimToolClient
import SimToolCore

/// SimTool's proxy as the server reports it (`GET /api/v1/proxy`), read for
/// what doctor says of it.
public struct ProxyStatusReport: Codable, Equatable, Sendable {
    public struct Host: Codable, Equatable, Sendable {
        public var host: String
        /// `mitm`, `blind` or `degraded`.
        public var mode: String
        public var reason: String?
        public var connections: Int

        public init(host: String, mode: String, reason: String? = nil, connections: Int = 0) {
            self.host = host
            self.mode = mode
            self.reason = reason
            self.connections = connections
        }
    }

    public struct Schemas: Codable, Equatable, Sendable {
        /// `ready`, `stale`, `building`, `failed`, `none`.
        public var state: String
        public var key: String?
        public var reason: String?
        public var messages: Int
        public var methods: Int
        public var warnings: [String]

        public init(state: String, key: String? = nil, reason: String? = nil, messages: Int = 0, methods: Int = 0, warnings: [String] = []) {
            self.state = state
            self.key = key
            self.reason = reason
            self.messages = messages
            self.methods = methods
            self.warnings = warnings
        }
    }

    public var active: Bool
    public var intercepting: Bool
    public var intercept: [String]
    public var hosts: [Host]
    public var warnings: [String]
    public var schemas: Schemas?

    public init(active: Bool = true, intercepting: Bool, intercept: [String], hosts: [Host] = [], warnings: [String] = [], schemas: Schemas? = nil) {
        self.active = active
        self.intercepting = intercepting
        self.intercept = intercept
        self.hosts = hosts
        self.warnings = warnings
        self.schemas = schemas
    }
}

/// What the `proxy` tool does.
public enum ProxyAction: String, Sendable, Equatable, CaseIterable {
    case status
    case reset
    case refreshSchemas = "refresh-schemas"
    case authority
    case pruneAuthorities = "prune-authorities"

    /// Talks to a server; the authorities are this Mac's files.
    public var needsServer: Bool { self == .status || self == .reset || self == .refreshSchemas }
}

/// A `proxy` call, checked.
public struct ProxyRequest: Sendable, Equatable {
    public var action: ProxyAction
    /// With `reset`: the host to decrypt again; nil, every one.
    public var host: String?

    public init(action: String?, host: String? = nil) throws {
        let name = action.flatMap { $0.isEmpty ? nil : $0 } ?? ProxyAction.status.rawValue
        guard let parsed = ProxyAction(rawValue: name) else {
            throw SimToolError("Unknown proxy action '\(name)'. Expected one of: \(ProxyAction.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        let host = host.flatMap { $0.isEmpty ? nil : $0 }
        if host != nil, parsed != .reset { throw SimToolError("`hostName` goes with action reset.") }
        self.action = parsed
        self.host = host
    }
}

/// An interception authority on this Mac.
public struct ProxyAuthorityEntry: Codable, Equatable, Sendable {
    public var certificate: String
    public var fingerprint: String?
    /// The hosts it may vouch for.
    public var constraints: [String]
    public var current: Bool
}

public struct ProxyResetResult: Codable, Equatable, Sendable {
    /// The hosts the proxy decrypts again.
    public var reset: [String]
}

public struct ProxyPruneResult: Codable, Equatable, Sendable {
    /// The constraints of each authority removed.
    public var removed: [[String]]
}

/// What the `network_stream` tool does to a live gRPC stream or WebSocket
/// through SimTool's proxy.
public enum StreamAction: String, Sendable, Equatable, CaseIterable {
    case list, inject, end, reset, send, close, drop, publish
}

/// A `network_stream` call, checked: the session an action needs, and the
/// one form of message it takes.
public struct StreamRequest: Sendable, Equatable {
    public var action: StreamAction
    public var session: String?
    /// inject: the message as JSON; publish: the data, JSON or text.
    public var message: String?
    public var text: String?
    public var bodyBase64: String?
    public var toBackend: Bool
    /// end: a gRPC status name or number.
    public var status: String?
    /// end: the status message; close: the reason.
    public var reason: String?
    public var trailers: [String: String]
    public var code: Int
    public var channel: String?
    public var tags: [String: String]

    public init(
        action: String?,
        session: String? = nil,
        message: String? = nil,
        text: String? = nil,
        bodyBase64: String? = nil,
        toBackend: Bool = false,
        status: String? = nil,
        reason: String? = nil,
        trailers: [String: String] = [:],
        code: Int? = nil,
        channel: String? = nil,
        tags: [String: String] = [:]
    ) throws {
        func given(_ text: String?) -> String? { text.flatMap { $0.isEmpty ? nil : $0 } }
        let name = given(action) ?? StreamAction.list.rawValue
        guard let parsed = StreamAction(rawValue: name) else {
            throw SimToolError("Unknown network_stream action '\(name)'. Expected one of: \(StreamAction.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        self.action = parsed
        self.session = given(session)
        self.message = given(message)
        self.text = given(text)
        self.bodyBase64 = given(bodyBase64)
        self.toBackend = toBackend
        self.status = given(status)
        self.reason = given(reason)
        self.trailers = trailers
        self.code = code ?? 1000
        self.channel = given(channel)
        self.tags = tags
        if parsed != .list, self.session == nil {
            throw SimToolError("`session` is required for \(name): the stream's session, as action list and network_events show it.")
        }
        if let bodyBase64 = self.bodyBase64, Data(base64Encoded: bodyBase64) == nil {
            throw SimToolError("`bodyBase64` is not base64.")
        }
        // An empty `bodyBase64` given alone is an empty message, not a missing one;
        // beside another form it is a client filling every field.
        if bodyBase64 == "", self.bodyBase64 == nil, (parsed == .inject && self.message == nil) || (parsed == .send && self.text == nil) {
            self.bodyBase64 = ""
        }
        switch parsed {
        case .inject:
            guard (self.message == nil) != (self.bodyBase64 == nil) else { throw SimToolError("Give the message as `message` (JSON) or `bodyBase64`.") }
        case .send:
            guard (self.text == nil) != (self.bodyBase64 == nil) else { throw SimToolError("Give the message as `text` or `bodyBase64`.") }
        case .publish:
            guard self.channel != nil else { throw SimToolError("`channel` is required for publish: the channel, as the app subscribed to it.") }
            guard self.message != nil else { throw SimToolError("`message` is required for publish: the publication's data, JSON or text.") }
        case .list, .end, .reset, .close, .drop:
            break
        }
    }
}

public struct StreamActionResult: Codable, Equatable, Sendable {
    public var session: String
    public var done: String
}

/// SimTool's proxy: what it decrypts, its interception authority, and the
/// live streams and sockets that go through it.
public enum ProxyOperations {
    public static func run(_ request: ProxyRequest, server: URL?) async throws -> any Encodable & Sendable {
        switch request.action {
        case .status:
            return try await SimToolClient(baseURL: try required(server)).proxyStatus(as: JSONValue.self)
        case .reset:
            return ProxyResetResult(reset: try await SimToolClient(baseURL: try required(server)).resetProxy(host: request.host))
        case .refreshSchemas:
            return try await SimToolClient(baseURL: try required(server)).refreshProxySchemas(as: JSONValue.self)
        case .authority:
            return authorities()
        case .pruneAuthorities:
            return ProxyPruneResult(removed: InterceptionAuthority.prune().map(\.constraints))
        }
    }

    /// The interception authorities on this Mac, the one in use marked.
    public static func authorities() -> [ProxyAuthorityEntry] {
        let current = InterceptionAuthority.current()
        return InterceptionAuthority.all().map {
            ProxyAuthorityEntry(certificate: $0.certificateURL.path, fingerprint: $0.fingerprint(), constraints: $0.constraints, current: $0 == current)
        }
    }

    /// The proxy of the server at `server`, when it decrypts anything.
    public static func status(server: URL) async -> ProxyStatusReport? {
        guard let status = try? await SimToolClient(baseURL: server).proxyStatus(as: ProxyStatusReport.self), status.intercepting else { return nil }
        return status
    }

    public static func stream(_ request: StreamRequest, server: URL) async throws -> any Encodable & Sendable {
        let client = SimToolClient(baseURL: server)
        let session = request.session ?? ""
        switch request.action {
        case .list:
            return ["streams": try await client.openStreams()]
        case .inject:
            try await client.injectIntoStream(session: session, json: request.message, bodyBase64: request.bodyBase64)
            return StreamActionResult(session: session, done: "injected")
        case .end:
            try await client.endStream(session: session, status: request.status, message: request.reason, trailers: request.trailers)
            return StreamActionResult(session: session, done: "ended")
        case .reset:
            try await client.resetStream(session: session)
            return StreamActionResult(session: session, done: "cut off")
        case .send:
            try await client.sendIntoSocket(session: session, text: request.text, bodyBase64: request.bodyBase64, toApp: !request.toBackend)
            return StreamActionResult(session: session, done: request.toBackend ? "sent to the backend" : "sent to the app")
        case .close:
            try await client.closeSocket(session: session, code: request.code, reason: request.reason)
            return StreamActionResult(session: session, done: "closed with \(request.code)")
        case .drop:
            try await client.dropSocket(session: session)
            return StreamActionResult(session: session, done: "dropped")
        case .publish:
            try await client.publish(session: session, channel: request.channel ?? "", data: request.message ?? "", tags: request.tags)
            return StreamActionResult(session: session, done: "published into \(request.channel ?? "")")
        }
    }

    private static func required(_ server: URL?) throws -> URL {
        guard let server else { throw SimToolError("No SimTool server to talk to.") }
        return server
    }
}
