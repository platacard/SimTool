import CryptoKit
import Foundation
import SimToolCore
import XCTest

/// The built `simtool mcp`, over real pipes: the handshake, the tool list, a
/// call, and — what no in-process test can see — that nothing but JSON-RPC
/// reaches stdout and that calls do not leak file descriptors.
final class MCPEndToEndTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("MCPEndToEndTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(".simtool"), withIntermediateDirectories: true)
        try """
        simulator: booted
        bundleId: com.example.app
        """.write(to: directory.appendingPathComponent(".simtool/config.yml"), atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// `swift test` builds the executable next to the test bundle.
    private func simtoolBinary() throws -> URL {
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("simtool")
        guard FileManager.default.isExecutableFile(atPath: candidate.path) else {
            throw XCTSkip("no built simtool next to the test bundle (\(candidate.path))")
        }
        return candidate
    }

    /// The server's stdout, copied through to the client and kept line by line.
    private final class Tap: @unchecked Sendable {
        private let lock = NSLock()
        private var text = Data()
        func append(_ data: Data) { lock.lock(); text.append(data); lock.unlock() }
        var lines: [String] {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: text, as: UTF8.self).split(separator: "\n").map(String.init)
        }
    }

    private func openDescriptors(of pid: Int32) -> Int? {
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-p", "\(pid)"]
        let pipe = Pipe()
        lsof.standardOutput = pipe
        lsof.standardError = FileHandle.nullDevice
        guard (try? lsof.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        lsof.waitUntilExit()
        let count = String(decoding: data, as: UTF8.self).split(separator: "\n").count
        return count > 1 ? count : nil
    }

    /// `simtool mcp` running in the test's project, with a client on its pipes.
    private func startServer() throws -> (process: Process, client: MCPStdioClient, tap: Tap) {
        let binary = try simtoolBinary()
        let process = Process()
        process.executableURL = binary
        process.arguments = ["mcp", "--config", directory.appendingPathComponent(".simtool/config.yml").path]
        process.currentDirectoryURL = directory
        let toServer = Pipe(), fromServer = Pipe(), toClient = Pipe()
        process.standardInput = toServer
        process.standardOutput = fromServer
        process.standardError = FileHandle.nullDevice
        let tap = Tap()
        fromServer.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                try? toClient.fileHandleForWriting.close()
            } else {
                tap.append(data)
                try? toClient.fileHandleForWriting.write(contentsOf: data)
            }
        }
        try process.run()
        let client = MCPStdioClient(reading: toClient.fileHandleForReading, writing: toServer.fileHandleForWriting)
        return (process, client, tap)
    }

    func testTheServerAnswersOnStdoutWithNothingButJSONRPC() async throws {
        let (process, client, tap) = try startServer()
        defer {
            client.close()
            if process.isRunning { process.terminate() }
        }

        let initialized = try await client.initialize(clientName: "simtool-tests", clientVersion: "0", timeoutSeconds: 30)
        XCTAssertEqual(initialized.objectValue?["serverInfo"]?.objectValue?["name"], .string("simtool"))

        let names = try await client.toolNames(timeoutSeconds: 30)
        XCTAssertTrue(names.contains("project_status"), "\(names.sorted())")
        XCTAssertTrue(names.contains("input_tap"))
        XCTAssertFalse(names.contains("camera"), "the extended tools wait for --all-tools")

        let first = try await client.callTool("project_status", arguments: [:], timeoutSeconds: 60)
        XCTAssertFalse(first.isError, first.text)
        XCTAssertEqual(first.structured?["config"]?.objectValue?["bundleId"], .string("com.example.app"), first.text)

        let before = openDescriptors(of: process.processIdentifier)
        for _ in 0..<50 {
            let result = try await client.callTool("project_status", arguments: [:], timeoutSeconds: 60)
            XCTAssertFalse(result.isError, result.text)
        }
        if let before, let after = openDescriptors(of: process.processIdentifier) {
            XCTAssertLessThanOrEqual(after, before + 4, "50 calls must not leak descriptors (\(before) -> \(after))")
        }

        // Every line the server wrote to stdout is a JSON-RPC message.
        let lines = tap.lines
        XCTAssertGreaterThanOrEqual(lines.count, 52)
        for line in lines {
            let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            XCTAssertEqual(object?["jsonrpc"] as? String, "2.0", "not a JSON-RPC line: \(line.prefix(200))")
        }
    }

    /// What a client that opens without `initialize` sends with every request.
    private static let requestMeta: JSONValue = .object([
        "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
        "io.modelcontextprotocol/clientInfo": .object(["name": .string("simtool-tests"), "version": .string("0")]),
        "io.modelcontextprotocol/clientCapabilities": .object([:]),
    ])

    /// Discovery, a tool and the skill, for a client that never shakes hands —
    /// the only kind that asks for skills.
    func testAClientWithoutAHandshakeGetsTheToolsAndTheSkill() async throws {
        let (process, client, _) = try startServer()
        defer {
            client.close()
            if process.isRunning { process.terminate() }
        }
        func ask(_ method: String, _ params: [String: JSONValue] = [:]) async throws -> [String: JSONValue] {
            let params = params.merging(["_meta": Self.requestMeta]) { $1 }
            let answer = try await client.request(method, params: .object(params), timeoutSeconds: 60)
            let result = try XCTUnwrap(answer.objectValue)
            XCTAssertEqual(result["resultType"], .string("complete"), method)
            return result
        }

        let discovered = try await ask("server/discover")
        XCTAssertEqual(discovered["supportedVersions"]?.arrayValue?.contains(.string("2026-07-28")), true)
        let capabilities = discovered["capabilities"]?.objectValue
        XCTAssertNotNil(capabilities?["resources"])
        XCTAssertEqual(capabilities?["extensions"]?.objectValue?["io.modelcontextprotocol/skills"], .object(["directoryRead": .bool(true)]))
        XCTAssertEqual(discovered["instructions"]?.stringValue?.contains("skill://simtool-test/SKILL.md"), true)

        let tools = try await ask("tools/list")
        XCTAssertGreaterThan(tools["tools"]?.arrayValue?.count ?? 0, 30)
        let status = try await ask("tools/call", ["name": .string("project_status"), "arguments": .object([:])])
        XCTAssertEqual(status["structuredContent"]?.objectValue?["config"]?.objectValue?["bundleId"], .string("com.example.app"))

        try await checkSkill(ask)
    }

    /// The same skill for a client that did shake hands, as a resource it can read.
    func testAClientWithAHandshakeCanReadTheSkillToo() async throws {
        let (process, client, _) = try startServer()
        defer {
            client.close()
            if process.isRunning { process.terminate() }
        }
        let initialized = try await client.initialize(clientName: "simtool-tests", clientVersion: "0", timeoutSeconds: 30)
        let capabilities = initialized.objectValue?["capabilities"]?.objectValue
        XCTAssertNotNil(capabilities?["resources"])
        XCTAssertEqual(capabilities?["extensions"]?.objectValue?["io.modelcontextprotocol/skills"], .object(["directoryRead": .bool(true)]))
        try await checkSkill { method, params in
            let answer = try await client.request(method, params: .object(params), timeoutSeconds: 60)
            return try XCTUnwrap(answer.objectValue)
        }
    }

    /// Lists the skills and loads the one there is, checking what is read
    /// against its entry as a client would, and against the authoring copy.
    private func checkSkill(_ ask: (String, [String: JSONValue]) async throws -> [String: JSONValue]) async throws {
        let uri = JSONValue.string("skill://simtool-test/SKILL.md")
        let listed = try await ask("skills/list", [:])["skills"]?.arrayValue ?? []
        XCTAssertEqual(listed.compactMap { $0.objectValue?["uri"] }, [uri])
        let entry = try XCTUnwrap(listed.first?.objectValue)
        XCTAssertEqual(entry["frontmatter"]?.objectValue?["name"], .string("simtool-test"))
        let got = try await ask("skills/get", ["uri": uri])
        XCTAssertEqual(got["skill"]?.objectValue, entry)

        for unknown in ["skill://nope/SKILL.md", "skill://simtool-test"] {
            do {
                _ = try await ask("skills/get", ["uri": .string(unknown)])
                XCTFail("\(unknown) is not a skill")
            } catch let failure as MCPStdioClient.Failure {
                XCTAssertEqual(failure.code, -32602, failure.message)
            }
        }

        let resources = try await ask("resources/list", [:])["resources"]?.arrayValue ?? []
        XCTAssertEqual(resources.compactMap { $0.objectValue?["uri"] }, [uri])
        let directory = try await ask("resources/directory/read", ["uri": .string("skill://simtool-test")])["resources"]?.arrayValue ?? []
        XCTAssertEqual(directory.compactMap { $0.objectValue?["uri"] }, [uri])
        let contents = try await ask("resources/read", ["uri": uri])["contents"]?.arrayValue ?? []
        XCTAssertEqual(contents.count, 1)
        let text = try XCTUnwrap(contents.first?.objectValue?["text"]?.stringValue)
        let bytes = Data(text.utf8)
        let file = try XCTUnwrap(entry["resources"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(file["uri"], uri)
        XCTAssertEqual(file["size"], .number(Double(bytes.count)))
        XCTAssertEqual(file["digest"], .string("sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()))

        let authored = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("skills/simtool-test/SKILL.md")
        if let copy = try? Data(contentsOf: authored) { XCTAssertEqual(bytes, copy) }
    }

    func testListToolsPrintsTheCatalogAndExits() throws {
        let binary = try simtoolBinary()
        let process = Process()
        process.executableURL = binary
        process.arguments = ["mcp", "--list-tools", "--all-tools"]
        process.currentDirectoryURL = directory
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let tools = parsed?["tools"] as? [[String: Any]] ?? []
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["project_status", "camera", "app_launch", "doctor", "project_init"]), "\(names.sorted())")
        XCTAssertTrue(names.isDisjoint(with: ["app_build", "app_test", "app_cache_prune"]), "SimTool builds nothing: \(names.sorted())")
        XCTAssertFalse(names.contains("status"), "dropped: project_status and sessions cover it")
        XCTAssertFalse(names.contains("axe"), "dropped: not an agent tool")
    }
}
