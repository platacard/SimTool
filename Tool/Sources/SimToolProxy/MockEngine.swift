import Foundation
import SimToolCore
import SimToolNetworkLogger

/// The mock rules as SimTool's proxy applies them: matched against each
/// request as it reaches the proxy, so a rule holds from the moment it is
/// posted. The matching is the app-side engine's (`MockStore`) — method glob,
/// headers, a body that contains `matchBody`, `skip` and `times` — plus the
/// host, the protocol and the HTTP method; a rule's counts live as long as
/// the rule, so adding another one does not start them over.
public final class MockEngine: @unchecked Sendable {
    /// The rules as the server holds them, read at each request.
    private let rules: @Sendable () -> [MockRule]
    private let lock = NSLock()
    /// How many requests each rule matched (for `skip`/`times`).
    private var matched: [String: Int] = [:]
    /// How many it answered.
    private var answered: [String: Int] = [:]

    public init(rules: @escaping @Sendable () -> [MockRule]) {
        self.rules = rules
    }

    /// A request as a rule sees it.
    struct Request {
        var host: String
        var path: String
        var isGRPC: Bool
        var httpMethod: String
        /// Lowercased names.
        var headers: [String: String]
    }

    /// The protocol a rule is for: `grpc` or `http`.
    public static func protocolName(of rule: MockRule) -> String {
        if let name = rule.match.networkProtocol?.lowercased(), !name.isEmpty { return name }
        let response = rule.response
        if response.httpStatus != nil || rule.match.httpMethod != nil || (response.headers != nil && response.grpcStatus == nil && response.trailers == nil) {
            return "http"
        }
        return "grpc"
    }

    /// The rules that may answer this request, its body aside.
    func candidates(for request: Request) -> [MockRule] {
        rules().filter { Self.matchesAllButBody($0, request) }
    }

    static func matchesAllButBody(_ rule: MockRule, _ request: Request) -> Bool {
        let protocolName = protocolName(of: rule)
        if protocolName == "grpc", !request.isGRPC { return false }
        if protocolName == "http", request.isGRPC { return false }
        if protocolName != "grpc", protocolName != "http" { return false }
        let path = request.isGRPC ? request.path : (request.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.path)
        guard glob(rule.match.method, path) else { return false }
        if let host = rule.match.host, !host.isEmpty, !glob(host.lowercased(), request.host.lowercased()) { return false }
        if let method = rule.match.httpMethod, !method.isEmpty, method.uppercased() != request.httpMethod.uppercased() { return false }
        for (name, value) in rule.match.headerMatch ?? [:] where request.headers[name.lowercased()] != value { return false }
        return true
    }

    /// The rule that answers, counted: the first whose match holds, the body
    /// included, and whose `skip`/`times` let it fire.
    func decide(_ request: Request, body: () -> NetworkLoggerJSONValue?) -> MockRule? {
        let candidates = candidates(for: request)
        guard !candidates.isEmpty else { return nil }
        var decoded: NetworkLoggerJSONValue??
        func requestBody() -> NetworkLoggerJSONValue? {
            if let decoded { return decoded }
            let value = body()
            decoded = .some(value)
            return value
        }
        return lock.withLock {
            for rule in candidates {
                if let subset = rule.match.bodyMatch {
                    guard let value = requestBody(), Self.contains(subset, in: value) else { continue }
                }
                let count = (matched[rule.id] ?? 0) + 1
                matched[rule.id] = count
                guard count > rule.match.skip else { continue }
                if let times = rule.match.times, count > rule.match.skip + times { continue }
                answered[rule.id, default: 0] += 1
                return rule
            }
            return nil
        }
    }

    /// How many times each current rule answered; the counts of rules gone
    /// are forgotten.
    public func hits() -> [String: Int] {
        let ids = Set(rules().map(\.id))
        return lock.withLock {
            matched = matched.filter { ids.contains($0.key) }
            answered = answered.filter { ids.contains($0.key) }
            return answered
        }
    }

    /// `*` matches any run of characters; everything else is literal; the
    /// whole value.
    static func glob(_ pattern: String, _ value: String) -> Bool {
        guard pattern.contains("*") else { return pattern == value }
        let parts = pattern.components(separatedBy: "*")
        var index = value.startIndex
        for (offset, part) in parts.enumerated() where !part.isEmpty {
            if offset == 0 {
                guard value.hasPrefix(part) else { return false }
                index = value.index(value.startIndex, offsetBy: part.count)
                continue
            }
            if offset == parts.count - 1 {
                return value[index...].hasSuffix(part)
            }
            guard let range = value.range(of: part, range: index..<value.endIndex) else { return false }
            index = range.upperBound
        }
        return true
    }

    /// Whether every member of `subset` is in `value`, recursively for objects.
    static func contains(_ subset: NetworkLoggerJSONValue, in value: NetworkLoggerJSONValue) -> Bool {
        switch (subset, value) {
        case let (.object(wanted), .object(present)):
            return wanted.allSatisfy { key, member in present[key].map { contains(member, in: $0) } ?? false }
        case let (.number(a), .string(b)):
            // proto3 JSON writes 64-bit integers as strings.
            return Double(b) == a
        default:
            return subset == value
        }
    }
}

extension ProtoJSONValue {
    /// The value in the logger's JSON model, for matching.
    var loggerValue: NetworkLoggerJSONValue {
        switch self {
        case .null: return .null
        case let .bool(value): return .bool(value)
        case let .number(text): return .number(Double(text) ?? 0)
        case let .string(value): return .string(value)
        case let .array(values): return .array(values.map(\.loggerValue))
        case let .object(members):
            var object: [String: NetworkLoggerJSONValue] = [:]
            for member in members { object[member.key] = member.value.loggerValue }
            return .object(object)
        }
    }
}

/// Whether a rule posted to the server can answer in SimTool's proxy: checked
/// as it arrives, so a body that does not fit its method is refused with the
/// path to the bad field instead of letting the backend answer in silence.
public enum MockValidation {
    public struct Outcome: Equatable, Sendable {
        /// Why the rule is refused; nil when it is taken.
        public var error: String?
        /// What it should know: a host the proxy does not decrypt.
        public var warnings: [String]
    }

    /// Whether the rule is written through a gRPC method's schema — a JSON
    /// answer, a JSON message in its stream, a `matchBody` — and so cannot be
    /// taken without the schemas.
    public static func needsSchemas(_ draft: MockRuleDraft) -> Bool {
        let rule = MockRule(id: "", match: draft.match, response: draft.response, delayMs: draft.delayMs)
        guard MockEngine.protocolName(of: rule) == "grpc" else { return false }
        return answersWithJSON(draft.response) || draft.match.bodyMatch != nil || (draft.response.stream ?? []).contains { $0.message != nil }
    }

    /// A rule that names no protocol and answers nothing only gRPC has —
    /// `passthrough`, `reset`, `bodyBase64` alone — is a gRPC rule: said so
    /// when its `method` is no gRPC method (none in the schemas matches, or
    /// it is not `/package.Service/Method` nor `*/Method`), since it will
    /// never fire for the HTTP path it most likely is.
    static func readAsGRPCByDefault(_ draft: MockRuleDraft, schemas: ProxySchemas?) -> String? {
        let response = draft.response
        guard (draft.match.networkProtocol ?? "").isEmpty, response.kind != .error,
              response.stream == nil, response.trailers == nil, response.headers == nil else { return nil }
        let method = draft.match.method
        if method == "*" {
            // Every path: it does fire, for every gRPC call — and for no HTTP one.
            return "the rule is read as a gRPC one (no protocol, status or httpMethod given): * matches every gRPC call and no HTTP one — for HTTP calls post the rule again with protocol: http"
        }
        let isGRPC: Bool
        if let schemas {
            isGRPC = !schemas.methods(matching: method).isEmpty
        } else {
            let parts = method.split(separator: "/", omittingEmptySubsequences: false)
            isGRPC = (parts.count == 3 && parts[0].isEmpty && (parts[1].contains(".") || parts[1] == "*"))
                || (parts.count == 2 && parts[0] == "*")
        }
        guard !isGRPC else { return nil }
        let unmatched = schemas == nil ? "" : ", and no gRPC method in the schemas matches \(method)"
        return "the rule is read as a gRPC one (no protocol, status or httpMethod given)\(unmatched): for an HTTP path add protocol: http, or it never fires"
    }

    private static func answersWithJSON(_ response: MockResponse) -> Bool {
        response.kind == .success && response.passthrough != true && response.reset != true
            && response.bodyBase64 == nil && !(response.bodyJSON ?? "").isEmpty && response.stream == nil
    }

    public static func check(_ draft: MockRuleDraft, schemas: ProxySchemas?, schemaReason: String?, intercept: InterceptPatterns) -> Outcome {
        var warnings: [String] = []
        if let host = draft.match.host?.lowercased(), !host.isEmpty, !host.contains("*"), !intercept.matches(host) {
            warnings.append("\(host) is not in network.intercept: SimTool's proxy passes it as it is, and the rule will not fire")
        }
        let response = draft.response
        // Before the protocol's checks: an HTTP rule's rewrite is checked too.
        if let problem = MockRequestRewrite.problem(in: response) {
            return Outcome(error: problem, warnings: warnings)
        }
        if let base64 = response.bodyBase64, Data(base64Encoded: base64) == nil {
            return Outcome(error: "bodyBase64 is not base64", warnings: warnings)
        }
        let rule = MockRule(id: "", match: draft.match, response: response, delayMs: draft.delayMs)
        guard MockEngine.protocolName(of: rule) == "grpc" else {
            if let subset = draft.match.bodyMatch, case .object = subset {} else if draft.match.bodyMatch != nil {
                return Outcome(error: "matchBody is matched against a JSON body: give an object", warnings: warnings)
            }
            return Outcome(error: nil, warnings: warnings)
        }
        let answersWithJSON = Self.answersWithJSON(response)
        for (index, step) in (response.stream ?? []).enumerated() {
            if let base64 = step.bodyBase64, Data(base64Encoded: base64) == nil {
                return Outcome(error: "stream[\(index)].bodyBase64 is not base64", warnings: warnings)
            }
            if let end = step.end, GRPCStatus.code(named: end.grpcStatus ?? "ok") == nil {
                return Outcome(error: "stream[\(index)].end: unknown gRPC status \(end.grpcStatus ?? "")", warnings: warnings)
            }
        }
        let streamJSON = (response.stream ?? []).enumerated().compactMap { index, step in step.message.map { (index, $0) } }
        guard needsSchemas(draft) else {
            if let warning = readAsGRPCByDefault(draft, schemas: schemas) { warnings.append(warning) }
            return Outcome(error: nil, warnings: warnings)
        }
        guard let schemas else {
            let why = schemaReason.map { " (\($0))" } ?? ""
            return Outcome(error: "no schema for \(draft.match.method)\(why): give the project's descriptor sets (network.protobuf), or answer with bodyBase64 or error", warnings: warnings)
        }
        let methods = schemas.methods(matching: draft.match.method)
        guard !methods.isEmpty else {
            return Outcome(error: "no gRPC method in the schemas matches \(draft.match.method)", warnings: warnings)
        }
        for (index, text) in streamJSON {
            let json: ProtoJSONValue
            do {
                json = try ProtoJSONValue.parse(text)
            } catch {
                return Outcome(error: "stream[\(index)].message is not JSON: \(error)", warnings: warnings)
            }
            for method in methods {
                do {
                    _ = try ProtoJSON.encode(json, messageType: method.outputType, pool: schemas.pool, path: "stream[\(index)].message")
                } catch {
                    let message = (error as? ProtoJSONError)?.message ?? "\(error)"
                    return Outcome(error: "\(method.path) streams \(method.outputType): \(message)", warnings: warnings)
                }
            }
        }
        if answersWithJSON, let text = response.bodyJSON {
            let json: ProtoJSONValue
            do {
                json = try ProtoJSONValue.parse(text)
            } catch {
                return Outcome(error: "body is not JSON: \(error)", warnings: warnings)
            }
            for method in methods {
                do {
                    _ = try ProtoJSON.encode(json, messageType: method.outputType, pool: schemas.pool)
                } catch {
                    let message = (error as? ProtoJSONError)?.message ?? "\(error)"
                    return Outcome(error: "\(method.path) answers \(method.outputType): \(message)", warnings: warnings)
                }
            }
        }
        return Outcome(error: nil, warnings: warnings)
    }
}
