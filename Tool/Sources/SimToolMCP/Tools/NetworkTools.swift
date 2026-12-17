import Foundation
import SimToolCore
import SimToolOperations

/// The network tools: the app's calls, the mock rules that answer them, the
/// live streams through SimTool's proxy and the proxy itself, and the
/// simulator's own network log.
enum NetworkTools {
    static let all: [MCPToolDefinition] = [networkEvents, networkSnapshot, mockSet, mockList, mockRemove, mockClear, networkStream, proxy]

    // MARK: - network_events

    static let networkEvents = MCPToolDefinition(
        name: "network_events",
        title: "The app's network calls",
        summary: "The calls and stream events of the app, as SimTool's proxy or the app's network logger reported them. One line of facts per call by default (`brief`): find the call that way, then read it whole with `method` and `brief` false. `method` keeps the calls whose gRPC method or HTTP path contains the text, case-insensitive — a call as mock_set's `method` names it — and `limit` then counts the matching ones.",
        details: "Reads this project's SimTool server, which holds what its proxy saw (proxy mode: the project's `network.intercept` names the hosts it decrypts) or what the app's logger reported to it; without one it reads the app's own container on the simulator, for `app`. The proxy's `tunnel` rows — connections it lets through to hosts it does not decrypt — are left out unless `protocol` is tunnel. A stream's or a socket's events carry its `session`, what network_stream acts on.",
        annotations: .reads,
        parameters: [
            .device,
            .app(help: "Bundle identifier, for the server's filter or for the app's container. Without a server it defaults to this project's app."),
            .string("protocol", "Filter by protocol: http, grpc, websocket, or any name the app's logger reports."),
            .string("session", "Only the events of this stream session."),
            .string("since", "Return events at or after this ISO-8601 timestamp."),
            .string("method", "Only the calls whose gRPC method or HTTP path contains this text, case-insensitive."),
            .integer("limit", "Maximum number of events to return: the latest ones.", default: 200),
            .flag("brief", "One line of facts per event — time, protocol, request, status, duration, mocked, rewritten, error — without bodies, headers and metadata. Pass false to read the events whole.", default: true),
            .server, .host, .port,
        ],
        projectNotes: { project in
            [project.server.map { "Talks to this project's SimTool server at \($0.url)." }
                ?? "This project's SimTool server is not running: start it with server_start, or the app's container is read."]
        },
        run: { arguments, context in
            let target = try ServerTarget.resolve(arguments, project: context.project, required: false)
            let request = try eventsRequest(arguments, project: context.project, target: target)
            return .payload(try await NetworkOperations.events(request, server: target.url, context: context.operation))
        }
    )

    /// A call read into what it asks for. Without a server the app's container
    /// is read, which needs an app: the project's, unless the call names one.
    static func eventsRequest(_ arguments: MCPArguments, project: ProjectContext, target: ServerTarget) throws -> NetworkEventsRequest {
        var app = arguments.string("app")
        if target.url == nil, app == nil { app = project.config?.bundleId }
        return NetworkEventsRequest(
            app: app,
            networkProtocol: arguments.string("protocol"),
            session: arguments.string("session"),
            since: arguments.string("since"),
            method: arguments.string("method"),
            limit: try arguments.int("limit") ?? 200,
            brief: arguments.bool("brief") ?? true,
            device: arguments.string("device")
        )
    }

    // MARK: - network_snapshot

    static let networkSnapshot = MCPToolDefinition(
        name: "network_snapshot",
        title: "The simulator's network log",
        summary: "Recent network-related lines of the simulator's system log, collected for a few seconds. For the app's own calls, network_events.",
        annotations: MCPToolAnnotations(),
        exposure: .extended,
        parameters: [
            .device,
            .number("seconds", "Seconds to collect from the log stream.", default: 2),
            .integer("limit", "Maximum number of events to return.", default: 200),
        ],
        run: { arguments, context in
            .payload(try await NetworkOperations.snapshot(
                device: arguments.string("device"),
                seconds: arguments.double("seconds") ?? 2,
                limit: try arguments.int("limit") ?? 200,
                context: context.operation
            ))
        }
    )

    // MARK: - mock_*

    /// What the project says of the server the mock tools talk to.
    private static func serverNotes(_ project: ProjectContext) -> [String] {
        [project.server.map { "Talks to this project's SimTool server at \($0.url)." }
            ?? "Talks to this project's SimTool server, which is not running: start it with server_start."]
    }

    static let mockSet = MCPToolDefinition(
        name: "mock_set",
        title: "Add a mock rule",
        summary: "Adds a mock rule: a request of the app that matches `method` (and the optional constraints) is answered with `body`, or with a gRPC status `error`, instead of reaching the backend. Give exactly one of `body` and `error` — in proxy mode, or one of `bodyBase64`, `passthrough` and `reset`; an HTTP `status` alone answers too.",
        details: """
        Find `method` first: make the app send the call once and read it in network_events. The app picks the rule up on its next poll of the server (every 2 s), with no relaunch. A `body` is the JSON form of the call's response; one the app cannot decode into that response is not applied, and the real backend answers — `error` (a canonical gRPC status name) is the cheaper way to a corner case. A rule set here lives outside any test: for a scenario a YAML test should reproduce, declare it in the test's `mocks:` with `strict: true` instead.

        In proxy mode (the project's .simtool/config.yml names its hosts in `network.intercept`; doctor says whether it is on) SimTool's proxy answers instead, and the rules differ: a rule holds from the moment it is posted (no polling); a `body` is checked against the project's protobuf schemas as it is posted and refused with the path to the bad field — a glob that matches several methods must fit each, so narrow `method` when it matches other versions of a service; HTTP calls are mocked too (`status`, `headers`, `matchHost`, `httpMethod`), on HTTP/2 and HTTP/1.1; an `error` carries `trailers`; `bodyBase64` answers without schemas; `passthrough` with `delay` holds the real answer back; `passthrough` with `requestHeaders` / `removeRequestHeaders` sends the request to the backend with those headers (gRPC: metadata) set or dropped — matching sees the request as the app sent it, a stream takes the rule when it opens, and network_events shows the request as it went on, with `rawMetadata.rewrittenHeaders` naming each change (`{"x-device-model": {"from": "…", "to": "…"}}`; `rewritten` in the brief list); pseudo-headers, `host`, `content-length`, `te`, `transfer-encoding` and connection headers are refused; `reset` cuts the request off. A call the app answers itself (its own debug mocks, a cache) never reaches the proxy, so no rule fires for it. A live gRPC stream or WebSocket: network_stream.
        """,
        annotations: .acts,
        parameters: [
            .string("method", "gRPC full-method or HTTP path to match. Supports * globbing.", required: true),
            .keyValues("matchHeader", "Header/metadata equality constraints, as an object or KEY=VALUE entries."),
            .json("matchBody", "JSON subset the request must contain."),
            .json("body", "Success response body as JSON (an object or array, or JSON text); exclusive with `error`."),
            .string("error", "gRPC error status name, for example unavailable; exclusive with `body`."),
            .string("message", "Error status message."),
            .integer("delay", "Artificial delay before responding, milliseconds.", default: 0),
            .integer("skip", "Skip the first N matches before firing.", default: 0),
            .integer("times", "Fire at most M times after skip."),
            .string("matchHost", "SimTool's proxy: the host to match, * globbing (any decrypted host by default)."),
            .string("protocol", "SimTool's proxy: grpc or http (http when `status` or `httpMethod` is given, else grpc)."),
            .string("httpMethod", "SimTool's proxy: the HTTP method to match, GET, POST…"),
            .integer("status", "SimTool's proxy: the HTTP status to answer with."),
            .keyValues("headers", "SimTool's proxy: response headers (HTTP) or response metadata (gRPC), as an object or KEY=VALUE entries."),
            .keyValues("trailers", "SimTool's proxy: gRPC trailers beside the status, as an object or KEY=VALUE entries — the details an error carries (`grpc-status-details-bin`, a retry hint)."),
            .string("bodyBase64", "SimTool's proxy: the gRPC message or HTTP body as bytes, base64 — no schemas needed."),
            .flag("passthrough", "SimTool's proxy: the backend's own answer, held back `delay` milliseconds."),
            .keyValues("requestHeaders", "SimTool's proxy, with `passthrough`: headers (HTTP) or metadata (gRPC) to set or replace before the request goes to the backend, as an object or KEY=VALUE entries. Names compare case-insensitively."),
            .strings("removeRequestHeaders", "SimTool's proxy, with `passthrough`: names of headers (gRPC: metadata) to drop before the request goes to the backend."),
            .flag("reset", "SimTool's proxy: cut the request off, as a failing network would."),
            .server, .host, .port,
        ],
        projectNotes: serverNotes,
        run: { arguments, context in
            let target = try ServerTarget.resolve(arguments, project: context.project, required: true)
            let request = try setRequest(arguments)
            guard let url = target.url else { throw SimToolError("No SimTool server to talk to.") }
            return .payload(try await MockOperations.set(request, server: url))
        }
    )

    static func setRequest(_ arguments: MCPArguments) throws -> MockSetRequest {
        try MockSetRequest(
            method: try arguments.requiredString("method"),
            matchHeader: arguments.keyValues("matchHeader"),
            matchBody: arguments.jsonText("matchBody"),
            body: arguments.jsonText("body"),
            error: arguments.string("error"),
            message: arguments.string("message"),
            delay: try arguments.int("delay") ?? 0,
            skip: try arguments.int("skip") ?? 0,
            times: try arguments.int("times"),
            matchHost: arguments.string("matchHost"),
            networkProtocol: arguments.string("protocol"),
            httpMethod: arguments.string("httpMethod"),
            status: try arguments.int("status"),
            headers: arguments.keyValues("headers"),
            trailers: arguments.keyValues("trailers"),
            bodyBase64: arguments.string("bodyBase64"),
            passthrough: arguments.bool("passthrough") ?? false,
            reset: arguments.bool("reset") ?? false,
            requestHeaders: arguments.keyValues("requestHeaders"),
            removeRequestHeaders: arguments.strings("removeRequestHeaders")
        )
    }

    static let mockList = MCPToolDefinition(
        name: "mock_list",
        title: "List the mock rules",
        summary: "The mock rules active on the server, with their ids — and in proxy mode `hits`, how many times each answered.",
        annotations: .reads,
        parameters: [.server, .host, .port],
        projectNotes: serverNotes,
        run: { arguments, context in
            let url = try serverURL(arguments, context)
            return .payload(try await MockOperations.list(server: url))
        }
    )

    static let mockRemove = MCPToolDefinition(
        name: "mock_remove",
        title: "Remove a mock rule",
        summary: "Removes one mock rule by its id.",
        annotations: .acts,
        parameters: [
            .string("id", "Mock rule id, for example mock-1.", required: true),
            .server, .host, .port,
        ],
        projectNotes: serverNotes,
        run: { arguments, context in
            let url = try serverURL(arguments, context)
            return .payload(try await MockOperations.remove(id: try arguments.requiredString("id"), server: url))
        }
    )

    static let mockClear = MCPToolDefinition(
        name: "mock_clear",
        title: "Remove every mock rule",
        summary: "Removes all mock rules.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: true, openWorld: false),
        parameters: [.server, .host, .port],
        projectNotes: serverNotes,
        run: { arguments, context in
            let url = try serverURL(arguments, context)
            return .payload(try await MockOperations.clear(server: url))
        }
    )

    // MARK: - network_stream

    static let networkStream = MCPToolDefinition(
        name: "network_stream",
        title: "A live stream or WebSocket through the proxy",
        summary: "The gRPC streams and WebSockets open through SimTool's proxy, and what to do to one while it is live: put a message into it, end it with a status, cut it off — for a WebSocket, send into it, close it with a code, drop it, or publish into a Centrifugo channel.",
        details: """
        Proxy mode only (the project's `network.intercept` names the hosts SimTool's proxy decrypts). `session` is the stream's, as action list and network_events show it; one that has ended answers an error saying so.

          action list                                   the open streams and sockets: session, kind, path, host
          inject, session s, message {…}                 a gRPC message to the app, between the backend's (or bodyBase64)
          end, session s, status unavailable, reason r   ends the app's side with that status (ok by default), trailers too; the backend's is cancelled
          reset, session s                              cuts the gRPC stream off
          send, session s, text t                       a WebSocket message to the app (or bodyBase64; toBackend true: to the backend)
          close, session s, code 3005, reason r         a close frame to the app (for Centrifugo, its disconnect code); the backend's side closes
          drop, session s                               both connections dropped without a close frame — the app reconnects and recovers
          publish, session s, channel c, message {…}    a publication into a Centrifugo channel, to the app, without an offset

        What goes in is the backend's still, and the app answers it as the backend's: a Centrifugo ping sent to the app (an empty reply, bodyBase64 "AA==") makes it pong a server that never pinged, and Centrifugo then disconnects it with 3501 "bad request" — a code its client does not reconnect after, so the socket is gone until the app restarts. To exercise Centrifugo, use publish, close and drop, not raw protocol frames.

        A test answers a stream from the start with a rule's `stream:` steps instead.
        """,
        annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: false),
        parameters: [
            .choice("action", "What to do; list by default.", StreamAction.allCases.map(\.rawValue), default: StreamAction.list.rawValue),
            .string("session", "The stream's session, as action list and network_events show it."),
            .json("message", "inject: the gRPC message as JSON, written through the method's response type. publish: the publication's data, JSON or text."),
            .string("text", "send: the WebSocket message as text."),
            .string("bodyBase64", "inject or send: the message as bytes, base64 — no schemas needed."),
            .flag("toBackend", "send: to the backend instead of the app."),
            .string("status", "end: a gRPC status name or number (ok by default)."),
            .string("reason", "end: the status message. close: the close reason."),
            .keyValues("trailers", "end: gRPC trailers, as an object or KEY=VALUE entries."),
            .integer("code", "close: the close code (1000 by default)."),
            .string("channel", "publish: the Centrifugo channel, as the app subscribed to it."),
            .keyValues("tags", "publish: the publication's tags, as an object or KEY=VALUE entries."),
            .server, .host, .port,
        ],
        projectNotes: serverNotes,
        run: { arguments, context in
            let request = try streamRequest(arguments)
            return .payload(try await ProxyOperations.stream(request, server: try serverURL(arguments, context)))
        }
    )

    static func streamRequest(_ arguments: MCPArguments) throws -> StreamRequest {
        try StreamRequest(
            action: arguments.string("action"),
            session: arguments.string("session"),
            message: arguments.jsonText("message"),
            text: arguments.string("text"),
            bodyBase64: arguments.string("bodyBase64"),
            toBackend: arguments.bool("toBackend") ?? false,
            status: arguments.string("status"),
            reason: arguments.string("reason"),
            trailers: arguments.keyValues("trailers"),
            code: try arguments.int("code"),
            channel: arguments.string("channel"),
            tags: arguments.keyValues("tags")
        )
    }

    // MARK: - proxy

    static let proxy = MCPToolDefinition(
        name: "proxy",
        title: "SimTool's proxy",
        summary: "What SimTool's proxy decrypts for the apps SimTool launches — the hosts `network.intercept` names — the hosts it saw and what went wrong, and what puts it right.",
        details: """
        In proxy mode the server's proxy logs and mocks the app's calls instead of the app's own network logger; an app goes through it once it calls `SimToolProxy.routeConnections()` at its start.

          no arguments                  decrypted hosts and their mode (mitm, blind, degraded and why), the launches it was given, warnings, the protobuf schemas
          action reset, hostName h      decrypt a host again that the proxy gave up on (the app refused its certificate); without hostName, every one
          action refresh-schemas        build the project's protobuf schemas again with network.protobuf.generate, whatever their cache key says
          action authority              SimTool's interception authorities on this Mac: certificate, fingerprint, the hosts each may vouch for — a device trusts it once; it is not the network door's
          action prune-authorities      remove every interception authority but the one in use (a list of hosts that grew past it made a new one)
        """,
        // prune-authorities deletes files.
        annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: false),
        exposure: .extended,
        parameters: [
            .choice("action", "What to do; status by default.", ProxyAction.allCases.map(\.rawValue), default: ProxyAction.status.rawValue),
            .string("hostName", "reset: the host to decrypt again, as the status lists it; without it, every one."),
            .server, .host, .port,
        ],
        projectNotes: serverNotes,
        run: { arguments, context in
            let request = try proxyRequest(arguments)
            let url = request.action.needsServer ? try serverURL(arguments, context) : nil
            return .payload(try await ProxyOperations.run(request, server: url))
        }
    )

    static func proxyRequest(_ arguments: MCPArguments) throws -> ProxyRequest {
        try ProxyRequest(action: arguments.string("action"), host: arguments.string("hostName"))
    }

    private static func serverURL(_ arguments: MCPArguments, _ context: MCPToolContext) throws -> URL {
        let target = try ServerTarget.resolve(arguments, project: context.project, required: true)
        guard let url = target.url else { throw SimToolError("No SimTool server to talk to.") }
        return url
    }
}
