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
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("App.xcworkspace"), withIntermediateDirectories: true)
        try """
        simulator: booted
        bundleId: com.example.app
        build:
          workspace: App.xcworkspace
          scheme: App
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

    func testTheServerAnswersOnStdoutWithNothingButJSONRPC() async throws {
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
        XCTAssertTrue(names.isSuperset(of: ["project_status", "camera", "app_build", "doctor", "project_init"]), "\(names.sorted())")
        XCTAssertFalse(names.contains("status"), "dropped: project_status and sessions cover it")
        XCTAssertFalse(names.contains("axe"), "dropped: not an agent tool")
    }
}
