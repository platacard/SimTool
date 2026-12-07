import Foundation
import NIOCore

/// Bytes through a tunnel, each way; says them once, when it closes.
final class TunnelCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytesUp = 0
    private var bytesDown = 0
    private var reported = false
    private let closed: (_ up: Int, _ down: Int) -> Void

    init(closed: @escaping (_ up: Int, _ down: Int) -> Void) {
        self.closed = closed
    }

    func up(_ count: Int) { lock.withLock { bytesUp += count } }
    func down(_ count: Int) { lock.withLock { bytesDown += count } }

    func close() {
        let totals: (Int, Int)? = lock.withLock {
            guard !reported else { return nil }
            reported = true
            return (bytesUp, bytesDown)
        }
        if let totals { closed(totals.0, totals.1) }
    }
}

/// One side of a tunnel: what one channel reads, the other writes, as fast
/// as the other can take it (reads wait while it cannot); an end of input
/// on one side ends output on the other, a close closes both.
final class GlueHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private var partner: GlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false
    private let counter: TunnelCounter
    /// The side of the app: what it reads goes up.
    private let isClient: Bool

    private init(counter: TunnelCounter, isClient: Bool) {
        self.counter = counter
        self.isClient = isClient
    }

    static func matchedPair(counter: TunnelCounter) -> (client: GlueHandler, upstream: GlueHandler) {
        let client = GlueHandler(counter: counter, isClient: true)
        let upstream = GlueHandler(counter: counter, isClient: false)
        client.partner = upstream
        upstream.partner = client
        return (client, upstream)
    }

    private func partnerWrite(_ buffer: ByteBuffer) { context?.write(wrapOutboundOut(buffer), promise: nil) }
    private func partnerFlush() { context?.flush() }
    private func partnerWriteEOF() { context?.close(mode: .output, promise: nil) }
    private func partnerCloseFull() { context?.close(promise: nil) }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }

    private var partnerWritable: Bool { context?.channel.isWritable ?? false }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        if isClient { counter.up(buffer.readableBytes) } else { counter.down(buffer.readableBytes) }
        partner?.partnerWrite(buffer)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.partnerFlush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        counter.close()
        partner?.partnerCloseFull()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event {
            partner?.partnerWriteEOF()
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        partner?.partnerCloseFull()
        context.close(promise: nil)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable { partner?.partnerBecameWritable() }
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.partnerWritable {
            context.read()
        } else {
            pendingRead = true
        }
    }
}
