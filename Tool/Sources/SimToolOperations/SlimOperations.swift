import Foundation
import SimToolCore

/// `device_slim`: the simulator's background services, off or back on. The
/// logic is `SimulatorSlimming.apply` in Core, which the server's route and
/// `serve --slim` use as well.
public struct DeviceSlimRequest: Equatable, Sendable {
    public var device: String?
    public var slimming: SimulatorSlimRequest

    /// Fails on parts that do not go together: `status` changes nothing, and
    /// `off` brings everything back.
    public init(device: String?, keep: [String] = [], all: Bool = false, off: Bool = false, status: Bool = false) throws {
        self.device = device
        slimming = try SimulatorSlimRequest(keep: keep, all: all, off: off, status: status).validated()
    }
}

public enum SlimOperations {
    /// Slims (or reports) the simulator. A running one that differs is shut
    /// down and booted again — it has to be, for launchd to read the list.
    public static func perform(_ request: DeviceSlimRequest, context: OperationContext) async throws -> SimulatorSlimPayload {
        // Not booted, not leased: only resolved, as the list belongs to the simulator.
        let device = try await SimulatorDeviceClient.resolve(request.device, configuredSimulator: context.project.config?.simulator)
        context.progress("Slimming \(device.name)…")
        return try await SimulatorSlimming.apply(
            request.slimming,
            device: device,
            reboot: true,
            note: context.note,
            afterReboot: { held in if held { LeaseReaper.ensureRunning() } }
        )
    }

    /// What is wrong when a reboot did not read back as written, else nil.
    public static func problem(with payload: SimulatorSlimPayload) -> String? {
        guard payload.verified == false else { return nil }
        return "\(payload.name) does not report \(payload.mismatched?.count ?? 0) of the services as written — its runtime may not read the list"
    }
}
