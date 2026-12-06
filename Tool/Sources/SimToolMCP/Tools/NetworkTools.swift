import Foundation
import SimToolCore
import SimToolOperations

/// The network tools: the app's calls, the mock rules that answer them, and
/// the simulator's own network log.
enum NetworkTools {
    static let all: [MCPToolDefinition] = [networkEvents, networkSnapshot, mockSet, mockList, mockRemove, mockClear]

    // MARK: - network_events

    static let networkEvents = MCPToolDefinition(
        name: "network_events",
        title: "The app's network calls",
        summary: "The calls and stream events the app's network logger reported. One line of facts per call by default (`brief`): find the call that way, then read it whole with `method` and `brief` false. `method` keeps the calls whose gRPC method or HTTP path contains the text, case-insensitive — a call as mock_set's `method` names it — and `limit` then counts the matching ones.",
        details: "Reads this project's SimTool server, which holds what the app's logger reported to it; without one it reads the app's own container on the simulator, for `app`.",
        annotations: .reads,
        parameters: [
            .device,
            .app(help: "Bundle identifier, for the server's filter or for the app's container. Without a server it defaults to this project's app."),
            .string("protocol", "Filter by protocol: http, grpc, websocket, or any name the app's logger reports."),
            .string("session", "Only the events of this stream session."),
            .string("since", "Return events at or after this ISO-8601 timestamp."),
            .string("method", "Only the calls whose gRPC method or HTTP path contains this text, case-insensitive."),
            .integer("limit", "Maximum number of events to return: the latest ones.", default: 200),
            .flag("brief", "One line of facts per event — time, protocol, request, status, duration, mocked, error — without bodies, headers and metadata. Pass false to read the events whole.", default: true),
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
        summary: "Adds a mock rule: a request the app's network logger sees that matches `method` (and the optional header and body constraints) is answered with `body`, or with a gRPC status `error`, instead of reaching the backend. Give exactly one of `body` and `error`.",
        details: "Find `method` first: make the app send the call once and read it in network_events. The app picks the rule up on its next poll of the server (every 2 s), with no relaunch. A `body` is the JSON form of the call's response; one the app cannot decode into that response is not applied, and the real backend answers — `error` (a canonical gRPC status name) is the cheaper way to a corner case. A rule set here lives outside any test: for a scenario a YAML test should reproduce, declare it in the test's `mocks:` with `strict: true` instead.",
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
            times: try arguments.int("times")
        )
    }

    static let mockList = MCPToolDefinition(
        name: "mock_list",
        title: "List the mock rules",
        summary: "The mock rules active on the server, with their ids.",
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

    private static func serverURL(_ arguments: MCPArguments, _ context: MCPToolContext) throws -> URL {
        let target = try ServerTarget.resolve(arguments, project: context.project, required: true)
        guard let url = target.url else { throw SimToolError("No SimTool server to talk to.") }
        return url
    }
}
