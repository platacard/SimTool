import Foundation
import SimToolClient
import SimToolCore
import SimToolNetworkLogger

/// A mock rule a call describes, checked: the body or the error, a known
/// gRPC status, counts that are not negative.
public struct MockSetRequest: Sendable, Equatable {
    public static let knownGRPCStatuses: Set<String> = [
        "ok", "cancelled", "unknown", "invalidArgument", "deadlineExceeded",
        "notFound", "alreadyExists", "permissionDenied", "resourceExhausted",
        "failedPrecondition", "aborted", "outOfRange", "unimplemented",
        "internal", "unavailable", "dataLoss", "unauthenticated",
    ]

    public var draft: MockRuleDraft

    /// `matchBody` and `body` are JSON text; `body` is sent as given.
    public init(
        method: String,
        matchHeader: [String: String] = [:],
        matchBody: String? = nil,
        body: String? = nil,
        error: String? = nil,
        message: String? = nil,
        delay: Int = 0,
        skip: Int = 0,
        times: Int? = nil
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
        let response: MockResponse
        switch (body, error) {
        case let (body?, nil):
            response = MockResponse(kind: .success, bodyJSON: body)
        case let (nil, error?):
            guard Self.knownGRPCStatuses.contains(error) else {
                throw SimToolError("Unknown gRPC status '\(error)'. Expected one of: \(Self.knownGRPCStatuses.sorted().joined(separator: ", "))")
            }
            response = MockResponse(kind: .error, grpcStatus: error, message: message)
        default:
            throw SimToolError("Provide exactly one of `body` or `error`.")
        }
        draft = MockRuleDraft(
            match: MockMatch(method: method, headerMatch: matchHeader.isEmpty ? nil : matchHeader, bodyMatch: bodyMatch, skip: skip, times: times),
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
