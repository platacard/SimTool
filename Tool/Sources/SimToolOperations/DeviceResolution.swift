import Foundation
import SimToolCore

/// The simulator a tool acts on — resolved as `resolveConfiguredDevice` does,
/// against the project's config — booted. One that is shut down — SimTool
/// powered it down after it sat idle, or nobody booted it yet — boots first,
/// under SimTool's lease; a lease SimTool already holds on it is renewed.
///
/// A physical iPhone or iPad is taken as it is, by the tools that drive one
/// through AXe (`allowsPhysical`) — once a person has allowed it in an alert
/// on the Mac (`PhysicalDeviceConsent`); every other tool refuses it.
///
/// `consentCommand` is what that alert names; it defaults to the tool that is
/// calling, as `simtool mcp: input_tap`.
public func resolveDeviceToDrive(
    _ value: String?,
    allowsPhysical: Bool = false,
    context: OperationContext,
    consentCommand: String? = nil
) async throws -> SimulatorDevice {
    let config = context.project.config
    let device = try await SimulatorDeviceClient.resolve(value, configuredSimulator: config?.simulator)
    if device.isPhysical {
        guard allowsPhysical else { throw PhysicalDevices.unsupported("This command", device: device.name) }
        try await AxeClient.requireSupported(for: "A physical iPhone or iPad")
        // A person's own device: asked for on the Mac's screen first.
        try await PhysicalDeviceConsent.requireForCommand(device, command: consentCommand ?? "simtool mcp: " + context.caller)
        return device
    }
    guard device.state != "Booted" else {
        if SimulatorLeaseStore.shared.touch(udid: device.udid) != nil { LeaseReaper.ensureRunning() }
        return device
    }
    let idleTimeout = try SimulatorHold.idleTimeout(flag: nil, config: config)
    context.note(SimulatorHold.bootNote(device, idleTimeout: idleTimeout))
    return try await SimulatorHold.boot(device, idleTimeout: idleTimeout)
}
