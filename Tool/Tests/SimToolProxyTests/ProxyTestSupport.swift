import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import NIOSSL
import NIOTLS
import SimToolCore
import SimToolNetworkLogger
@testable import SimToolProxy
import XCTest

/// A host name the tests' backend answers as, reached on loopback.
let testHost = "api.example.test"
/// A WebP by its header, 40 KB: more than a body preview holds.
let testPicture: [UInt8] = Array("RIFF".utf8) + [0x40, 0x9C, 0, 0] + Array("WEBPVP8 ".utf8) + [UInt8](repeating: 7, count: 40_000)

/// Waits for a future, failing after `seconds`.
func waitFor<T>(_ future: EventLoopFuture<T>, seconds: Int64 = 15) throws -> T {
    let promise = future.eventLoop.makePromise(of: T.self)
    future.cascade(to: promise)
    let timer = future.eventLoop.scheduleTask(in: .seconds(seconds)) { promise.fail(TestTimeout()) }
    defer { timer.cancel() }
    return try promise.futureResult.wait()
}

struct TestTimeout: Error {}

/// Certificates for a test: an authority for the backend (its own, as a
/// public CA would be), the backend's certificate, and SimTool's
/// interception authority — each in a temporary home.
struct TestCertificates {
    let backendAuthority: InterceptionAuthority
    let backendChain: [NIOSSLCertificate]
    let backendKey: NIOSSLPrivateKey
    let interception: InterceptionAuthority
    let root: URL

    static func make(hosts: [String] = [testHost]) async throws -> TestCertificates {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-proxy-tests-\(UUID().uuidString)", isDirectory: true)
        let backendAuthority = try await InterceptionAuthority.loadOrCreate(patterns: hosts, label: "test backend", home: root.appendingPathComponent("backend"))
        let files = try await backendAuthority.leaf(for: hosts[0])
        let interception = try await InterceptionAuthority.loadOrCreate(patterns: hosts, label: "test", home: root.appendingPathComponent("interception"))
        return TestCertificates(
            backendAuthority: backendAuthority,
            backendChain: try NIOSSLCertificate.fromPEMFile(files.certificate.path),
            backendKey: try NIOSSLPrivateKey(file: files.key.path, format: .pem),
            interception: interception,
            root: root
        )
    }

    func backendRoot() throws -> NIOSSLCertificate {
        try NIOSSLCertificate.fromPEMFile(backendAuthority.certificateURL.path)[0]
    }

    func interceptionRoot() throws -> NIOSSLCertificate {
        try NIOSSLCertificate.fromPEMFile(interception.certificateURL.path)[0]
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// Collects what the proxy delivers.
final class RecordSink: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [ProxyRecord] = []

    func append(_ batch: [ProxyRecord]) { lock.withLock { records.append(contentsOf: batch) } }
    var all: [ProxyRecord] { lock.withLock { records } }
    var events: [NetworkLoggerEvent] { all.map(\.event) }

    /// Waits until `predicate` holds over the events, or `seconds` pass.
    func wait(seconds: Double = 10, until predicate: ([NetworkLoggerEvent]) -> Bool) -> [NetworkLoggerEvent] {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let current = events
            if predicate(current) { return current }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return events
    }
}

// MARK: - The backend

/// A gRPC and HTTP backend over HTTP/2 with TLS:
/// - `/test.Echo/Unary` answers the request's message back;
/// - `/test.Echo/ServerStream` answers it back three times, then OK;
/// - `/test.Echo/Fail` answers NOT_FOUND with a message;
/// - anything else answers JSON with the path.
final class TestBackend {
    let group: MultiThreadedEventLoopGroup
    let channel: Channel
    var port: Int { channel.localAddress?.port ?? 0 }

    init(certificates: TestCertificates, protocols: [String] = ["h2"]) throws {
        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        var tls = TLSConfiguration.makeServerConfiguration(certificateChain: certificates.backendChain.map { .certificate($0) }, privateKey: .privateKey(certificates.backendKey))
        tls.applicationProtocols = protocols
        let context = try NIOSSLContext(configuration: tls)
        channel = try ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
                    _ = try channel.pipeline.syncOperations.configureHTTP2Pipeline(mode: .server, connectionConfiguration: .init(), streamConfiguration: .init(), streamDelegate: nil, position: .last) { stream in
                        stream.eventLoop.makeCompletedFuture { try stream.pipeline.syncOperations.addHandler(BackendStreamHandler()) }
                    }
                }
            }
            .bind(host: "127.0.0.1", port: 0).wait()
    }

    func stop() {
        try? channel.close().wait()
        try? group.syncShutdownGracefully()
    }
}

/// How many requests the tests' backend was asked, and the headers of the
/// latest one to each path, as they reached it.
final class BackendCounter: @unchecked Sendable {
    static let shared = BackendCounter()
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var headers: [String: HPACKHeaders] = [:]
    func hit(_ path: String, headers: HPACKHeaders = [:]) {
        lock.withLock {
            counts[path, default: 0] += 1
            self.headers[path] = headers
        }
    }
    func count(_ path: String) -> Int { lock.withLock { counts[path] ?? 0 } }
    func headers(_ path: String) -> HPACKHeaders? { lock.withLock { headers[path] } }
    func reset() { lock.withLock { counts.removeAll(); headers.removeAll() } }
}

final class BackendStreamHandler: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame.FramePayload
    typealias OutboundOut = HTTP2Frame.FramePayload

    private var headers: HPACKHeaders?
    private var body: [UInt8] = []

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case let .headers(frame):
            headers = frame.headers
            if frame.endStream { respond(context) }
        case let .data(frame):
            if case let .byteBuffer(buffer) = frame.data { body.append(contentsOf: buffer.readableBytesView) }
            if frame.endStream { respond(context) }
        default:
            break
        }
    }

    private func respond(_ context: ChannelHandlerContext) {
        let path = headers?.first(name: ":path") ?? "/"
        BackendCounter.shared.hit(path, headers: headers ?? [:])
        let grpc = (headers?.first(name: "content-type") ?? "").hasPrefix("application/grpc")
        func send(_ payload: HTTP2Frame.FramePayload) { context.writeAndFlush(wrapOutboundOut(payload), promise: nil) }
        func data(_ bytes: [UInt8], end: Bool = false) -> HTTP2Frame.FramePayload {
            var buffer = context.channel.allocator.buffer(capacity: bytes.count)
            buffer.writeBytes(bytes)
            return .data(.init(data: .byteBuffer(buffer), endStream: end))
        }
        if grpc {
            let message = body.count >= 5 ? Array(body[5...]) : []
            send(.headers(.init(headers: [":status": "200", "content-type": "application/grpc"])))
            switch path {
            case "/test.Echo/ServerStream":
                for _ in 0..<3 { send(data(GRPCMessage(compressed: false, payload: message).framed)) }
                send(.headers(.init(headers: ["grpc-status": "0"], endStream: true)))
            case "/test.Echo/Fail":
                send(.headers(.init(headers: ["grpc-status": "5", "grpc-message": "no%20such%20thing"], endStream: true)))
            case "/simtool.test.v1.Auth/Chat":
                // A slow stream: its first message in two halves 400 ms apart,
                // a second one 400 ms later, then OK.
                let first = GRPCMessage(compressed: false, payload: [0x0A, 0x05] + Array("first".utf8)).framed
                let second = GRPCMessage(compressed: false, payload: [0x0A, 0x06] + Array("second".utf8)).framed
                let half = first.count / 2
                send(data(Array(first[..<half])))
                context.eventLoop.scheduleTask(in: .milliseconds(400)) {
                    send(data(Array(first[half...])))
                    context.eventLoop.scheduleTask(in: .milliseconds(400)) {
                        send(data(second))
                        send(.headers(.init(headers: ["grpc-status": "0"], endStream: true)))
                    }
                }
            case "/simtool.test.v1.Auth/Lookup", "/simtool.test.v1.Auth/SignIn", "/simtool.test.v1.Auth/Watch":
                let profile = Array(Data(base64Encoded: Fixtures.sensitiveProfileBase64) ?? Data())
                send(data(GRPCMessage(compressed: false, payload: profile).framed))
                send(.headers(.init(headers: ["grpc-status": "0"], endStream: true)))
            default:
                send(data(GRPCMessage(compressed: false, payload: message).framed))
                send(.headers(.init(headers: ["grpc-status": "0", "x-trailer": "yes"], endStream: true)))
            }
        } else if path.hasPrefix("/static/") {
            // A picture as static files come: binary/octet-stream, larger than a preview.
            send(.headers(.init(headers: [":status": "200", "content-type": "binary/octet-stream", "content-length": String(testPicture.count)])))
            send(data(testPicture, end: true))
        } else {
            let json = Array("{\"path\":\"\(path)\",\"token\":\"secret-value\"}".utf8)
            send(.headers(.init(headers: [":status": "200", "content-type": "application/json", "content-length": String(json.count)])))
            send(data(json, end: true))
        }
    }
}

// MARK: - The app

/// An app's connection through the proxy: CONNECT with the token, then TLS
/// and HTTP/2 to the host through it.
final class TestClient {
    let group: MultiThreadedEventLoopGroup
    var channel: Channel?
    var multiplexer: NIOHTTP2Handler.StreamMultiplexer?

    init() {
        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    deinit {
        try? group.syncShutdownGracefully()
    }

    /// CONNECT, and the proxy's status line.
    func connect(proxyPort: UInt16, target: String, user: String = "l-test", token: String) throws -> (channel: Channel, status: String) {
        let answered = group.next().makePromise(of: String.self)
        let channel = try ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ConnectResponseReader(promise: answered))
                }
            }
            .connect(host: "127.0.0.1", port: Int(proxyPort)).wait()
        let credentials = Data("\(user):\(token)".utf8).base64EncodedString()
        var head = channel.allocator.buffer(capacity: 128)
        head.writeString("CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: Basic \(credentials)\r\n\r\n")
        try channel.writeAndFlush(head).wait()
        self.channel = channel
        return (channel, try waitFor(answered.futureResult))
    }

    /// TLS and HTTP/2 over a connected tunnel, trusting `roots` only.
    func startHTTP2(on channel: Channel, roots: [NIOSSLCertificate], serverName: String = testHost) throws -> EventLoopFuture<String?> {
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.trustRoots = .certificates(roots)
        tls.applicationProtocols = ["h2"]
        let context = try NIOSSLContext(configuration: tls)
        let handshake = channel.eventLoop.makePromise(of: String?.self)
        let multiplexer = try channel.eventLoop.submit {
            try channel.pipeline.syncOperations.addHandler(try NIOSSLClientHandler(context: context, serverHostname: serverName))
            try channel.pipeline.syncOperations.addHandler(TLSHandshakeWatcher { result in handshake.completeWith(result) })
            return try channel.pipeline.syncOperations.configureHTTP2Pipeline(mode: .client, connectionConfiguration: .init(), streamConfiguration: .init(), streamDelegate: nil, position: .last) { $0.close() }
        }.wait()
        self.multiplexer = multiplexer
        return handshake.futureResult
    }

    /// One request; the frames that came back, to the end of the stream.
    func request(_ headers: HPACKHeaders, body: [UInt8]?) throws -> [HTTP2Frame.FramePayload] {
        guard let multiplexer, let channel else { throw TestTimeout() }
        let done = channel.eventLoop.makePromise(of: [HTTP2Frame.FramePayload].self)
        let stream = try channel.eventLoop.flatSubmit { () -> EventLoopFuture<Channel> in
            let created = channel.eventLoop.makePromise(of: Channel.self)
            multiplexer.createStreamChannel(promise: created) { stream in
                stream.eventLoop.makeCompletedFuture { try stream.pipeline.syncOperations.addHandler(ResponseCollector(done: done)) }
            }
            created.futureResult.whenFailure { done.fail($0) }
            return created.futureResult
        }.wait()
        stream.write(HTTP2Frame.FramePayload.headers(.init(headers: headers, endStream: body == nil)), promise: nil)
        if let body {
            var buffer = stream.allocator.buffer(capacity: body.count)
            buffer.writeBytes(body)
            stream.write(HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(buffer), endStream: true)), promise: nil)
        }
        stream.flush()
        return try waitFor(done.futureResult)
    }

    func close() {
        try? channel?.close().wait()
    }
}

final class ConnectResponseReader: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    private var bytes: [UInt8] = []
    private var promise: EventLoopPromise<String>?

    init(promise: EventLoopPromise<String>) { self.promise = promise }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        bytes.append(contentsOf: unwrapInboundIn(data).readableBytesView)
        guard let end = ProxyFrontHandler.headEnd(bytes) else { return }
        let head = String(decoding: bytes[..<end], as: UTF8.self)
        let line = head.components(separatedBy: "\r\n").first ?? head
        promise?.succeed(line)
        promise = nil
        context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        promise?.fail(TestTimeout())
        promise = nil
    }

    func channelInactive(context: ChannelHandlerContext) {
        promise?.fail(TestTimeout())
        promise = nil
        context.fireChannelInactive()
    }
}

final class ResponseCollector: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame.FramePayload
    private var frames: [HTTP2Frame.FramePayload] = []
    private var done: EventLoopPromise<[HTTP2Frame.FramePayload]>?

    init(done: EventLoopPromise<[HTTP2Frame.FramePayload]>) { self.done = done }

    private func finish() {
        done?.succeed(frames)
        done = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        frames.append(frame)
        switch frame {
        case let .headers(headers) where headers.endStream: finish()
        case let .data(data) where data.endStream: finish()
        case .rstStream: finish()
        default: break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        finish()
    }
}

extension Array where Element == HTTP2Frame.FramePayload {
    var dataBytes: [UInt8] {
        var bytes: [UInt8] = []
        for frame in self {
            if case let .data(data) = frame, case let .byteBuffer(buffer) = data.data { bytes.append(contentsOf: buffer.readableBytesView) }
        }
        return bytes
    }

    func header(_ name: String) -> String? {
        for frame in self {
            if case let .headers(headers) = frame, let value = headers.headers.first(name: name) { return value }
        }
        return nil
    }
}

func grpcRequest(_ path: String) -> HPACKHeaders {
    [":method": "POST", ":scheme": "https", ":path": path, ":authority": testHost, "content-type": "application/grpc", "te": "trailers", "authorization": "Bearer abc"]
}
