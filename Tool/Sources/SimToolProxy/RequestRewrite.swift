import NIOHPACK
import NIOHTTP1
import SimToolCore
import SimToolNetworkLogger

/// One header a rule changed: what the app sent and what went on to the
/// backend.
struct HeaderChange: Sendable, Equatable {
    /// Lowercased.
    var name: String
    /// The app's value (repeated ones joined as HTTP does); nil when it sent none.
    var from: String?
    /// The value that went on; nil when the rule dropped it.
    var to: String?
}

/// A `passthrough` rule's changes to the request it lets through: headers
/// (gRPC: metadata) it sets or replaces, and ones it drops. Names compare
/// case-insensitively; a header it sets replaces every value the app gave
/// it, and goes last, after the app's own. Matching saw the request as the app
/// sent it; only the backend and the log see the change.
struct RequestRewrite: Sendable {
    /// Set or replaced, in a stable order, with the names as the rule gives them.
    let sets: [(name: String, value: String)]
    /// Every lowercased name the rule touches, set or dropped.
    let touched: Set<String>

    /// The rule's rewrite; nil when it rewrites nothing. Names a posted rule
    /// could not carry (it was refused) are skipped rather than break a request.
    init?(_ rule: MockRule) {
        let response = rule.response
        guard response.passthrough == true, response.rewritesRequest else { return nil }
        sets = (response.requestHeaders ?? [:])
            .filter { MockRequestRewrite.isChangeable($0.key) }
            .sorted { $0.key.lowercased() < $1.key.lowercased() }
            .map { (name: $0.key, value: $0.value) }
        let dropped = (response.removeRequestHeaders ?? []).filter(MockRequestRewrite.isChangeable)
        touched = Set(sets.map { $0.name.lowercased() } + dropped.map { $0.lowercased() })
        guard !touched.isEmpty else { return nil }
    }

    /// The fields as they go on — `lowercase` on HTTP/2, where names must be.
    func apply(to fields: [(String, String)], lowercase: Bool) -> [(String, String)] {
        fields.filter { !touched.contains($0.0.lowercased()) } + sets.map { (lowercase ? $0.name.lowercased() : $0.name, $0.value) }
    }

    /// An HTTP/2 request's headers as they go on; the app's own keep their
    /// order and indexing (a secret stays never-indexed).
    func apply(to headers: HPACKHeaders) -> HPACKHeaders {
        var result = HPACKHeaders()
        for header in headers where !touched.contains(header.name.lowercased()) {
            result.add(name: header.name, value: header.value, indexing: header.indexable)
        }
        for (name, value) in sets {
            let lowered = name.lowercased()
            result.add(name: lowered, value: value, indexing: NetworkLoggerRedactor.isSensitive(lowered) ? .neverIndexed : .indexable)
        }
        return result
    }

    /// An HTTP/1.1 request's headers as they go on, the names as the rule
    /// gives them.
    func apply(to headers: HTTPHeaders) -> HTTPHeaders {
        var result = headers
        for name in touched { result.remove(name: name) }
        for (name, value) in sets { result.add(name: name, value: value) }
        return result
    }

    /// What the rule changed in `fields` (the request as the app sent it),
    /// by name; a header it sets to the value the app already gave is no change.
    func changes(from fields: [(String, String)]) -> [HeaderChange] {
        var sent: [String: String] = [:]
        for (name, value) in fields where !name.hasPrefix(":") {
            let key = name.lowercased()
            sent[key] = sent[key].map { $0 + ", " + value } ?? value
        }
        var set: [String: String] = [:]
        for (name, value) in sets { set[name.lowercased()] = value }
        return touched.sorted().compactMap { name in
            let change = HeaderChange(name: name, from: sent[name], to: set[name])
            return change.from == change.to ? nil : change
        }
    }
}
