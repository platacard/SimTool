import CryptoKit
import Darwin
import Foundation

/// The certificate authority SimTool's proxy decrypts an app's traffic with —
/// only to the hosts a project names in `network.intercept`, and only for an
/// app SimTool launched (`ProxyServer`).
///
/// It is not the network door's authority (`LocalCertificateAuthority`):
/// that one may vouch for local names and private addresses alone. This one
/// may vouch for the project's hosts alone — its name constraints are the
/// list's domains — so a copy of its key could not impersonate anything else
/// to a device that trusts it. A list that grows past what the current
/// authority covers gets a new authority; the old one stays on disk until
/// the `proxy` tool's action `prune-authorities`.
///
/// Everything lives in `<network home>/interception/<id>/`, readable by its
/// owner alone: the authority (`ca.pem`, `ca-key.pem`), what it covers
/// (`constraints.json`), the certificates it issued (`hosts/`) and the
/// simulators that trust it (`simulators/`). `interception/current` names the
/// authority in use. Keys never leave this Mac; signing goes through the
/// `openssl` macOS ships, like the door's.
public struct InterceptionAuthority: Sendable, Equatable {
    public static func == (a: InterceptionAuthority, b: InterceptionAuthority) -> Bool {
        a.constraints == b.constraints && a.directory.resolvingSymlinksInPath().path == b.directory.resolvingSymlinksInPath().path
    }

    public let directory: URL
    /// What the authority may vouch for, as `openssl` writes name constraints:
    /// `DNS:example.com`, `IP:10.0.0.1/255.255.255.255`.
    public let constraints: [String]

    public var certificateURL: URL { directory.appendingPathComponent("ca.pem") }
    public var keyURL: URL { directory.appendingPathComponent("ca-key.pem") }
    var hostsDirectory: URL { directory.appendingPathComponent("hosts", isDirectory: true) }
    var simulatorsDirectory: URL { directory.appendingPathComponent("simulators", isDirectory: true) }

    /// Days an authority is valid: a new one every two years, against how
    /// long a copied key would be good for.
    static let authorityDays = 730
    /// Days a host certificate is valid: inside what Apple's platforms accept
    /// for a TLS server certificate.
    static let leafDays = 397
    /// A host certificate closer than this to its end is issued again.
    static let renewWithin: TimeInterval = 30 * 24 * 3600

    public static func home(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        LocalNetworkHome.directory(environment: environment).appendingPathComponent("interception", isDirectory: true)
    }

    // MARK: - What it covers

    /// The name constraints for a list of hosts: `*.example.net` and
    /// `example.net` both give `DNS:example.net` (a DNS constraint covers the
    /// name and every name under it), an IPv4 address gives itself. A name
    /// already under another one in the list adds nothing.
    public static func constraints(for patterns: [String]) -> [String] {
        var names: [String] = []
        var addresses: [String] = []
        for raw in patterns {
            let pattern = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !pattern.isEmpty else { continue }
            if isIPv4(pattern) {
                if !addresses.contains(pattern) { addresses.append(pattern) }
                continue
            }
            var name = pattern
            while name.hasPrefix("*.") { name.removeFirst(2) }
            name = name.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !name.isEmpty, !name.contains("*") else { continue }
            names.append(name)
        }
        let kept = Set(names).filter { name in !names.contains { other in other != name && name.hasSuffix("." + other) } }
        return kept.sorted().map { "DNS:" + $0 } + addresses.sorted().map { "IP:\($0)/255.255.255.255" }
    }

    /// Whether these constraints cover `host` — a name, or every name a
    /// `*.` pattern stands for.
    public static func constraints(_ constraints: [String], cover host: String) -> Bool {
        var name = host.lowercased()
        while name.hasPrefix("*.") { name.removeFirst(2) }
        if isIPv4(name) { return constraints.contains("IP:\(name)/255.255.255.255") }
        return constraints.contains { constraint in
            guard constraint.hasPrefix("DNS:") else { return false }
            let domain = String(constraint.dropFirst(4))
            return name == domain || name.hasSuffix("." + domain)
        }
    }

    public func covers(_ host: String) -> Bool {
        Self.constraints(constraints, cover: host)
    }

    static func isIPv4(_ text: String) -> Bool {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1
    }

    static func identifier(of constraints: [String]) -> String {
        SHA256.hash(data: Data(constraints.joined(separator: "\n").utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - The authority

    /// The authority in use when it covers every host of `patterns`, else a
    /// new one made for them, which becomes the one in use.
    public static func loadOrCreate(patterns: [String], label: String, home: URL = home()) async throws -> InterceptionAuthority {
        let wanted = constraints(for: patterns)
        guard !wanted.isEmpty else { throw SimToolError("network.intercept names no host the proxy could decrypt") }
        if let current = current(home: home), patterns.allSatisfy({ current.covers($0) }) {
            return current
        }
        let authority = InterceptionAuthority(directory: home.appendingPathComponent(identifier(of: wanted), isDirectory: true), constraints: wanted)
        try await authority.create(label: label)
        try LocalNetworkHome.ensure(home)
        try Data(authority.directory.lastPathComponent.utf8).write(to: home.appendingPathComponent("current"), options: .atomic)
        return authority
    }

    /// The authority in use, when there is one.
    public static func current(home: URL = home()) -> InterceptionAuthority? {
        guard let id = try? String(contentsOf: home.appendingPathComponent("current"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty, !id.contains("/") else { return nil }
        return load(home.appendingPathComponent(id, isDirectory: true))
    }

    /// Every authority on disk, the one in use first.
    public static func all(home: URL = home()) -> [InterceptionAuthority] {
        let current = current(home: home)
        // By name under `home`, spelled as the caller spelled it.
        let others = ((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? [])
            .filter { $0 != current?.directory.lastPathComponent }
            .compactMap { load(home.appendingPathComponent($0, isDirectory: true)) }
            .sorted { $0.directory.lastPathComponent < $1.directory.lastPathComponent }
        return (current.map { [$0] } ?? []) + others
    }

    /// Removes every authority but the one in use; answers what it removed.
    @discardableResult
    public static func prune(home: URL = home()) -> [InterceptionAuthority] {
        guard let current = current(home: home) else { return [] }
        let removed = all(home: home).filter { $0 != current }
        for authority in removed { try? FileManager.default.removeItem(at: authority.directory) }
        return removed
    }

    static func load(_ directory: URL) -> InterceptionAuthority? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("constraints.json")),
              let constraints = try? JSONDecoder().decode([String].self, from: data), !constraints.isEmpty else { return nil }
        let authority = InterceptionAuthority(directory: directory, constraints: constraints)
        let manager = FileManager.default
        guard manager.fileExists(atPath: authority.certificateURL.path), manager.fileExists(atPath: authority.keyURL.path) else { return nil }
        return authority
    }

    private func create(label: String) async throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: certificateURL.path), manager.fileExists(atPath: keyURL.path) { return }
        try LocalNetworkHome.ensure(directory)
        let work = try OpenSSL.workDirectory()
        defer { try? manager.removeItem(at: work) }
        let key = work.appendingPathComponent("ca-key.pem")
        let certificate = work.appendingPathComponent("ca.pem")
        try await OpenSSL.run(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key.path])
        try await OpenSSL.run([
            "req", "-x509", "-new", "-key", key.path, "-sha256", "-days", String(Self.authorityDays),
            "-subj", "/O=SimTool/CN=\(OpenSSL.subjectValue("SimTool interception CA (\(label))"))",
            "-addext", "basicConstraints=critical,CA:TRUE,pathlen:0",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign",
            "-addext", "subjectKeyIdentifier=hash",
            "-addext", "nameConstraints=critical," + constraints.map { "permitted;" + $0 }.joined(separator: ","),
            "-out", certificate.path,
        ])
        try LocalNetworkHome.writePrivate(try Data(contentsOf: key), to: keyURL)
        try Data(contentsOf: certificate).write(to: certificateURL, options: [.atomic])
        try JSONEncoder().encode(constraints).write(to: directory.appendingPathComponent("constraints.json"), options: [.atomic])
    }

    /// The authority's certificate as a device installs it (DER).
    public func certificateDER() throws -> Data {
        try OpenSSL.der(fromPEM: String(contentsOf: certificateURL, encoding: .utf8))
    }

    /// SHA-256 of the certificate as iOS and Keychain Access show it (`3F 9A …`).
    public func fingerprint() -> String? {
        guard let der = try? certificateDER() else { return nil }
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    // MARK: - Host certificates

    /// A certificate for exactly `host` and its key, as PEM files: the one on
    /// disk while it has more than 30 days left, else a fresh one. Only a host
    /// the constraints cover is issued — `openssl` would sign anything.
    public func leaf(for host: String) async throws -> (certificate: URL, key: URL) {
        let name = host.lowercased()
        guard covers(name) else { throw SimToolError("\(host) is not a host the interception authority covers") }
        let safe = String(name.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        let certificate = hostsDirectory.appendingPathComponent("\(safe).pem")
        let key = hostsDirectory.appendingPathComponent("\(safe)-key.pem")
        let manager = FileManager.default
        if manager.fileExists(atPath: certificate.path), manager.fileExists(atPath: key.path),
           await Self.isValid(certificate, forAtLeast: Self.renewWithin) {
            return (certificate, key)
        }
        try LocalNetworkHome.ensure(hostsDirectory)
        let work = try OpenSSL.workDirectory()
        defer { try? manager.removeItem(at: work) }
        let newKey = work.appendingPathComponent("key.pem")
        let request = work.appendingPathComponent("host.csr")
        let newCertificate = work.appendingPathComponent("host.pem")
        let extensions = work.appendingPathComponent("host.ext")
        try await OpenSSL.run(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", newKey.path])
        try await OpenSSL.run(["req", "-new", "-key", newKey.path, "-subj", "/O=SimTool/CN=\(OpenSSL.subjectValue(name))", "-out", request.path])
        let alternativeName = Self.isIPv4(name) ? "IP:" + name : "DNS:" + name
        try Data("""
        basicConstraints=critical,CA:FALSE
        keyUsage=critical,digitalSignature
        extendedKeyUsage=serverAuth
        subjectAltName=\(alternativeName)
        authorityKeyIdentifier=keyid
        subjectKeyIdentifier=hash

        """.utf8).write(to: extensions)
        try await OpenSSL.run([
            "x509", "-req", "-in", request.path, "-CA", certificateURL.path, "-CAkey", keyURL.path,
            "-set_serial", OpenSSL.randomSerial(), "-days", String(Self.leafDays), "-sha256",
            "-extfile", extensions.path, "-out", newCertificate.path,
        ])
        try LocalNetworkHome.writePrivate(try Data(contentsOf: newKey), to: key)
        try Data(contentsOf: newCertificate).write(to: certificate, options: [.atomic])
        return (certificate, key)
    }

    /// Whether the certificate is still valid `seconds` from now.
    public static func isValid(_ certificate: URL, forAtLeast seconds: TimeInterval) async -> Bool {
        guard let output = try? await ProcessRunner.run(
            executable: OpenSSL.executable,
            arguments: ["x509", "-noout", "-checkend", String(Int(seconds)), "-in", certificate.path],
            timeoutSeconds: 30
        ) else { return false }
        return output.status == 0
    }

    // MARK: - Simulators

    /// Whether this simulator was given the authority to trust already.
    public func isTrusted(bySimulator udid: String) -> Bool {
        FileManager.default.fileExists(atPath: simulatorsDirectory.appendingPathComponent(udid).path)
    }

    /// Adds the authority to the simulator's trusted roots (`simctl keychain
    /// add-root-cert`), once per simulator. simctl cannot take a root out
    /// again: only `simctl keychain <udid> reset` does, and it clears the
    /// simulator's whole keychain, the apps' sign-ins with it.
    public func trust(inSimulator udid: String) async throws {
        if isTrusted(bySimulator: udid) { return }
        let output = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["simctl", "keychain", udid, "add-root-cert", certificateURL.path],
            timeoutSeconds: 60
        )
        guard output.status == 0 else {
            throw SimToolError("simctl keychain add-root-cert failed: \(output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        try LocalNetworkHome.ensure(simulatorsDirectory)
        try Data().write(to: simulatorsDirectory.appendingPathComponent(udid))
    }
}
