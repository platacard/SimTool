import ArgumentParser
import Foundation
import SimToolClient
import SimToolCore
import SimToolProxy
import SimToolServer

/// `simtool proxy`: SimTool's proxy for the apps it launches — what it
/// decrypts (`network.intercept`), the hosts it saw, its interception
/// authority.
struct ProxyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "proxy",
        abstract: "SimTool's proxy: what it decrypts for the apps the server launches, and its interception authority.",
        subcommands: [Status.self, Authority.self, Reset.self, Protobuf.self],
        defaultSubcommand: Status.self
    )

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "status", abstract: "What the running server's proxy decrypts, the hosts it saw and what went wrong.")
        @OptionGroup var server: Mock.ServerOptions
        @OptionGroup var common: CommonJSON

        func run() async throws {
            let status = try await SimToolClient(baseURL: try server.baseURL()).proxyStatus(as: ProxyStatusPayload.self)
            if common.json { return try printJSON(status) }
            var lines: [String] = []
            if !status.active {
                lines.append("No proxy: the server decrypts nothing and tunnels for no device.")
            } else if status.intercepting {
                lines.append("Decrypting \(status.intercept.joined(separator: ", ")) on 127.0.0.1:\(status.port.map(String.init) ?? "?")")
                if let authority = status.authority {
                    lines.append("Interception authority: \(authority.certificate)")
                    if let fingerprint = authority.fingerprint { lines.append("  SHA-256 \(fingerprint)") }
                }
            } else {
                lines.append("A tunnel only, on 127.0.0.1:\(status.port.map(String.init) ?? "?"): nothing is decrypted (no network.intercept, or --no-intercept).")
            }
            for host in status.hosts {
                lines.append("  \(host.host)  \(host.mode.rawValue)  \(host.connections) connection\(host.connections == 1 ? "" : "s")\(host.reason.map { " — " + $0 } ?? "")")
            }
            if let schemas = status.schemas {
                lines.append("Protobuf schemas: \(schemas.state)\(schemas.key.map { " (\($0))" } ?? "")\(schemas.state == "ready" || schemas.state == "stale" ? ", \(schemas.messages) messages, \(schemas.methods) methods" : "")\(schemas.reason.map { " — " + $0 } ?? "")")
            }
            for warning in status.warnings { lines.append("! " + warning) }
            print(lines.joined(separator: "\n"))
        }
    }

    struct Authority: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "ca",
            abstract: "SimTool's interception authority on this Mac: where it is, its fingerprint and the hosts it may vouch for. A device trusts it once; it is not the network door's authority."
        )
        @Flag(help: "Remove every interception authority but the one in use (a list of hosts that grew past it made a new one).") var prune = false
        @OptionGroup var common: CommonJSON

        struct Payload: Encodable {
            var certificate: String
            var fingerprint: String?
            var constraints: [String]
            var current: Bool
        }

        func run() async throws {
            if prune {
                let removed = InterceptionAuthority.prune()
                print(removed.isEmpty ? "Nothing to remove." : "Removed \(removed.count) authorit\(removed.count == 1 ? "y" : "ies"): " + removed.map { $0.constraints.joined(separator: " ") }.joined(separator: "; "))
                return
            }
            let all = InterceptionAuthority.all()
            let current = InterceptionAuthority.current()
            let payload = all.map { Payload(certificate: $0.certificateURL.path, fingerprint: $0.fingerprint(), constraints: $0.constraints, current: $0 == current) }
            if common.json { return try printJSON(payload) }
            guard !payload.isEmpty else {
                print("No interception authority yet: serve makes one for the hosts network.intercept names.")
                return
            }
            for entry in payload {
                print("\(entry.current ? "In use" : "Earlier"): \(entry.certificate)")
                print("  may vouch for \(entry.constraints.joined(separator: ", "))")
                if let fingerprint = entry.fingerprint { print("  SHA-256 \(fingerprint)") }
            }
        }
    }

    struct Reset: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "reset", abstract: "Decrypt a host again that the proxy gave up on (the app refused its certificate); without a host, every one.")
        @Argument(help: "The host, as `simtool proxy` lists it.") var host: String?
        @OptionGroup var server: Mock.ServerOptions

        func run() async throws {
            let reset = try await SimToolClient(baseURL: try server.baseURL()).resetProxy(host: host)
            print(reset.isEmpty ? "No host was given up on." : "Decrypting again: " + reset.joined(separator: ", "))
        }
    }

    struct Protobuf: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "protobuf",
            abstract: "The project's protobuf schemas (network.protobuf) the proxy reads messages with.",
            subcommands: [Refresh.self]
        )

        struct Refresh: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "refresh", abstract: "Build the schemas again with the project's command, whatever their cache key says.")
            @OptionGroup var server: Mock.ServerOptions
            @OptionGroup var common: CommonJSON

            func run() async throws {
                let status = try await SimToolClient(baseURL: try server.baseURL()).refreshProxySchemas(as: SchemaStore.Status.self)
                if common.json { return try printJSON(status) }
                print("Protobuf schemas: \(status.state)\(status.key.map { " (\($0))" } ?? ""), \(status.messages) messages, \(status.methods) methods\(status.reason.map { " — " + $0 } ?? "")")
                for warning in status.warnings { print("! " + warning) }
            }
        }
    }
}

// MARK: - Live gRPC streams (`simtool network streams|inject|end|reset`)

struct NetworkStreams: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "streams", abstract: "The gRPC streams and WebSockets open through SimTool's proxy: their sessions, paths and hosts.")
    @OptionGroup var server: Mock.ServerOptions
    @OptionGroup var common: CommonJSON

    func run() async throws {
        let streams = try await SimToolClient(baseURL: try server.baseURL()).openStreams()
        if common.json { return try printJSON(streams) }
        if streams.isEmpty { return print("No gRPC stream is open through SimTool's proxy.") }
        for stream in streams {
            print("\(stream["session"] ?? "?")  \(stream["kind"] ?? "grpc")  \(stream["path"] ?? "")  \(stream["host"] ?? "")\(stream["subprotocol"].map { "  [\($0)]" } ?? "")\(stream["mockRuleId"].map { "  (mock \($0))" } ?? "")  since \(stream["since"] ?? "")")
        }
    }
}

struct NetworkInject: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "inject",
        abstract: "Put a message into a live gRPC stream, on the app's side, between the backend's messages."
    )
    @Option(help: "The stream's session, as `simtool network streams` and the Network tab show it.") var session: String
    @Option(help: "The message as JSON, written through the method's response type.") var message: String?
    @Option(name: .customLong("body-base64"), help: "The message as bytes, base64 — no schemas needed.") var bodyBase64: String?
    @OptionGroup var server: Mock.ServerOptions

    func run() async throws {
        guard (message == nil) != (bodyBase64 == nil) else { throw SimToolError("Give the message as --message (JSON) or --body-base64.") }
        try await SimToolClient(baseURL: try server.baseURL()).injectIntoStream(session: session, json: message, bodyBase64: bodyBase64)
        print("Injected into \(session).")
    }
}

struct NetworkEnd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "end", abstract: "End a live gRPC stream with a status, as its backend would; the backend's side is cancelled.")
    @Option(help: "The stream's session.") var session: String
    @Option(help: "A gRPC status name or number (ok by default).") var status: String?
    @Option(help: "Its message.") var message: String?
    @Option(name: .customLong("trailer"), help: "A trailer, key=value (repeatable).") var trailer: [String] = []
    @OptionGroup var server: Mock.ServerOptions

    func run() async throws {
        var trailers: [String: String] = [:]
        for pair in trailer {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw SimToolError("Invalid --trailer '\(pair)'; expected key=value.") }
            trailers[parts[0]] = parts[1]
        }
        try await SimToolClient(baseURL: try server.baseURL()).endStream(session: session, status: status, message: message, trailers: trailers)
        print("Ended \(session).")
    }
}

struct NetworkReset: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reset", abstract: "Cut a live gRPC stream off, as a failing network would.")
    @Option(help: "The stream's session.") var session: String
    @OptionGroup var server: Mock.ServerOptions

    func run() async throws {
        try await SimToolClient(baseURL: try server.baseURL()).resetStream(session: session)
        print("Cut \(session) off.")
    }
}

// MARK: - WebSockets (`simtool network send|close|drop|publish`)

struct NetworkSend: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "send", abstract: "Put a message into a WebSocket through SimTool's proxy: to the app, or to the backend.")
    @Option(help: "The socket's session, as `simtool network streams` shows it.") var session: String
    @Option(help: "The message as text.") var text: String?
    @Option(name: .customLong("body-base64"), help: "The message as bytes, base64.") var bodyBase64: String?
    @Flag(name: .customLong("to-backend"), help: "Send it to the backend instead of the app.") var toBackend = false
    @OptionGroup var server: Mock.ServerOptions

    func run() async throws {
        guard (text == nil) != (bodyBase64 == nil) else { throw SimToolError("Give the message as --text or --body-base64.") }
        try await SimToolClient(baseURL: try server.baseURL()).sendIntoSocket(session: session, text: text, bodyBase64: bodyBase64, toApp: !toBackend)
        print("Sent into \(session).")
    }
}

struct NetworkClose: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "close", abstract: "Close a WebSocket toward the app with a close code (for Centrifugo, its disconnect code); the backend's side closes.")
    @Option(help: "The socket's session.") var session: String
    @Option(help: "The close code (1000 by default).") var code: Int = 1000
    @Option(help: "Its reason.") var reason: String?
    @OptionGroup var server: Mock.ServerOptions

    func run() async throws {
        try await SimToolClient(baseURL: try server.baseURL()).closeSocket(session: session, code: code, reason: reason)
        print("Closed \(session) with \(code).")
    }
}

struct NetworkDrop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "drop", abstract: "Drop a WebSocket without a close frame, as a failing network would — to see the app reconnect and recover.")
    @Option(help: "The socket's session.") var session: String
    @OptionGroup var server: Mock.ServerOptions

    func run() async throws {
        try await SimToolClient(baseURL: try server.baseURL()).dropSocket(session: session)
        print("Dropped \(session).")
    }
}

struct NetworkPublish: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "publish", abstract: "Put a publication into a Centrifugo channel of a live socket, to the app — without an offset, so its place in the channel stays.")
    @Option(help: "The socket's session.") var session: String
    @Option(help: "The channel, as the app subscribed to it.") var channel: String
    @Option(help: "The publication's data: JSON or text.") var data: String
    @Option(name: .customLong("tag"), help: "A tag, key=value (repeatable).") var tag: [String] = []
    @OptionGroup var server: Mock.ServerOptions

    func run() async throws {
        var tags: [String: String] = [:]
        for pair in tag {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw SimToolError("Invalid --tag '\(pair)'; expected key=value.") }
            tags[parts[0]] = parts[1]
        }
        try await SimToolClient(baseURL: try server.baseURL()).publish(session: session, channel: channel, data: data, tags: tags)
        print("Published into \(channel) on \(session).")
    }
}
