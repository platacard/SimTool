import Foundation
import SimToolCore
import SimToolOperations

/// The diagnostics tools: what is installed, what SimTool runs, and stopping it.
enum DiagnosticsTools {
    static let all: [MCPToolDefinition] = [doctor, ps, kill, reap]

    static let doctor = MCPToolDefinition(
        name: "doctor",
        title: "Check the simulator tooling",
        summary: "Check local simulator tooling: simctl, AXe, the developer frameworks, foldable simulators, paired devices, the project's config files (which were read, their format, what config.local.yml overrides), and the app's network logger.",
        details: "Pass `device` — a paired iPhone or iPad's id or name — to add AXe's own readiness check of that device: whether it is ready to be driven, and what to do if not.",
        annotations: .reads,
        parameters: [
            .string("device", "A physical iPhone or iPad (devices lists them) to run AXe's device readiness check on."),
        ],
        run: { arguments, context in
            let report = try await DiagnosticsOperations.doctor(Self.doctorRequest(from: arguments), context: context.operation)
            return .payload(report)
        }
    )

    static func doctorRequest(from arguments: MCPArguments) -> DoctorRequest {
        DoctorRequest(device: arguments.string("device"))
    }

    static let ps = MCPToolDefinition(
        name: "ps",
        title: "SimTool processes",
        summary: "List every SimTool process on this Mac — servers from any SimTool binary, their helpers, the reaper, tool sessions — and the orphans.",
        details: "A server is listed with what runs for it: its HID and fold helpers, the `simctl spawn` that runs a helper inside the simulator, its log streams. An orphan is a helper whose server or session is gone — nothing will stop it. The kill tool stops one process and what runs for it, or every orphan. The viewer shows the same list: click the server's address in its status bar.",
        annotations: .reads,
        exposure: .extended,
        run: { _, _ in
            .payload(DiagnosticsOperations.ps())
        }
    )

    static let kill = MCPToolDefinition(
        name: "kill",
        title: "Stop SimTool processes",
        summary: "Stop a SimTool session by id, a SimTool process by PID, or the latest session.",
        details: "A PID is any process ps lists, from any SimTool binary, and it stops with what runs for it: a server through its session — SIGTERM, so it shuts its simulator down — and SIGKILL if it will not go; a helper or tool session on SIGTERM, then SIGKILL. A PID that is not SimTool's is refused, and so is this session's own. `orphans` stops every helper whose server or session is gone. Other agents' and other checkouts' servers are SimTool's too: stop only what you started.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: true, openWorld: false),
        exposure: .extended,
        parameters: [
            .string("sessionId", "A PID from ps (digits only), or a session id or a unique prefix of one. Defaults to the latest session when omitted."),
            .flag("orphans", "Stop every orphaned SimTool process: helpers whose server or session is gone."),
        ],
        run: { arguments, _ in
            let request = try Self.killRequest(from: arguments)
            return .payload(try await DiagnosticsOperations.kill(request))
        }
    )

    static func killRequest(from arguments: MCPArguments) throws -> KillRequest {
        try KillRequest(sessionId: arguments.string("sessionId"), orphans: arguments.bool("orphans") ?? false)
    }

    static let reap = MCPToolDefinition(
        name: "reap",
        title: "Shut down idle simulators",
        summary: "Shut down the simulators SimTool holds that nothing has used for their idle timeout.",
        details: "SimTool holds a simulator it booted, and one a SimTool server runs on — whoever booted it. Once nothing has used it for its idle timeout (`idleTimeout:` in .simtool/config.yml, SIMTOOL_IDLE_TIMEOUT or the server's idle-timeout option; 15 minutes by default, off for never) it is shut down: a server shuts its simulator down and stays up to start it again, and a reaper in the background (started by SimTool while it holds anything) shuts down the rest. This tool runs that pass now. A simulator SimTool never booted or served is never touched, nor one an `xcodebuild` is running on.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: true, openWorld: false),
        exposure: .extended,
        parameters: [
            .flag("all", "Shut down every simulator SimTool holds now, idle or not, stopping the SimTool servers on it."),
            .flag("dryRun", "Say what would be shut down, and change nothing."),
        ],
        run: { arguments, _ in
            .payload(await DiagnosticsOperations.reap(Self.reapRequest(from: arguments)))
        }
    )

    static func reapRequest(from arguments: MCPArguments) -> ReapRequest {
        ReapRequest(all: arguments.bool("all") ?? false, dryRun: arguments.bool("dryRun") ?? false)
    }
}
