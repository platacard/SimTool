import Foundation
import SimToolCore

/// Who may tunnel through the network door, and where to: the door of a
/// server that streams a physical device is an HTTP CONNECT proxy for the app
/// SimTool launches there, so the app reaches what this Mac reaches — over
/// its VPN — while the device has none.
///
/// The door speaks behind its own TLS, on the server's port and certificate,
/// and only to whoever carries the server's token — `Proxy-Authorization:
/// Basic <launch>:<token>` — which only the apps the server launches are
/// given (`SIMTOOL_PROXY_URL`). Anyone else on the network gets 407, not a
/// way into what the Mac's VPN reaches. A CONNECT that passes is handed, as
/// it came, to SimTool's proxy on this Mac's loopback (`ProxyServer`), which
/// tunnels it — or decrypts it, for the hosts the project lists. This Mac's
/// own loopback is not a destination.
struct DoorTunnelPolicy: Sendable {
    let token: String
    /// The proxy on 127.0.0.1 the door hands each CONNECT to.
    let enginePort: UInt16

    init(token: String, enginePort: UInt16) {
        self.token = token
        self.enginePort = enginePort
    }

    /// Pins the token, for an app launched by hand or a script that tries
    /// the proxy: at least 16 characters, URL-safe.
    static let tokenEnvironmentKey = "SIMTOOL_PROXY_TOKEN"

    /// `SIMTOOL_PROXY_TOKEN` when it is long enough, else a fresh one.
    static func token(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let pinned = environment[tokenEnvironmentKey], pinned.count >= 16,
           pinned.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) {
            return pinned
        }
        return makeToken()
    }

    /// A fresh token: 32 random bytes, URL-safe.
    static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Whether the request carries the token as its Basic password.
    func authorizes(_ head: HTTPMessageHead) -> Bool {
        for value in head.values("Proxy-Authorization") {
            let parts = value.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, parts[0].caseInsensitiveCompare("Basic") == .orderedSame,
                  let decoded = Data(base64Encoded: String(parts[1]).trimmingCharacters(in: .whitespaces)),
                  let text = String(data: decoded, encoding: .utf8),
                  let colon = text.firstIndex(of: ":") else { continue }
            if Self.constantTimeEqual(String(text[text.index(after: colon)...]), token) { return true }
        }
        return false
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var difference: UInt8 = 0
        for index in x.indices { difference |= x[index] ^ y[index] }
        return difference == 0
    }

    /// `host:port` or `[v6]:port` of a CONNECT request line.
    static func target(_ authority: String) -> (host: String, port: UInt16)? {
        let host: Substring, portText: Substring
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]"), authority[authority.index(after: close)...].hasPrefix(":") else { return nil }
            host = authority[authority.index(after: authority.startIndex)..<close]
            portText = authority[authority.index(close, offsetBy: 2)...]
        } else {
            guard let colon = authority.lastIndex(of: ":") else { return nil }
            host = authority[..<colon]
            portText = authority[authority.index(after: colon)...]
        }
        guard !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || ".-_:".contains($0) }),
              let port = UInt16(portText), port > 0 else { return nil }
        return (String(host), port)
    }

    /// This Mac's loopback is not reached through the proxy: what listens on
    /// it is the Mac's own, not the network's.
    static func isReachable(host: String) -> Bool {
        let name = host.lowercased()
        if name == "localhost" || name.hasSuffix(".localhost") || name == "::1" || name == "0.0.0.0" { return false }
        if name.hasPrefix("127.") { return false }
        return true
    }
}

extension DoorRequestPlan {
    /// A CONNECT request: a tunnel when the server is a proxy, the request
    /// carries its token and names a host it may reach; refused otherwise.
    static func tunnelPlan(_ head: HTTPMessageHead, policy: DoorTunnelPolicy?) -> DoorRequestPlan {
        guard let policy else {
            return .refuse(status: 405, phrase: "Method Not Allowed", reason: "This server is no proxy: it tunnels only for an app it launched on a physical device")
        }
        guard policy.authorizes(head) else {
            return .refuseProxyAuthentication
        }
        guard head.startLine.count == 3, let target = DoorTunnelPolicy.target(head.startLine[1]) else {
            return .refuse(status: 400, phrase: "Bad Request", reason: "CONNECT names host:port")
        }
        guard DoorTunnelPolicy.isReachable(host: target.host) else {
            return .refuse(status: 403, phrase: "Forbidden", reason: "\(target.host) is this Mac's own: not reached through the proxy")
        }
        return .tunnel(host: target.host, port: target.port)
    }
}
