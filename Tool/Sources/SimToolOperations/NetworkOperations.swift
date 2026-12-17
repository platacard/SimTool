import Foundation
import SimToolClient
import SimToolCore
import SimToolNetworkLogger

/// What `network_events` asks for. Empty text counts as not given.
public struct NetworkEventsRequest: Sendable, Equatable {
    public var app: String?
    public var networkProtocol: String?
    public var session: String?
    public var since: String?
    /// Only the calls whose gRPC method or HTTP path contains this text.
    public var method: String?
    public var limit: Int
    /// Facts per event, without bodies, headers and metadata.
    public var brief: Bool
    /// The simulator, for a read of the app's container.
    public var device: String?

    public init(
        app: String? = nil,
        networkProtocol: String? = nil,
        session: String? = nil,
        since: String? = nil,
        method: String? = nil,
        limit: Int = 200,
        brief: Bool = true,
        device: String? = nil
    ) {
        func given(_ text: String?) -> String? { text.flatMap { $0.isEmpty ? nil : $0 } }
        self.app = given(app)
        self.networkProtocol = given(networkProtocol)
        self.session = given(session)
        self.since = given(since)
        self.method = given(method)
        self.limit = limit
        self.brief = brief
        self.device = given(device)
    }
}

/// An event as the brief list shows it.
public struct NetworkBriefEvent: Codable, Equatable, Sendable {
    public var id: String
    public var timestamp: String
    public var app: String?
    public var `protocol`: String
    public var request: String
    public var status: String?
    public var durationMilliseconds: Int
    public var mocked: Bool
    public var mockRuleId: String?
    public var error: String?
    public var launchId: Int?
    /// A stream's or a socket's session: what `network_stream` acts on.
    public var session: String?
    /// A mock rule changed the request's headers on its way to the backend:
    /// read the event whole for `rawMetadata.rewrittenHeaders`.
    public var rewritten: Bool?
}

public struct NetworkBriefPayload: Codable, Equatable, Sendable {
    public var eventCount: Int
    public var events: [NetworkBriefEvent]
    public var warnings: [String]
}

/// What `network_events` answers: the brief list, or the events whole.
public enum NetworkEventsAnswer: Encodable, Sendable, Equatable {
    case brief(NetworkBriefPayload)
    case events(NetworkLoggerEventsPayload)

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .brief(let payload): try payload.encode(to: encoder)
        case .events(let payload): try payload.encode(to: encoder)
        }
    }
}

public enum NetworkOperations {
    /// What the server or the app's container is asked for when `method`
    /// filters here: every event they hold, so that `limit` counts the
    /// matching ones rather than the latest of all.
    public static let everyEvent = 1_000_000

    /// The app's calls, from a SimTool server (`server`), or — without one —
    /// from the app's own container on the simulator, which needs `app`.
    public static func events(_ request: NetworkEventsRequest, server: URL?, context: OperationContext) async throws -> NetworkEventsAnswer {
        let networkProtocol = request.networkProtocol.map { NetworkLoggerProtocol($0) }
        // SimTool's proxy logs every connection it lets through to a host it
        // does not decrypt — analytics, ads, CDNs — as a `tunnel` row; among
        // the app's calls they are noise, so only `protocol: tunnel` asks for them.
        let hidesTunnels = networkProtocol == nil
        let fetchLimit = request.method == nil && !hidesTunnels ? request.limit : everyEvent
        var payload: NetworkLoggerEventsPayload
        if let server {
            payload = try await SimToolClient(baseURL: server).networkLoggerEvents(
                app: request.app,
                networkProtocol: networkProtocol,
                session: request.session,
                since: request.since,
                limit: fetchLimit
            )
        } else {
            guard let app = request.app else {
                throw SimToolError("Without a SimTool server the app's container is read, which needs `app` (a bundle id): pass it, or start the server with server_start, or name one with `server`.")
            }
            let device = try await resolveDeviceToDrive(request.device, context: context)
            payload = try await SimulatorNetworkLoggerClient.events(
                deviceUDID: device.udid,
                appBundleID: app,
                filter: NetworkLoggerEventFilter(networkProtocol: networkProtocol, session: request.session, since: request.since, limit: fetchLimit)
            )
        }
        if request.method != nil || hidesTunnels {
            payload = filter(payload, method: request.method, hidingTunnels: hidesTunnels, limit: request.limit)
        }
        return request.brief ? .brief(brief(payload)) : .events(payload)
    }

    /// The latest `limit` events whose request — as the viewer shows it: a
    /// gRPC method, an HTTP method and URL, a stream's channel — contains
    /// `method` (any, without one); `hidingTunnels` leaves out the proxy's
    /// `tunnel` rows.
    public static func filter(_ payload: NetworkLoggerEventsPayload, method: String?, hidingTunnels: Bool = false, limit: Int) -> NetworkLoggerEventsPayload {
        let matching = payload.events.filter { event in
            if hidingTunnels, event.networkProtocol.rawValue == "tunnel" { return false }
            guard let method else { return true }
            return [event.displayRequest, event.request.path, event.request.url]
                .contains { $0?.localizedCaseInsensitiveContains(method) == true }
        }
        return NetworkLoggerEventsPayload(events: Array(matching.suffix(max(0, limit))), warnings: payload.warnings)
    }

    /// The payload without bodies, headers and metadata: fifteen gRPC calls
    /// with their bodies run to tens of kilobytes, which an agent reads
    /// in full to find the one call it needs.
    public static func brief(_ payload: NetworkLoggerEventsPayload) -> NetworkBriefPayload {
        NetworkBriefPayload(
            eventCount: payload.eventCount,
            events: payload.events.map { event in
                NetworkBriefEvent(
                    id: event.id,
                    timestamp: event.timestamp,
                    app: event.displayApp.isEmpty ? nil : event.displayApp,
                    protocol: event.networkProtocol.rawValue,
                    request: event.displayRequest,
                    status: event.displayStatus.isEmpty ? nil : event.displayStatus,
                    durationMilliseconds: Int(event.durationMilliseconds.rounded()),
                    mocked: event.mocked,
                    mockRuleId: event.mockRuleId,
                    error: event.error?.message,
                    launchId: event.launchId,
                    session: event.stream?.sessionId,
                    rewritten: event.rawMetadata["rewrittenHeaders"] == nil ? nil : true
                )
            },
            warnings: payload.warnings
        )
    }

    /// Recent network-related lines of the simulator's system log.
    public static func snapshot(device: String?, seconds: Double, limit: Int, context: OperationContext) async throws -> NetworkSnapshotPayload {
        let device = try await resolveDeviceToDrive(device, context: context)
        return try await SimulatorNetworkClient.snapshot(deviceUDID: device.udid, seconds: seconds, limit: limit)
    }
}
