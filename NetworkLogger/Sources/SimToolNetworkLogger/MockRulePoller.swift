import Foundation

/// Periodically fetches mock rules from the SimTool server and applies them to a `MockStore`.
/// Best-effort: network failures are swallowed and the last known rules remain in effect.
///
/// For an app whose own interceptor answers SimTool's mock rules. An app that
/// routes its connections through SimTool's proxy (`SimToolProxy`) needs
/// neither: the proxy answers the rules on the wire, from the moment they are
/// posted, for every protocol it decrypts.
@available(*, deprecated, message: "SimTool's proxy answers mock rules on the wire: route the app with SimToolProxy.routeConnections() and name its hosts in network.intercept. The poller serves apps that mock in an interceptor of their own; it goes in SimTool 2.0.")
public final class MockRulePoller: @unchecked Sendable {
    private let store: MockStore
    private let session: URLSession
    private let mocksURL: URL
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    public init(serverURL: URL, store: MockStore, session: URLSession = .shared) {
        self.store = store
        self.session = session
        self.mocksURL = Self.endpointURL(for: serverURL)
    }

    /// Performs one fetch and applies it. Safe to call repeatedly.
    public func refresh() async {
        let since = store.currentGeneration
        guard let url = Self.pollURL(mocksURL, since: since) else { return }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 2
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, _) = try await session.data(for: request)
            let payload = try NetworkLoggerJSON.decoder.decode(MockRuleListPayload.self, from: data)
            if !payload.unchanged {
                store.replace(rules: payload.rules, generation: payload.generation)
            }
        } catch {
            // Best-effort: keep last known rules.
        }
    }

    public func start(intervalSeconds: Double = 2) {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: UInt64(intervalSeconds * 1_000_000_000))
            }
        }
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        task?.cancel()
        task = nil
    }

    /// One poll: what the app already holds, and which logger release asks. The
    /// version rides along so the server can tell an app whose logger is another
    /// release than the simtool serving it (the `doctor` tool, the viewer).
    static func pollURL(_ mocksURL: URL, since: Int) -> URL? {
        var components = URLComponents(url: mocksURL, resolvingAgainstBaseURL: false)
        var items = [URLQueryItem(name: "loggerVersion", value: SimToolNetworkLogger.version)]
        if since >= 0 { items.insert(URLQueryItem(name: "since", value: String(since)), at: 0) }
        components?.queryItems = items
        return components?.url
    }

    static func endpointURL(for serverURL: URL) -> URL {
        let path = serverURL.path
        if path.hasSuffix("/api/v1/mocks") { return serverURL }
        if path.hasSuffix("/api/v1") { return serverURL.appendingPathComponent("mocks") }
        return serverURL.appendingPathComponent("api/v1/mocks")
    }
}
