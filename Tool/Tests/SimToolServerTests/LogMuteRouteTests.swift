import Darwin
import Foundation
import SimToolCore
@testable import SimToolServer
import XCTest

// `/api/v1/logs/mutes`: a rule set on the running server keeps its lines out
// of the capture and lets go of the ones held; the config's rules are read
// again and stay until the config drops them.
final class LogMuteRouteTests: XCTestCase {
    func testAMuteSetOnTheServerKeepsItsLinesOutAndLetsGoOfTheOnesHeld() async throws {
        let (server, baseURL) = try startServer()
        defer { server.stop() }
        server.recordConsoleLine(line("Network", "Stream received message: Prices 1"), app: app)
        server.recordConsoleLine(line("UI", "Tapped Pay"), app: app)

        let (status, body) = try await send("POST", baseURL, "api/v1/logs/mutes", body: #"{"contains":"stream received"}"#)
        XCTAssertEqual(status, 200, String(decoding: body, as: UTF8.self))
        let mute = try JSONDecoder().decode(LogMute.self, from: body)
        XCTAssertEqual(mute.source, .server)
        XCTAssertEqual(mute.rule, LogMuteRule(contains: "stream received"))

        server.recordConsoleLine(line("Network", "Stream received message: Prices 2"), app: app)
        server.recordConsoleLine(line("UI", "Opened Home"), app: app)
        var held = try await capture(baseURL)
        XCTAssertEqual(held.entries.map(\.message), ["Tapped Pay", "Opened Home"], "the held line went, the new one never came")
        XCTAssertEqual(held.mutedCount, 1)

        let listed = try await mutes(baseURL)
        XCTAssertEqual(listed.mutes.map(\.id), [mute.id])
        XCTAssertEqual(listed.mutedCount, 1)

        let (removed, after) = try await send("DELETE", baseURL, "api/v1/logs/mutes/\(mute.id)")
        XCTAssertEqual(removed, 200, String(decoding: after, as: UTF8.self))
        XCTAssertEqual(try JSONDecoder().decode(LogMutesPayload.self, from: after).mutes, [])
        server.recordConsoleLine(line("Network", "Stream received message: Prices 3"), app: app)
        held = try await capture(baseURL)
        XCTAssertEqual(held.entries.last?.message, "Stream received message: Prices 3", "captured again from then on")
    }

    func testTheConfigsMutesAreReadAgainAndStayUntilTheConfigDropsThem() async throws {
        let rules = Shared<[LogMuteRule]?>([LogMuteRule(category: "Network")])
        let (server, baseURL) = try startServer(mutes: [LogMuteRule(category: "Network")]) { rules.value }
        defer { server.stop() }
        server.recordConsoleLine(line("Network", "Stream received message: Prices"), app: app)
        let none = try await capture(baseURL)
        XCTAssertEqual(none.entries.count, 0)

        let listed = try await mutes(baseURL)
        let config = try XCTUnwrap(listed.mutes.first)
        XCTAssertEqual(config.source, .config)
        XCTAssertEqual(config.mutedCount, 1)
        let (refused, why) = try await send("DELETE", baseURL, "api/v1/logs/mutes/\(config.id)")
        XCTAssertEqual(refused, 400)
        XCTAssertTrue(String(decoding: why, as: UTF8.self).contains("logs.mute"), String(decoding: why, as: UTF8.self))

        // A config that does not read keeps the rules it had.
        rules.value = nil
        let kept = try await mutes(baseURL)
        XCTAssertEqual(kept.mutes.count, 1)

        rules.value = []
        let dropped = try await mutes(baseURL)
        XCTAssertEqual(dropped.mutes, [])
        server.recordConsoleLine(line("Network", "Stream received message: Prices"), app: app)
        let held = try await capture(baseURL)
        XCTAssertEqual(held.entries.map(\.category), ["Network"])
    }

    func testAMuteThatNamesNothingIsRefused() async throws {
        let (server, baseURL) = try startServer()
        defer { server.stop() }
        for body in ["{}", #"{"category":""}"#, "not json"] {
            let (status, _) = try await send("POST", baseURL, "api/v1/logs/mutes", body: body)
            XCTAssertEqual(status, 400, body)
        }
        let (unknown, _) = try await send("DELETE", baseURL, "api/v1/logs/mutes/m42")
        XCTAssertEqual(unknown, 400)
    }

    // MARK: - Helpers

    private let app = "com.example.app"

    /// A line as a device's console prints it: a category makes it an OSLog line.
    private func line(_ category: String, _ message: String) -> String {
        "2026-12-08 10:00:00.123456+0000 ExampleApp[123:0x1a] [\(category)] \(message)"
    }

    private func mutes(_ baseURL: URL) async throws -> LogMutesPayload {
        try JSONDecoder().decode(LogMutesPayload.self, from: try await send("GET", baseURL, "api/v1/logs/mutes").1)
    }

    private func capture(_ baseURL: URL) async throws -> LogCaptureEntriesPayload {
        try JSONDecoder().decode(LogCaptureEntriesPayload.self, from: try await send("GET", baseURL, "api/v1/logs/capture?limit=50").1)
    }

    private func send(_ method: String, _ baseURL: URL, _ path: String, body: String? = nil) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: path, relativeTo: baseURL)!)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private func startServer(mutes: [LogMuteRule] = [], source: (@Sendable () -> [LogMuteRule]?)? = nil) throws -> (StreamServer, URL) {
        let port = try availablePort()
        let device = SimulatorDevice(udid: "TEST-UDID", name: "iPhone", runtime: "iOS", state: "Booted", isAvailable: true)
        let server = StreamServer(config: StreamServerConfig(
            host: "127.0.0.1", port: port, device: device, captureEnabled: false, logMutes: mutes, logMuteSource: source
        ))
        try server.start()
        return (server, URL(string: "http://127.0.0.1:\(port)/")!)
    }

    private func availablePort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.ENOTSOCK) }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else { throw POSIXError(.EINVAL) }
        return UInt16(bigEndian: address.sin_port)
    }
}

/// A value the test changes while the server reads it.
private final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
