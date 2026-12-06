import Foundation
import SimToolCore

/// True if a process with this PID still exists (EPERM means it exists but is
/// owned by someone else — still alive for our purposes).
public func isProcessAlive(_ pid: Int32) -> Bool {
    SessionInfo.isRunning(pid: pid)
}

/// SIGKILL and crashes skip the signal cleanup. A simulator a dead
/// server held is left to its lease — the reaper shuts it down once it is
/// idle; what remains here is the session files, and the devices a dead
/// server of an older SimTool booted, which name no lease: those go now,
/// unless a live session still uses them.
public func reapDeadSessions() async {
    guard let sessions = try? SessionStore.shared.list() else { return }
    let dead = sessions.filter { !$0.isServing }
    guard !dead.isEmpty else { return }
    let live = sessions.filter(\.isServing)
    let held = Set(SimulatorLeaseStore.shared.list().map(\.udid))
    let toShutDown = SessionReaper.devicesToReap(dead: dead, live: live)
        .filter { !held.contains($0) }
    if !toShutDown.isEmpty {
        let snapshot = await SimulatorProcessSnapshot.take()
        for udid in toShutDown where isBootOf(udid, knownTo: dead.filter { $0.bootedDevices.contains(udid) }, in: snapshot) {
            await SimulatorDeviceClient.shutdown(udid)
        }
    }
    for session in dead {
        SessionStore.shared.remove(session.sessionId)
    }
}

/// Whether the simulator's current boot is one `sessions` could have booted:
/// it started before the newest of them did. A boot after that — a person's
/// Xcode run on a simulator a dead server once booted — is not theirs.
public func isBootOf(_ udid: String, knownTo sessions: [SessionInfo], in snapshot: SimulatorProcessSnapshot) -> Bool {
    guard let newest = sessions.map(\.startedAt).max(),
          let bootPID = snapshot.bootPID(of: udid),
          let bootedAt = SessionInfo.startTime(pid: bootPID) else { return false }
    return bootedAt <= newest.addingTimeInterval(2)
}
