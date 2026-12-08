import Foundation

/// What SimTool's proxy does with the app's traffic (`network:` in
/// `.simtool/config.yml`). Without `intercept` nothing is decrypted: an app on
/// a physical device tunnels through the Mac as it always did, and the
/// network logger in the app reports its calls.
///
/// ```yaml
/// network:
///   intercept: [api.example.com, "*.example.net"]   # hosts the proxy decrypts and logs
///   protobuf:
///     generate: "buf build … -o {output}"            # writes a FileDescriptorSet
///     cacheKey: "git -C ~/src/protos rev-parse HEAD"   # prints the schemas' version
///     descriptorSets: [build/contract.binpb]           # ready-made sets
///   redact:
///     keys: [x-session]                                # more header/body keys to hide
///     bodies: true                                     # hide sensitive keys in bodies too
///     sensitiveOptions: [pkg.sensitive.field]          # option marks on fields/messages/methods
///     requireSchema: false                             # no gRPC bodies without schemas
///   previewBytes: 16384
/// ```
public struct ProjectNetworkConfig: Codable, Equatable, Sendable {
    /// Hosts the proxy decrypts: exact names, `*.domain` (any name under it)
    /// or IPv4 addresses; any port.
    public var intercept: [String]
    public var protobuf: Protobuf?
    public var redact: Redact
    /// How much of a rendered body an event keeps.
    public var previewBytes: Int?
    /// WebSocket paths and how to read their messages.
    public var websocket: [WebSocketDecoder]

    public struct Protobuf: Codable, Equatable, Sendable {
        /// A shell command that writes a FileDescriptorSet to `{output}`.
        public var generate: String?
        /// A shell command whose output names the schemas' version: the same
        /// key, the same set — no rebuild.
        public var cacheKey: String?
        /// FileDescriptorSet files, absolute or relative to the project.
        public var descriptorSets: [String]

        public init(generate: String? = nil, cacheKey: String? = nil, descriptorSets: [String] = []) {
            self.generate = generate
            self.cacheKey = cacheKey
            self.descriptorSets = descriptorSets
        }
    }

    public struct Redact: Codable, Equatable, Sendable {
        /// Header, metadata, query and body keys hidden beyond the built-in ones.
        public var keys: [String]
        /// Whether body members named like a secret are hidden too.
        public var bodies: Bool
        /// Full names of extensions of `google.protobuf.FieldOptions`,
        /// `MessageOptions` or `MethodOptions` that mark what is sensitive.
        public var sensitiveOptions: [String]
        /// Without schemas, gRPC bodies of intercepted hosts are not kept at all.
        public var requireSchema: Bool

        public init(keys: [String] = [], bodies: Bool = true, sensitiveOptions: [String] = [], requireSchema: Bool = false) {
            self.keys = keys
            self.bodies = bodies
            self.sensitiveOptions = sensitiveOptions
            self.requireSchema = requireSchema
        }
    }

    public struct WebSocketDecoder: Codable, Equatable, Sendable {
        /// A path glob, `*/connection/websocket`.
        public var path: String
        /// `centrifugo`; any other name is kept as it is and read as text.
        public var decoder: String

        public init(path: String, decoder: String) {
            self.path = path
            self.decoder = decoder
        }
    }

    public init(intercept: [String] = [], protobuf: Protobuf? = nil, redact: Redact = Redact(), previewBytes: Int? = nil, websocket: [WebSocketDecoder] = []) {
        self.intercept = intercept
        self.protobuf = protobuf
        self.redact = redact
        self.previewBytes = previewBytes
        self.websocket = websocket
    }

    /// The reason `pattern` cannot be an `intercept` entry, or nil when it can.
    public static func problem(with pattern: String) -> String? {
        let text = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.isEmpty { return "an empty host" }
        if text.contains("://") || text.contains("/") { return "a host, not a URL: write api.example.com" }
        if text.contains(":") { return "a host without a port: every port of it is intercepted" }
        if InterceptionAuthority.isIPv4(text) { return nil }
        var name = Substring(text)
        if name.hasPrefix("*.") { name = name.dropFirst(2) }
        if name.contains("*") { return "`*` only as the first label, as in *.example.com" }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return "a domain with at least two labels, as in example.com" }
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  label.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }),
                  label.first != "-", label.last != "-" else { return "not a host name" }
        }
        return nil
    }
}

/// Which hosts SimTool's proxy decrypts: the project's `network.intercept`.
/// An exact name matches itself; `*.example.com` matches every name under
/// example.com (one label or more), not example.com itself.
public struct InterceptPatterns: Equatable, Sendable {
    public let patterns: [String]

    public init(_ patterns: [String]) {
        self.patterns = patterns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
    }

    public var isEmpty: Bool { patterns.isEmpty }

    public func matches(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return patterns.contains { pattern in
            if pattern.hasPrefix("*.") {
                let domain = String(pattern.dropFirst(2))
                return name.hasSuffix("." + domain) && name.count > domain.count + 1
            }
            return name == pattern
        }
    }
}

struct RawProjectNetworkConfig: Decodable {
    var intercept: [String]?
    var protobuf: RawProtobuf?
    var redact: RawRedact?
    var previewBytes: Int?
    var websocket: [RawWebSocket]?

    struct RawProtobuf: Decodable {
        var generate: String?
        var cacheKey: String?
        var descriptorSets: [String]?
    }

    struct RawRedact: Decodable {
        var keys: [String]?
        var bodies: Bool?
        var sensitiveOptions: [String]?
        var requireSchema: Bool?
    }

    struct RawWebSocket: Decodable {
        var path: String?
        var decoder: String?
    }

    /// The section validated. `fileName` names the file a key under `network`
    /// came from (`["intercept"]`), for the message.
    func validated(fileName: ([String]) -> String, resolve: (String) -> String?) throws -> ProjectNetworkConfig {
        var intercept: [String] = []
        for entry in self.intercept ?? [] {
            if let problem = ProjectNetworkConfig.problem(with: entry) {
                throw SimToolError("`network.intercept` entry '\(entry)' in \(fileName(["intercept"])): \(problem).")
            }
            let normalized = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !intercept.contains(normalized) { intercept.append(normalized) }
        }
        var protobuf: ProjectNetworkConfig.Protobuf?
        if let raw = self.protobuf {
            let generate = raw.generate?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let generate, !generate.isEmpty, !generate.contains("{output}") {
                throw SimToolError("`network.protobuf.generate` in \(fileName(["protobuf", "generate"])) must write the set to {output}.")
            }
            protobuf = ProjectNetworkConfig.Protobuf(
                generate: generate?.isEmpty == false ? generate : nil,
                cacheKey: raw.cacheKey.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 },
                descriptorSets: (raw.descriptorSets ?? []).compactMap(resolve)
            )
        }
        if let preview = previewBytes, preview < 256 || preview > 4 * 1_048_576 {
            throw SimToolError("`network.previewBytes` in \(fileName(["previewBytes"])) must be between 256 and 4194304.")
        }
        var websocket: [ProjectNetworkConfig.WebSocketDecoder] = []
        for (index, raw) in (self.websocket ?? []).enumerated() {
            guard let path = raw.path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty,
                  let decoder = raw.decoder?.trimmingCharacters(in: .whitespacesAndNewlines), !decoder.isEmpty else {
                throw SimToolError("`network.websocket[\(index)]` in \(fileName(["websocket"])) needs `path` and `decoder`.")
            }
            websocket.append(.init(path: path, decoder: decoder.lowercased()))
        }
        return ProjectNetworkConfig(
            intercept: intercept,
            protobuf: protobuf,
            redact: ProjectNetworkConfig.Redact(
                keys: (redact?.keys ?? []).map { $0.lowercased() },
                bodies: redact?.bodies ?? true,
                sensitiveOptions: redact?.sensitiveOptions ?? [],
                requireSchema: redact?.requireSchema ?? false
            ),
            previewBytes: previewBytes,
            websocket: websocket
        )
    }
}

/// `POST /api/v1/proxy/launch`: the variables a launch of the app gets in
/// proxy mode — empty when the server is not in it, or when the launch may
/// not go through its proxy, `reason` saying why.
public struct ProxyLaunchEnvironmentPayload: Codable, Equatable, Sendable {
    public var intercepting: Bool
    public var environment: [String: String]
    /// Why a launch in proxy mode goes without the proxy: another device, or
    /// a simulator that could not be given the interception authority.
    public var reason: String?

    public init(intercepting: Bool, environment: [String: String], reason: String? = nil) {
        self.intercepting = intercepting
        self.environment = environment
        self.reason = reason
    }
}
