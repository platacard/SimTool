import Foundation
import SimToolClient
import SimToolCore
import SimToolOperations

/// The log tools: what the app and the system wrote.
enum LogTools {
    static let all: [MCPToolDefinition] = [logsTail, logsFollow]

    static let logsTail = MCPToolDefinition(
        name: "logs_tail",
        title: "Recent logs",
        summary: "A bounded snapshot of the simulator's log: collects for `seconds`, answers with the last `lines`. With `stdout` the app's stdout/print comes too, stamped with its source — the app is terminated and relaunched to attach its console. For logs that go on, logs_follow.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: false),
        parameters: [
            .device,
            .app(default: .projectBundleId, emptyMeansAll: true, help: "Bundle id or subsystem prefix to keep."),
            .integer("lines", "Maximum number of lines to answer with.", default: 200),
            .number("seconds", "Seconds to collect from the log stream.", default: 2),
            .flag("stdout", "Also capture the app's stdout/print output, which relaunches the app to attach its console. Needs `app`."),
        ],
        run: { arguments, context in
            let request = try tailRequest(arguments, project: context.project)
            return .payload(try await LogOperations.tail(request, context: context.operation))
        }
    )

    /// A call read into what it asks for: `app` is the project's unless the
    /// call names one, and "" is every process.
    static func tailRequest(_ arguments: MCPArguments, project: ProjectContext) throws -> LogTailRequest {
        try LogTailRequest(
            device: arguments.string("device"),
            app: arguments.string("app") ?? project.config?.bundleId,
            lines: try arguments.int("lines") ?? 200,
            seconds: arguments.double("seconds") ?? 2,
            captureStdout: arguments.bool("stdout") ?? false
        )
    }

    static let logsFollow = MCPToolDefinition(
        name: "logs_follow",
        title: "Follow the app's logs",
        summary: "Log lines this project's server captures, read on from a cursor: call without `since` to start capturing (it answers with what is there and a `cursor`), then with `since` set to the last `cursor` for what came after. `waitSeconds` waits for a line to arrive. Needs the server (server_start). For a few seconds of logs without one, logs_tail.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: false),
        parameters: [
            .integer("since", "The `cursor` of the previous answer; omit to (re)start the capture."),
            .integer("limit", "Most lines to answer with (default 200).", default: 200),
            .app(default: .projectBundleId, help: "Bundle id or subsystem prefix to capture. Used when the capture starts."),
            .flag("stdout", "Also capture the app's stdout/print, which relaunches it. Used when the capture starts."),
            .number("waitSeconds", "Wait up to this long for a line when there is none yet (default 0)."),
        ],
        run: { arguments, context in
            guard let server = context.project.server, let url = URL(string: server.api) else {
                throw SimToolError("No SimTool server is running for this project: start it with server_start, or read a few seconds of logs with logs_tail.")
            }
            let client = SimToolClient(baseURL: url)
            let request = FollowRequest(arguments: arguments, project: context.project)
            return try await follow(request, client: client, waitBudget: context.waitBudget)
        }
    )

    /// A call read into what it asks for.
    struct FollowRequest: Equatable {
        var since: Int?
        var limit: Int
        var app: String?
        var captureStdout: Bool
        var waitSeconds: Double

        init(arguments: MCPArguments, project: ProjectContext) {
            since = try? arguments.int("since")
            limit = max(1, (try? arguments.int("limit")) ?? 200)
            let app = arguments.string("app") ?? project.config?.bundleId
            self.app = app?.isEmpty == true ? nil : app
            captureStdout = arguments.bool("stdout") ?? false
            waitSeconds = max(arguments.double("waitSeconds") ?? 0, 0)
        }
    }

    static func follow(_ request: FollowRequest, client: SimToolClient, waitBudget: TimeInterval) async throws -> MCPToolOutput {
        var started: JSONValue?
        if request.since == nil {
            let status = try await client.startLogCapture(app: request.app, captureStdout: request.captureStdout)
            started = try json(status)
        }
        let deadline = Date().addingTimeInterval(min(request.waitSeconds, waitBudget))
        var payload = try await client.logCaptureEntries(since: request.since, limit: request.limit)
        while payload.entries.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(500))
            payload = try await client.logCaptureEntries(since: request.since, limit: request.limit)
        }
        var object = try json(payload).objectValue ?? [:]
        if let started { object["capture"] = started }
        return .payload(JSONValue.object(object))
    }

    private static func json<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSON.compactEncoder.encode(value))
    }
}
