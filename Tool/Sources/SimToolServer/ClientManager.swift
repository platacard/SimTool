import Foundation
import SimToolStream

/// One encoded frame on its way to the viewers: the envelopes to write, and
/// what kind of frame they carry — which decides whether a client that is
/// behind may skip it.
struct StreamFrame: Sendable {
    enum Kind: Sendable {
        /// The decoder's configuration: never skipped.
        case description
        /// Decodes on its own: what a client that skipped frames waits for.
        case keyframe
        /// Decodes only after every frame before it.
        case delta
    }

    var kind: Kind
    var envelope: Data
}

/// The viewers' video connections. Every client writes on its own queue, so
/// one that reads slowly — a browser tab the system throttles or froze, a
/// laptop on a poor link — costs only itself: frames it has no room for are
/// skipped until the next keyframe, which it asks for once it caught up,
/// and the others stream on at full rate.
///
/// A paced client (`PacedStream`) has an encoder of its own, paced to what
/// its viewer says it received: the shared frames are not for it, and the
/// keyframe it asks for is its own encoder's.
final class ClientManager: @unchecked Sendable {
    private let queue = DispatchQueue(label: "simtool.clients")
    private let stateLock = NSLock()

    private var cachedDescription: Data?
    private var avccClients: [ObjectIdentifier: StreamClient] = [:]
    /// The clients counted as connected, kept apart from `avccClients`
    /// (filled on `queue`) so the capture path reads them without waiting.
    /// By membership, not by counters: a client removed after `closeAll`
    /// cannot uncount one that connected since.
    private var countedClients: Set<ObjectIdentifier> = []
    private var countedShared: Set<ObjectIdentifier> = []
    private var nextID = 0

    var onAvccClientConnect: (() -> Void)?
    /// A client that skipped frames caught up and needs a keyframe to decode again.
    var onClientNeedsKeyframe: (() -> Void)?
    /// A client (its id) fell behind and skipped a frame.
    var onSkip: ((Int) -> Void)?
    /// A client stopped reading for `StreamClient.stallLimit` and was let go.
    var onStall: ((Int) -> Void)?

    func addAvccClient(paced: Bool = false) -> StreamClient {
        let client = StreamClient(id: nextClientID(), paced: paced)
        if !paced { client.onNeedsKeyframe = { [weak self] in self?.onClientNeedsKeyframe?() } }
        let id = client.id
        client.onSkip = { [weak self] in self?.onSkip?(id) }
        client.onStall = { [weak self] id in self?.onStall?(id) }
        let key = ObjectIdentifier(client)
        stateLock.withLock {
            countedClients.insert(key)
            if !paced { countedShared.insert(key) }
        }
        queue.async { self.avccClients[key] = client }
        return client
    }

    func removeAvccClient(_ client: StreamClient) {
        let key = ObjectIdentifier(client)
        stateLock.withLock {
            countedClients.remove(key)
            countedShared.remove(key)
        }
        queue.async { self.avccClients.removeValue(forKey: key) }
    }

    func hasAvccClients() -> Bool {
        stateLock.withLock { !countedClients.isEmpty }
    }

    /// Clients the shared encoder streams to: those that are not paced.
    func hasSharedClients() -> Bool {
        stateLock.withLock { !countedShared.isEmpty }
    }

    func clientCounts() -> StreamClientCounts {
        queue.sync {
            StreamClientCounts(avcc: avccClients.count)
        }
    }

    func sendInitialAvcc(to client: StreamClient) {
        // A paced client's description comes from its own encoder.
        guard !client.paced else { return }
        queue.async {
            if let description = self.cachedDescription { client.send(StreamFrame(kind: .description, envelope: description)) }
        }
        onAvccClientConnect?()
    }

    /// Queues the frame for every client; `onSent` gets how many took it.
    /// Never waits for a client to write.
    func broadcastAvcc(_ frame: StreamFrame, onSent: ((Int) -> Void)? = nil) {
        queue.async {
            if frame.kind == .description { self.cachedDescription = frame.envelope }
            var sent = 0
            for client in self.avccClients.values where !client.paced && client.send(frame) == .queued {
                sent += 1
            }
            onSent?(sent)
        }
    }

    func closeAll() {
        queue.sync {
            for client in avccClients.values { client.close() }
            avccClients.removeAll()
        }
        stateLock.withLock {
            countedClients.removeAll()
            countedShared.removeAll()
        }
    }

    private func nextClientID() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        let id = nextID
        nextID += 1
        return id
    }
}

final class StreamClient: @unchecked Sendable {
    /// Frames queued and not yet written that a client may hold: beyond it,
    /// frames are skipped — a screen a quarter of a second old is better
    /// than a growing backlog of stale ones.
    static let backlogLimit = 3
    /// A write blocked this long is a client that stopped reading: the
    /// connection is let go, and the page reconnects once it reads again.
    static let stallLimit: TimeInterval = 10

    enum Outcome: Equatable { case queued, skipped, closed }

    let id: Int
    /// Fed by its own encoder (`PacedStream`), not the shared one.
    let paced: Bool
    var onNeedsKeyframe: (() -> Void)?
    var onSkip: (() -> Void)?
    var onStall: ((Int) -> Void)?
    private let lock = NSLock()
    private let writes: DispatchQueue
    private var writer: ((Data) -> Bool)?
    private var onClose: (() -> Void)?
    private var closed = false
    private var queued = 0
    /// When the write in progress began; nil between writes.
    private var writingSince: Date?
    /// When the last write ended: the connection's start, before any.
    private var lastWriteAt = Date()
    /// Nothing decodes until a keyframe: at the start, and after a skip.
    private var needsKeyframe = true
    /// A keyframe was asked for since this client last needed one. A new
    /// client's comes with its connection (`onAvccClientConnect`).
    private var askedForKeyframe = true

    init(id: Int, paced: Bool = false) {
        self.id = id
        self.paced = paced
        writes = DispatchQueue(label: "simtool.client.\(id)")
    }

    /// `onClose` ends the response: the server closed the client — it
    /// stops, or its simulator went off.
    func setWriter(_ writer: @escaping (Data) -> Bool, onClose: @escaping () -> Void = {}) {
        let closeNow = lock.withLock {
            self.writer = writer
            self.onClose = onClose
            return closed
        }
        if closeNow { close() }
    }

    /// Queues the frame, or skips it while the client is behind.
    @discardableResult
    func send(_ frame: StreamFrame, now: Date = Date()) -> Outcome {
        lock.lock()
        guard !closed, writer != nil else { lock.unlock(); return .closed }
        if let since = writingSince, now.timeIntervalSince(since) > Self.stallLimit {
            lock.unlock()
            onStall?(id)
            close()
            return .closed
        }
        let behind = queued >= Self.backlogLimit
        let skip: Bool
        switch frame.kind {
        case .description:
            skip = false
        case .keyframe:
            skip = behind
            if !behind {
                needsKeyframe = false
                askedForKeyframe = false
            }
        case .delta:
            skip = behind || needsKeyframe
        }
        if skip {
            needsKeyframe = true
            // The keyframe it waited for went by: it asks again once caught up.
            if frame.kind == .keyframe { askedForKeyframe = false }
            // Caught up already (only deltas it cannot decode came): ask now.
            let ask = queued == 0 && !askedForKeyframe
            if ask { askedForKeyframe = true }
            lock.unlock()
            if behind { onSkip?() }
            if ask { onNeedsKeyframe?() }
            return .skipped
        }
        queued += 1
        lock.unlock()
        writes.async { self.write(frame.envelope) }
        return .queued
    }

    /// Four zero bytes: a record of no length, which a viewer skips.
    static let probe = Data(count: 4)

    /// Asks the connection whether it is still there, when nothing went to
    /// it for `quiet` seconds: a screen that gives no picture — a device out
    /// of reach, a stream that has not started — writes nothing, and a
    /// client that left is only found by writing to it. Without this each
    /// one that left kept its thread of the server for good.
    func probeIfQuiet(for quiet: TimeInterval = 2, now: Date = Date()) {
        let due = lock.withLock { () -> Bool in
            guard !closed, writer != nil, queued == 0, now.timeIntervalSince(lastWriteAt) >= quiet else { return false }
            queued += 1
            return true
        }
        if due { writes.async { self.write(Self.probe) } }
    }

    private func write(_ data: Data) {
        lock.lock()
        guard !closed, let writer else {
            queued = max(0, queued - 1)
            lock.unlock()
            return
        }
        writingSince = Date()
        lock.unlock()
        let written = writer(data)
        lock.lock()
        writingSince = nil
        lastWriteAt = Date()
        queued = max(0, queued - 1)
        if !written { closed = true }
        let ask = written && queued == 0 && needsKeyframe && !askedForKeyframe
        if ask { askedForKeyframe = true }
        lock.unlock()
        if ask { onNeedsKeyframe?() }
    }

    func close() {
        let ended = lock.withLock {
            closed = true
            writer = nil
            defer { onClose = nil }
            return onClose
        }
        ended?()
    }
}
