import Foundation
import SimToolCore

/// How long SimTool's HID and fold helpers live inside a long-running
/// `simtool mcp`.
///
/// Each command line run started its own helper and took it down with the
/// process. In-process the helpers would stay for as long as the agent's
/// session — holding the touch screen the server's own helper wants, and
/// a process or two each. So a helper lives while a gesture uses it, stays
/// 20 seconds for the next one (starting it costs a compile-and-launch
/// delay), and closes once nobody has come back. A rotation or a fold
/// closes it at once, as the command that did it used to end.
public actor InputHelperLease {
    /// The helpers of this process: the HID helper and the Duo's fold helper.
    public static let shared = InputHelperLease(idleTimeout: 20) {
        await SimulatorDirectInputClient.shared.close()
        await SimulatorFoldClient.shared.close()
    }

    private let idleTimeout: TimeInterval
    private let closeHelpers: @Sendable () async -> Void
    private var users = 0
    /// Which idle countdown is current: a stale one finds it moved on.
    private var generation = 0
    private var countdown: Task<Void, Never>?
    /// The helpers were closed since the last use began: nothing is left to expire.
    private var closedSinceUse = false

    public init(idleTimeout: TimeInterval, closeHelpers: @escaping @Sendable () async -> Void) {
        self.idleTimeout = idleTimeout
        self.closeHelpers = closeHelpers
    }

    /// Runs `body`, which uses the helpers; the idle countdown starts when
    /// the last user is done.
    public func use<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        begin()
        defer { end() }
        return try await body()
    }

    /// Closes the helpers now: after a rotation or a fold, which leave them
    /// aimed at a screen that has turned.
    public func closeNow() async {
        generation += 1
        countdown?.cancel()
        countdown = nil
        closedSinceUse = true
        await closeHelpers()
    }

    private func begin() {
        users += 1
        closedSinceUse = false
        generation += 1
        countdown?.cancel()
        countdown = nil
    }

    private func end() {
        users -= 1
        guard users == 0, !closedSinceUse else { return }
        generation += 1
        let mine = generation
        let timeout = idleTimeout
        countdown = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.expire(mine)
        }
    }

    private func expire(_ expected: Int) async {
        guard expected == generation, users == 0 else { return }
        countdown = nil
        await closeHelpers()
    }
}
