import Foundation
import SimToolCore
import SimToolOperations

/// The server tools: the project's own SimTool server.
enum ServerTools {
    static let all: [MCPToolDefinition] = [serverStart, serverStop, devices, sessions]

    static let serverStart = MCPToolDefinition(
        name: "server_start",
        title: "Start this project's SimTool server",
        summary: "Starts this project's SimTool server in the background — the viewer, the mocks, the app's network and state loggers and log capture run there — or answers with the one already running. It keeps running after this session ends; server_stop stops it.",
        details: "It takes the first free port from the configured one and never takes a port from whoever is on it; the answer's `session.url` is where it is.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: false),
        longRunning: true,
        parameters: [
            .string("app", "Bundle id to capture stdout of by default — the server relaunches that app to attach its console."),
            .flag("asleep", "Start with the simulator off: it boots when first used."),
            .flag("noIntercept", "Without SimTool's proxy: the hosts `network.intercept` names are not decrypted, apps reach their backends as they would without SimTool, and the app's own network logger reports and mocks their calls. For a server this call starts."),
        ],
        run: { arguments, context in
            let result = try await ServerOperations.start(
                app: arguments.string("app"),
                asleep: arguments.bool("asleep") ?? false,
                noIntercept: arguments.bool("noIntercept") ?? false,
                context: context.operation
            )
            return .payload(result, notes: result.notes)
        }
    )

    static let serverStop = MCPToolDefinition(
        name: "server_stop",
        title: "Stop this project's SimTool server",
        summary: "Stops this project's SimTool server; it shuts its simulator down unless another server or a build is on it. Servers of other projects are left alone.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: true, openWorld: false),
        run: { _, context in
            let id = try await ServerOperations.stop(context: context.operation)
            return .payload(["killed": id])
        }
    )

    static let devices = MCPToolDefinition(
        name: "devices",
        title: "Simulators and devices",
        summary: "Simulators, and the physical iPhones and iPads AXe can drive.",
        details: "Simulators come from simctl. Physical devices — paired in Xcode, by cable or over the network, with Developer Mode on — come from AXe 2; a tool's `device` takes either, by UDID or name.",
        annotations: .reads,
        run: { _, context in
            .payload(try await ServerOperations.devices(context: context.operation))
        }
    )

    static let sessions = MCPToolDefinition(
        name: "sessions",
        title: "Running SimTool servers",
        summary: "Every running SimTool server — this project's and others' — with its URL, device and process.",
        annotations: .reads,
        run: { _, _ in
            .payload(try ServerOperations.sessions())
        }
    )
}
