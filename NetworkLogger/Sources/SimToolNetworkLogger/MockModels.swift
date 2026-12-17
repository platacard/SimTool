import Foundation

public enum MockResponseKind: String, Codable, Equatable, Sendable {
    case success
    case error
}

/// One step of a mocked gRPC stream (SimTool's proxy only): a message — JSON
/// through the method's schema, or bytes — a pause, the end with a status, or
/// holding the stream open.
public struct MockStreamStep: Codable, Equatable, Sendable {
    /// A message as JSON text, written through the method's response type.
    public var message: String?
    /// A message as bytes, base64.
    public var bodyBase64: String?
    /// A pause before the next step, milliseconds.
    public var delayMs: Int?
    /// The end of the stream: its status and trailers.
    public var end: MockStreamEnd?
    /// The stream stays open until the rule goes or it is ended through the API.
    public var hold: Bool?

    public init(message: String? = nil, bodyBase64: String? = nil, delayMs: Int? = nil, end: MockStreamEnd? = nil, hold: Bool? = nil) {
        self.message = message
        self.bodyBase64 = bodyBase64
        self.delayMs = delayMs
        self.end = end
        self.hold = hold
    }
}

public struct MockStreamEnd: Codable, Equatable, Sendable {
    /// A gRPC status name or number; `ok` when left out.
    public var grpcStatus: String?
    public var message: String?
    public var trailers: [String: String]?

    public init(grpcStatus: String? = nil, message: String? = nil, trailers: [String: String]? = nil) {
        self.grpcStatus = grpcStatus
        self.message = message
        self.trailers = trailers
    }
}

public struct MockResponse: Codable, Equatable, Sendable {
    public var kind: MockResponseKind
    /// JSON encoding of the typed protobuf response, used when `kind == .success`.
    public var bodyJSON: String?
    /// gRPC status name when `kind == .error`, e.g. "unavailable", "deadlineExceeded".
    public var grpcStatus: String?
    public var message: String?
    public var trailers: [String: String]?
    /// The message (gRPC) or the body (HTTP) as bytes, base64: what answers
    /// without schemas (SimTool's proxy only).
    public var bodyBase64: String?
    /// An HTTP answer's status (SimTool's proxy only); 200 when left out.
    public var httpStatus: Int?
    /// An HTTP answer's headers, or a gRPC answer's response metadata
    /// (SimTool's proxy only).
    public var headers: [String: String]?
    /// The backend's own answer, held back `delayMs`, instead of one of the
    /// rule's (SimTool's proxy only).
    public var passthrough: Bool?
    /// The request cut off as a failing network would — the stream reset —
    /// instead of an answer (SimTool's proxy only).
    public var reset: Bool?
    /// A gRPC stream answered step by step instead of one message (SimTool's proxy only).
    public var stream: [MockStreamStep]?
    /// With `passthrough`: headers (HTTP) or metadata (gRPC) set or replaced
    /// before the request goes to the backend (SimTool's proxy only).
    public var requestHeaders: [String: String]?
    /// With `passthrough`: the names of the headers or metadata dropped before
    /// the request goes to the backend (SimTool's proxy only).
    public var removeRequestHeaders: [String]?

    public init(
        kind: MockResponseKind,
        bodyJSON: String? = nil,
        grpcStatus: String? = nil,
        message: String? = nil,
        trailers: [String: String]? = nil,
        bodyBase64: String? = nil,
        httpStatus: Int? = nil,
        headers: [String: String]? = nil,
        passthrough: Bool? = nil,
        reset: Bool? = nil,
        stream: [MockStreamStep]? = nil,
        requestHeaders: [String: String]? = nil,
        removeRequestHeaders: [String]? = nil
    ) {
        self.kind = kind
        self.bodyJSON = bodyJSON
        self.grpcStatus = grpcStatus
        self.message = message
        self.trailers = trailers
        self.bodyBase64 = bodyBase64
        self.httpStatus = httpStatus
        self.headers = headers
        self.passthrough = passthrough
        self.reset = reset
        self.stream = stream
        self.requestHeaders = requestHeaders
        self.removeRequestHeaders = removeRequestHeaders
    }

    /// Whether the rule changes the request it lets through to the backend.
    public var rewritesRequest: Bool {
        !(requestHeaders ?? [:]).isEmpty || !(removeRequestHeaders ?? []).isEmpty
    }

    /// Whether only SimTool's proxy can give this answer: an app's own mock
    /// engine (`MockStore`) knows `success` with a JSON body and `error`.
    public var needsProxy: Bool {
        passthrough == true || reset == true || bodyBase64 != nil || httpStatus != nil || headers != nil || stream != nil
            || requestHeaders != nil || removeRequestHeaders != nil
    }
}

public struct MockMatch: Codable, Equatable, Sendable {
    /// gRPC full-method (e.g. "/example.v1.FooService/GetBar") or HTTP path. Supports `*` globbing.
    public var method: String
    /// Optional header/metadata equality constraints; every pair must match.
    public var headerMatch: [String: String]?
    /// Optional partial (subset) match against the request JSON.
    public var bodyMatch: NetworkLoggerJSONValue?
    /// Skip the first N matches before the rule starts firing.
    public var skip: Int
    /// Maximum number of times the rule fires after `skip`; `nil` means unlimited.
    public var times: Int?
    /// The host the request goes to (`:authority`, `Host`), `*` globbing;
    /// any host SimTool's proxy decrypts when left out (SimTool's proxy only).
    public var host: String?
    /// `grpc` or `http` (SimTool's proxy only). Left out: `http` when the
    /// answer has an HTTP status or headers or the match an HTTP method,
    /// else `grpc`.
    public var networkProtocol: String?
    /// An HTTP request's method, `GET`, `POST`… (SimTool's proxy only).
    public var httpMethod: String?

    public init(
        method: String,
        headerMatch: [String: String]? = nil,
        bodyMatch: NetworkLoggerJSONValue? = nil,
        skip: Int = 0,
        times: Int? = nil,
        host: String? = nil,
        networkProtocol: String? = nil,
        httpMethod: String? = nil
    ) {
        self.method = method
        self.headerMatch = headerMatch
        self.bodyMatch = bodyMatch
        self.skip = skip
        self.times = times
        self.host = host
        self.networkProtocol = networkProtocol
        self.httpMethod = httpMethod
    }

    private enum CodingKeys: String, CodingKey {
        case method, headerMatch, bodyMatch, skip, times, host, httpMethod
        case networkProtocol = "protocol"
    }
}

public struct MockRule: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var match: MockMatch
    public var response: MockResponse
    public var delayMs: Int

    public init(id: String, match: MockMatch, response: MockResponse, delayMs: Int = 0) {
        self.id = id
        self.match = match
        self.response = response
        self.delayMs = delayMs
    }
}

/// A rule submitted by a client; the server assigns the `id`.
public struct MockRuleDraft: Codable, Equatable, Sendable {
    public var match: MockMatch
    public var response: MockResponse
    public var delayMs: Int

    public init(match: MockMatch, response: MockResponse, delayMs: Int = 0) {
        self.match = match
        self.response = response
        self.delayMs = delayMs
    }
}

/// The outcome of matching a request against the store, handed to the interceptor.
public struct MockDecision: Codable, Equatable, Sendable {
    public var ruleId: String
    public var kind: MockResponseKind
    public var bodyJSON: String?
    public var grpcStatus: String?
    public var message: String?
    /// Always concrete (defaults to `[:]`), unlike `MockResponse.trailers` which is optional.
    public var trailers: [String: String]
    public var delayMs: Int

    public init(
        ruleId: String,
        kind: MockResponseKind,
        bodyJSON: String? = nil,
        grpcStatus: String? = nil,
        message: String? = nil,
        trailers: [String: String] = [:],
        delayMs: Int = 0
    ) {
        self.ruleId = ruleId
        self.kind = kind
        self.bodyJSON = bodyJSON
        self.grpcStatus = grpcStatus
        self.message = message
        self.trailers = trailers
        self.delayMs = delayMs
    }
}

public struct MockRuleListPayload: Codable, Equatable, Sendable {
    public var generation: Int
    public var rules: [MockRule]
    /// True when the caller's `since` already equals `generation`; `rules` is then empty.
    public var unchanged: Bool
    /// How many times each rule answered in SimTool's proxy, by rule id.
    public var hits: [String: Int]?

    public init(generation: Int, rules: [MockRule], unchanged: Bool = false, hits: [String: Int]? = nil) {
        self.generation = generation
        self.rules = rules
        self.unchanged = unchanged
        self.hits = hits
    }
}

public struct MockRuleCreateResponse: Codable, Equatable, Sendable {
    public var id: String
    public var generation: Int
    /// What the rule should know — a host SimTool's proxy does not decrypt.
    public var warnings: [String]?

    public init(id: String, generation: Int, warnings: [String]? = nil) {
        self.id = id
        self.generation = generation
        self.warnings = warnings
    }
}
