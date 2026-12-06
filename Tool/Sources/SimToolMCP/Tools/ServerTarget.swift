import Foundation
import SimToolClient
import SimToolCore
import SimToolOperations

/// The SimTool server a tool talks to: the one a call names (`server`, or
/// `host` and `port`), else the project's running one.
public struct ServerTarget: Sendable, Equatable {
    /// The server's URL; nil when there is none to talk to and the tool may
    /// read the app's own container instead.
    public var url: URL?
    /// Said the call named it, not the project.
    public var explicit: Bool

    public var client: SimToolClient? { url.map { SimToolClient(baseURL: $0) } }

    /// Which server the call means. With none named and none running for the
    /// project: `required` tools fail, saying how to start one — unless there
    /// is no project config to say what is wanted, when they try the default
    /// port as the command line did — and the others get `url == nil`.
    public static func resolve(_ arguments: MCPArguments, project: ProjectContext, required: Bool) throws -> ServerTarget {
        if let server = arguments.string("server"), !server.isEmpty {
            guard let url = URL(string: server) else { throw SimToolError("Invalid server URL: \(server)") }
            return ServerTarget(url: url, explicit: true)
        }
        if arguments.isGiven("host") || arguments.isGiven("port") {
            let host = arguments.string("host") ?? "127.0.0.1"
            let port = try arguments.int("port") ?? 3200
            guard let url = URL(string: "http://\(host):\(port)") else {
                throw SimToolError("Invalid server host or port: \(host):\(port)")
            }
            return ServerTarget(url: url, explicit: true)
        }
        if let server = project.server, let url = URL(string: server.url) {
            return ServerTarget(url: url, explicit: false)
        }
        if required {
            if project.config != nil {
                throw SimToolError("No SimTool server is running for this project: start it with server_start, or pass `server`.")
            }
            return ServerTarget(url: URL(string: "http://127.0.0.1:3200"), explicit: false)
        }
        return ServerTarget(url: nil, explicit: false)
    }
}
