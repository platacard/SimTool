import Foundation
import Network

/// Sends an app's network connections through the proxy SimTool offers it.
///
/// SimTool sets `SIMTOOL_PROXY_URL` when it launches the app:
///
/// - on a physical iPhone or iPad from a server open to the network — an
///   HTTP CONNECT proxy behind the server's TLS,
///   `https://<launch>:<token>@<the Mac>:<port>`. Routed through it, the app
///   reaches what the Mac reaches — over the Mac's VPN — while the device has
///   none;
/// - in the simulator and on a device, when the project names hosts in
///   `network.intercept` (proxy mode) — `http://<launch>:<token>@127.0.0.1:<port>`
///   in the simulator. SimTool's proxy then decrypts the traffic to those
///   hosts with its interception authority and logs every call, and the app
///   is launched with `SIMTOOL_NETWORK_LOGGER=0`.
///
/// Traffic to any other host goes through as it is: the proxy sees its host
/// and port only.
///
/// The route covers every Network.framework connection of the process —
/// URLSession, and SwiftNIO on Network.framework (gRPC, Connect) — from the
/// call on, so call it once, before the app's first connection, and in debug
/// builds only:
///
/// ```swift
/// #if DEBUG
/// SimToolProxy.routeConnections(log: { logger.info("\($0)") })
/// #endif
/// ```
///
/// Without the variable — a launch SimTool did not make — nothing changes.
/// What is the app's own stays outside: hosts it reaches directly
/// (`excluding`), or the only hosts it routes (`only`), and where to log.
/// SimTool's server itself, where its loggers report, is always reached
/// directly.
public enum SimToolProxy {
    public static let environmentKey = "SIMTOOL_PROXY_URL"

    /// Routes the process's connections through the proxy SimTool gave it.
    /// Answers whether it did: false without `SIMTOOL_PROXY_URL`, or when
    /// the variable names no proxy.
    @discardableResult
    public static func routeConnections(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        excluding: [String] = [],
        only: [String] = [],
        log: ((String) -> Void)? = nil
    ) -> Bool {
        guard let raw = environment[environmentKey], !raw.isEmpty else { return false }
        guard let address = Address(raw) else {
            log?("\(environmentKey) names no proxy: connections go direct")
            return false
        }
        // NW_DEFAULT_PRIVACY_CONTEXT: the macro is not imported into Swift.
        let context = _nw_privacy_context_default_context
        nw_privacy_context_clear_proxies(context)
        nw_privacy_context_add_proxy(context, configuration(address, excluding: excluding, only: only))
        log?("Connections go through SimTool's proxy at \(address.host):\(address.port)")
        return true
    }

    /// The proxy `SIMTOOL_PROXY_URL` names.
    public struct Address: Equatable, Sendable {
        public var host: String
        public var port: UInt16
        /// Reached over TLS (`https`), as SimTool offers it.
        public var secure: Bool
        public var user: String?
        public var password: String?

        /// `https://user:token@host:port` or `http://…`; nil when it is not one.
        public init?(_ raw: String) {
            guard let url = URL(string: raw), let host = url.host, !host.isEmpty,
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  let port = url.port, (1...Int(UInt16.max)).contains(port) else { return nil }
            self.host = host
            self.port = UInt16(port)
            self.secure = scheme == "https"
            self.user = url.user.map { $0.removingPercentEncoding ?? $0 }
            self.password = url.password.map { $0.removingPercentEncoding ?? $0 }
        }
    }

    /// The Network.framework proxy for `address`: SimTool's own host and
    /// `excluding` reached directly, and — when `only` names hosts — those
    /// alone through the proxy.
    ///
    /// Built on Network.framework's C interface: what it holds can be read
    /// back (`nw_proxy_config_enumerate_excluded_domains`), while the Swift
    /// `ProxyConfiguration` reads its excluded domains back wrong.
    public static func configuration(_ address: Address, excluding: [String] = [], only: [String] = []) -> nw_proxy_config_t {
        let endpoint = nw_endpoint_create_host(address.host, String(address.port))
        let proxy = nw_proxy_config_create_http_connect(endpoint, address.secure ? nw_tls_create_options() : nil)
        if let user = address.user, let password = address.password {
            nw_proxy_config_set_username_and_password(proxy, user, password)
        }
        var excluded: [String] = []
        for domain in [address.host] + excluding where !excluded.contains(domain) {
            excluded.append(domain)
            nw_proxy_config_add_excluded_domain(proxy, domain)
        }
        for domain in only {
            nw_proxy_config_add_match_domain(proxy, domain)
        }
        return proxy
    }
}
