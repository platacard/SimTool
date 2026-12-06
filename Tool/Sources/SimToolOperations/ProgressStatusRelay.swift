import Foundation

/// Forwards live progress statuses — xcodebuild's — into a progress callback
/// (an MCP `notifications/progress`), prefixed with the stage message. Drops
/// duplicate statuses and rate-limits distinct ones so fast xcodebuild output
/// does not flood the client.
public final class ProgressStatusRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var lastStatus: String?
    private var lastUpdate = Date.distantPast
    private let prefix: String
    private let minimumInterval: TimeInterval
    private let update: @Sendable (String) -> Void

    public init(prefix: String, minimumInterval: TimeInterval = 0.1, update: @escaping @Sendable (String) -> Void) {
        self.prefix = prefix
        self.minimumInterval = minimumInterval
        self.update = update
    }

    public func send(_ status: String) {
        lock.lock()
        let now = Date()
        guard status != lastStatus, now.timeIntervalSince(lastUpdate) >= minimumInterval else {
            lock.unlock()
            return
        }
        lastStatus = status
        lastUpdate = now
        lock.unlock()
        update("\(prefix) · \(status)")
    }
}
