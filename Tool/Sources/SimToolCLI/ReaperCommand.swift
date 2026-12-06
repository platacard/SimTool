import ArgumentParser
import Darwin
import Foundation
import SimToolCore
import SimToolOperations

/// The background lease reaper `LeaseReaper.spawn` starts from the binary
/// itself (`simtool reap --watch`): it shuts down the simulators SimTool holds
/// once nothing has used them for their idle timeout. The argv stays as it was
/// so `SimToolProcesses` classifies it, and so a reaper an older build started
/// is still recognised. Not a command anyone runs: the `reap` tool does the
/// same pass once, on demand.
struct Reaper: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reap",
        abstract: "Run the background simulator reaper (started by SimTool itself).",
        shouldDisplay: false
    )

    @Flag(help: .hidden)
    var watch = false

    func validate() throws {
        guard watch else {
            throw ValidationError("reap only runs as `reap --watch`; use the `reap` tool for one pass.")
        }
    }

    func run() async throws {
        // The reaper logs to stdout, which `LeaseReaper.spawn` points at its log file.
        await LeaseReaper.watch(
            installCleanup: { SignalTrap.shared.installCleanup($0) },
            log: { line in
                let stamp = ISO8601DateFormatter().string(from: Date())
                FileHandle.standardOutput.write(Data("\(stamp) [\(getpid())] \(line)\n".utf8))
            }
        )
    }
}
