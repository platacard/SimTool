import Foundation
import SimToolCore

/// Which connections the proxy decrypts. A host the project lists in
/// `network.intercept` is decrypted (`mitm`), any other goes through as it is
/// (`blind`). A listed host whose decryption failed — the app did not trust
/// SimTool's interception authority (pinning, or the authority not installed),
/// or the proxy's own bridge broke — is `degraded`: from then on it goes
/// through as it is too, so the app keeps working without a log, until the
/// server restarts or the `proxy` tool's action `reset` names it.
public final class InterceptPolicy: @unchecked Sendable {
    public enum Mode: String, Codable, Equatable, Sendable {
        case mitm, blind, degraded
    }

    public struct HostState: Codable, Equatable, Sendable {
        public var host: String
        public var mode: Mode
        public var reason: String?
        public var since: String?
        /// Connections the app opened to it.
        public var connections: Int
    }

    public let patterns: InterceptPatterns
    private let lock = NSLock()
    private var degraded: [String: (reason: String, since: Date)] = [:]
    private var seen: [String: Int] = [:]

    public init(patterns: InterceptPatterns) {
        self.patterns = patterns
    }

    /// The mode a new connection to `host` gets; counts it.
    func mode(for host: String) -> Mode {
        let name = host.lowercased()
        return lock.withLock {
            seen[name, default: 0] += 1
            if degraded[name] != nil { return .degraded }
            return patterns.matches(name) ? .mitm : .blind
        }
    }

    /// Whether the host is one the proxy decrypts while it is not degraded.
    public func isIntercepted(_ host: String) -> Bool {
        let name = host.lowercased()
        return lock.withLock { degraded[name] == nil } && patterns.matches(name)
    }

    /// Takes the host off decryption; answers whether it was on it before
    /// (said once, then).
    @discardableResult
    func degrade(_ host: String, reason: String) -> Bool {
        let name = host.lowercased()
        return lock.withLock {
            guard degraded[name] == nil else { return false }
            degraded[name] = (reason, Date())
            return true
        }
    }

    /// Puts a degraded host back on decryption; nil resets all. Answers the hosts reset.
    @discardableResult
    public func reset(_ host: String?) -> [String] {
        lock.withLock {
            guard let host else {
                defer { degraded.removeAll() }
                return degraded.keys.sorted()
            }
            return degraded.removeValue(forKey: host.lowercased()) == nil ? [] : [host.lowercased()]
        }
    }

    public func states() -> [HostState] {
        let formatter = ISO8601DateFormatter()
        return lock.withLock {
            Set(seen.keys).union(degraded.keys).sorted().map { host in
                if let degraded = degraded[host] {
                    return HostState(host: host, mode: .degraded, reason: degraded.reason, since: formatter.string(from: degraded.since), connections: seen[host] ?? 0)
                }
                return HostState(host: host, mode: patterns.matches(host) ? .mitm : .blind, reason: nil, since: nil, connections: seen[host] ?? 0)
            }
        }
    }
}
