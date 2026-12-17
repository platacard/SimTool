import Foundation
import SimToolNetworkLogger

/// What a `passthrough` rule may change in the request it lets through to the
/// backend: the headers (HTTP) or metadata (gRPC) it sets, replaces or drops.
/// Checked as a rule is posted — the REST API, `mock_set` and a test's
/// `mocks:` alike — so a rule that cannot go on as written is refused with the
/// path to the bad field instead of breaking the request on the wire.
public enum MockRequestRewrite {
    /// How a request is framed on the wire: the proxy writes it itself.
    static let framing: Set<String> = ["content-length", "te", "transfer-encoding"]
    /// What belongs to one hop, not to the request: HTTP/2 forbids them.
    static let hop: Set<String> = ["connection", "keep-alive", "proxy-connection", "upgrade"]
    /// RFC 9110's `tchar`: what a header name is made of.
    private static let nameCharacters = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~")
        .union(CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"))

    /// Why `name` cannot be set or dropped; nil when it can.
    public static func nameProblem(_ name: String) -> String? {
        let lowered = name.lowercased()
        if name.isEmpty { return "an empty name" }
        if name.hasPrefix(":") {
            return "a pseudo-header is the request itself (its method, path, authority, scheme): it cannot be changed"
        }
        if lowered == "host" {
            return "host is the request's authority (HTTP/2's :authority): it cannot be changed — the request still goes to the host the app reached"
        }
        if framing.contains(lowered) {
            return "\(lowered) frames the request on the wire, which the proxy does itself: it cannot be changed"
        }
        if hop.contains(lowered) {
            return "\(lowered) belongs to one connection, not to the request (HTTP/2 forbids it): it cannot be changed"
        }
        if name.unicodeScalars.contains(where: { !nameCharacters.contains($0) }) {
            return "not a header name: letters, digits and !#$%&'*+-.^_`|~ only"
        }
        return nil
    }

    /// Whether the proxy may set or drop `name` — what a posted rule was
    /// checked for; the proxy skips anything else rather than break a request.
    public static func isChangeable(_ name: String) -> Bool {
        nameProblem(name) == nil
    }

    /// What the rule answers with of its own: a request it answers never
    /// reaches the backend, so there is nothing to rewrite.
    private static func ownAnswer(of response: MockResponse) -> String? {
        if response.reset == true { return "reset" }
        if response.stream != nil { return "stream" }
        if response.kind == .error { return "error" }
        if response.bodyBase64 != nil { return "bodyBase64" }
        if response.bodyJSON != nil { return "body" }
        return nil
    }

    /// Why the rule's rewrite cannot be taken, starting with the path to the
    /// bad field (`requestHeaders.:authority: …`); nil when it can, or when
    /// the rule rewrites nothing (both left out or empty).
    public static func problem(in response: MockResponse) -> String? {
        guard response.rewritesRequest else { return nil }
        let field = (response.requestHeaders ?? [:]).isEmpty ? "removeRequestHeaders" : "requestHeaders"
        if let answer = ownAnswer(of: response) {
            return "\(field) changes a request on its way to the backend, and a rule that answers with \(answer) never sends it there: give passthrough: true instead of \(answer)"
        }
        guard response.passthrough == true else {
            return "\(field) changes a request on its way to the backend: give passthrough: true with it"
        }
        let sets = response.requestHeaders ?? [:]
        var named: [String: String] = [:]
        for name in sets.keys.sorted() {
            if let why = nameProblem(name) {
                return name.isEmpty ? "requestHeaders: \(why)" : "requestHeaders.\(name): \(why)"
            }
            if let earlier = named[name.lowercased()] {
                return "requestHeaders.\(name): named twice, as \(earlier) and \(name) — names compare case-insensitively"
            }
            named[name.lowercased()] = name
            let value = sets[name] ?? ""
            if value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) {
                return "requestHeaders.\(name): the value holds a line break or NUL, which no header can carry"
            }
        }
        for (index, name) in (response.removeRequestHeaders ?? []).enumerated() {
            if let why = nameProblem(name) {
                return "removeRequestHeaders[\(index)]: \(why)"
            }
            if let set = named[name.lowercased()] {
                return "removeRequestHeaders[\(index)]: \(name) is set in requestHeaders too (as \(set)): a header is set or dropped, not both"
            }
        }
        return nil
    }
}
