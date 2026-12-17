import Foundation
import SimToolClient
import SimToolCore
import SimToolNetworkLogger

/// A mock rule a call describes, checked: one answer — the body, the error,
/// or one only SimTool's proxy gives (bytes, the backend's own answer held
/// back, a cut-off request) — a known gRPC status, counts that are not
/// negative.
public struct MockSetRequest: Sendable, Equatable {
    public static let knownGRPCStatuses: Set<String> = [
        "ok", "cancelled", "unknown", "invalidArgument", "deadlineExceeded",
        "notFound", "alreadyExists", "permissionDenied", "resourceExhausted",
        "failedPrecondition", "aborted", "outOfRange", "unimplemented",
        "internal", "unavailable", "dataLoss", "unauthenticated",
    ]

    public var draft: MockRuleDraft

    /// `matchBody` and `body` are JSON text; `body` is sent as given. The
    /// rest after `times` is SimTool's proxy's alone: the host, protocol and
    /// HTTP method to match; an HTTP status, headers (gRPC: metadata), gRPC
    /// trailers, a body as base64 bytes, the backend's own answer
    /// (`passthrough`) — to a request whose headers it may set
    /// (`requestHeaders`) or drop (`removeRequestHeaders`) on the way — or the
    /// request cut off (`reset`).
    public init(
        method: String,
        matchHeader: [String: String] = [:],
        matchBody: String? = nil,
        body: String? = nil,
        error: String? = nil,
        message: String? = nil,
        delay: Int = 0,
        skip: Int = 0,
        times: Int? = nil,
        matchHost: String? = nil,
        networkProtocol: String? = nil,
        httpMethod: String? = nil,
        status: Int? = nil,
        headers: [String: String] = [:],
        trailers: [String: String] = [:],
        bodyBase64: String? = nil,
        passthrough: Bool = false,
        reset: Bool = false,
        requestHeaders: [String: String] = [:],
        removeRequestHeaders: [String] = []
    ) throws {
        guard !method.isEmpty else { throw SimToolError("`method` is required: the gRPC method or HTTP path to match.") }
        if delay < 0 { throw SimToolError("`delay` is milliseconds, not \(delay).") }
        if skip < 0 { throw SimToolError("`skip` is a count of matches, not \(skip).") }
        if let times, times < 0 { throw SimToolError("`times` is a count of matches, not \(times).") }
        let bodyMatch: NetworkLoggerJSONValue?
        do {
            bodyMatch = try matchBody.map { try NetworkLoggerJSON.decoder.decode(NetworkLoggerJSONValue.self, from: Data($0.utf8)) }
        } catch {
            throw SimToolError("`matchBody` is not valid JSON: \(error.localizedDescription)")
        }
        var response: MockResponse
        // A rewrite with an answer of the rule's own is said as such, not as
        // two answers.
        let rewrite = MockResponse(
            kind: error == nil ? .success : .error, bodyJSON: body, grpcStatus: error, bodyBase64: bodyBase64,
            passthrough: passthrough ? true : nil, reset: reset ? true : nil,
            requestHeaders: requestHeaders.isEmpty ? nil : requestHeaders,
            removeRequestHeaders: removeRequestHeaders.isEmpty ? nil : removeRequestHeaders
        )
        if let problem = MockRequestRewrite.problem(in: rewrite) { throw SimToolError(problem) }
        let answers = [body != nil, error != nil, bodyBase64 != nil, passthrough, reset].filter { $0 }.count
        switch (body, error) {
        case let (body?, nil) where answers == 1:
            response = MockResponse(kind: .success, bodyJSON: body)
        case let (nil, error?) where answers == 1:
            guard Self.knownGRPCStatuses.contains(error) else {
                throw SimToolError("Unknown gRPC status '\(error)'. Expected one of: \(Self.knownGRPCStatuses.sorted().joined(separator: ", "))")
            }
            response = MockResponse(kind: .error, grpcStatus: error, message: message)
        case (nil, nil) where answers == 1 || (answers == 0 && status != nil):
            if let bodyBase64, Data(base64Encoded: bodyBase64) == nil { throw SimToolError("`bodyBase64` is not base64.") }
            response = MockResponse(kind: .success, bodyBase64: bodyBase64, passthrough: passthrough ? true : nil, reset: reset ? true : nil)
        default:
            throw SimToolError("Provide exactly one of `body`, `error`, `bodyBase64`, `passthrough` or `reset`.")
        }
        response.httpStatus = status
        response.headers = headers.isEmpty ? nil : headers
        response.trailers = trailers.isEmpty ? nil : trailers
        response.requestHeaders = rewrite.requestHeaders
        response.removeRequestHeaders = rewrite.removeRequestHeaders
        if let networkProtocol, !["grpc", "http"].contains(networkProtocol.lowercased()) {
            throw SimToolError("`protocol` is grpc or http.")
        }
        draft = MockRuleDraft(
            match: MockMatch(method: method, headerMatch: matchHeader.isEmpty ? nil : matchHeader, bodyMatch: bodyMatch, skip: skip, times: times,
                             host: matchHost, networkProtocol: networkProtocol?.lowercased(), httpMethod: httpMethod?.uppercased()),
            response: response,
            delayMs: delay
        )
    }
}

public struct MockRemoveResult: Codable, Equatable, Sendable {
    public var removed: String
}

public struct MockClearResult: Codable, Equatable, Sendable {
    public var cleared: Bool
}

/// The mock rules on a SimTool server.
public enum MockOperations {
    public static func set(_ request: MockSetRequest, server: URL) async throws -> MockRuleCreateResponse {
        try await SimToolClient(baseURL: server).setMock(request.draft)
    }

    public static func list(server: URL) async throws -> MockRuleListPayload {
        try await SimToolClient(baseURL: server).mocks(since: nil)
    }

    public static func remove(id: String, server: URL) async throws -> MockRemoveResult {
        _ = try await SimToolClient(baseURL: server).removeMock(id: id)
        return MockRemoveResult(removed: id)
    }

    public static func clear(server: URL) async throws -> MockClearResult {
        _ = try await SimToolClient(baseURL: server).clearMocks()
        return MockClearResult(cleared: true)
    }
}
