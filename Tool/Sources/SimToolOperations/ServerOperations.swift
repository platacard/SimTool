import Foundation
import SimToolCore

/// What `server_start` answers: whether this call started the server, and
/// its session.
public struct ServerStartResult: Encodable, Sendable {
    public var started: Bool
    public var session: SessionInfo
    public var notes: [String]

    enum CodingKeys: String, CodingKey { case started, session }
}

/// Starting and stopping the project's own SimTool server — the viewer, the
/// mocks, the app's network and state loggers, log capture.
public enum ServerOperations {
    /// The project's server: the one already running, else a new one, detached
    /// so it outlives the session.
    ///
    /// A new server takes the first free port from the configured one — never
    /// a port somebody is on, which may be another project's server — and says
    /// so when that is not the configured one. Its URL, not the config's, is
    /// what the app's loggers must be armed with.
    /// `noIntercept` starts it without SimTool's proxy decrypting the hosts
    /// `network.intercept` names.
    public static func start(app: String?, asleep: Bool, noIntercept: Bool = false, context: OperationContext) async throws -> ServerStartResult {
        let project = context.project
        if let server = project.server {
            var notes = ["This project's server is already running."]
            if noIntercept, let url = URL(string: server.api), await ProxyOperations.status(server: url) != nil {
                notes.append("Its proxy decrypts the hosts network.intercept names: `noIntercept` applies to a server this call starts — server_stop first, then server_start with noIntercept.")
            }
            return ServerStartResult(started: false, session: server, notes: notes)
        }
        let parameters = ServeParameters.resolve(device: nil, host: nil, port: nil, config: project.config)
        var notes: [String] = []
        if let note = ProjectServers.foreignServerNote(foreignServer(project: project)) { notes.append(note) }
        context.progress("Starting this project's SimTool server…")
        let (session, startedNote) = try await ServerAutostart.start(
            parameters: parameters,
            config: project.explicitConfigPath ?? project.config?.sourcePath,
            app: app.flatMap { $0.isEmpty ? nil : $0 },
            asleep: asleep,
            noIntercept: noIntercept,
            executable: context.executable
        )
        notes.append(startedNote)
        if let port = URL(string: session.url)?.port, port != Int(parameters.port) {
            notes.append("Port \(parameters.port) was taken, so the server is on \(port): arm the app's loggers with \(session.url).")
        }
        return ServerStartResult(started: true, session: session, notes: notes)
    }

    /// Stops the project's server; it shuts its simulator down unless
    /// another server or a build is on it.
    public static func stop(context: OperationContext) async throws -> String {
        guard let server = context.project.server else {
            throw SimToolError("No SimTool server is running for this project.")
        }
        await SessionControl.stop(server)
        return server.sessionId
    }

    /// Simulators, and the physical iPhones and iPads AXe can drive. A failed
    /// physical listing is a note, not a failure: the simulators still answer.
    public static func devices(context: OperationContext) async throws -> DeviceListPayload {
        let simulators = try await SimulatorDeviceClient.listDevices()
        var physical: [SimulatorDevice] = []
        do {
            physical = try await PhysicalDevices.listDevices()
        } catch {
            context.note("Physical devices are not listed: \(error.localizedDescription)")
        }
        return DeviceListPayload(
            devices: simulators + physical,
            selected: simulators.first(where: { $0.state == "Booted" })?.udid
        )
    }

    /// Every running SimTool server.
    public static func sessions() throws -> SessionListPayload {
        SessionListPayload(sessions: try SessionStore.shared.list())
    }

    private static func foreignServer(project: ProjectContext) -> SessionInfo? {
        let sessions = (try? SessionStore.shared.list()) ?? []
        return ProjectServers.foreignRunningSession(from: sessions, projectRoot: project.config?.projectRoot)
    }
}
