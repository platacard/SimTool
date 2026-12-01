import Foundation
import SimToolCore
import SimToolServer
import XCTest

// GET /api/v1/performance reads a physical device; a simulator's server says so and sets no marks.
final class PerformanceRouteTests: XCTestCase {
    func testASimulatorsServerSaysPerformanceIsADevicesAndSetsNoMarks() async throws {
        let port = try freeLoopbackPort()
        let device = SimulatorDevice(udid: "TEST-UDID", name: "iPhone 17", runtime: "iOS", state: "Booted", isAvailable: true)
        let server = StreamServer(config: StreamServerConfig(host: "127.0.0.1", port: port, device: device, captureEnabled: false))
        try server.start()
        defer { server.stop() }

        let (data, response) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/api/v1/performance?after=3")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let snapshot = try JSON.decoder.decode(DevicePerformanceSnapshot.self, from: data)
        XCTAssertFalse(snapshot.supported)
        XCTAssertEqual(snapshot.state, .unavailable)
        XCTAssertEqual(snapshot.message, "Performance is read from a physical device's Instruments hub: iPhone 17 is a simulator.")
        XCTAssertTrue(snapshot.samples.isEmpty)

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/performance/marks")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"label":"Opened"}"#.utf8)
        let (_, marked) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((marked as? HTTPURLResponse)?.statusCode, 409)

        // A simulator's picture comes from the Mac: there is nothing on a device to pause.
        var pause = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/performance/picture")!)
        pause.httpMethod = "POST"
        pause.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pause.httpBody = Data(#"{"paused":true}"#.utf8)
        let (_, paused) = try await URLSession.shared.data(for: pause)
        XCTAssertEqual((paused as? HTTPURLResponse)?.statusCode, 409)

        var unmark = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/performance/marks/1")!)
        unmark.httpMethod = "DELETE"
        let (_, unmarked) = try await URLSession.shared.data(for: unmark)
        XCTAssertEqual((unmarked as? HTTPURLResponse)?.statusCode, 404)

        var keep = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/performance/sampling")!)
        keep.httpMethod = "POST"
        keep.httpBody = Data(#"{"on":true}"#.utf8)
        let (_, kept) = try await URLSession.shared.data(for: keep)
        XCTAssertEqual((kept as? HTTPURLResponse)?.statusCode, 409)
    }
}

// Recordings are the project's: any server lists, reads and deletes them; only a device's records one.
final class PerformanceRecordingRouteTests: XCTestCase {
    func testRecordingsAreListedReadAndDeletedAndASimulatorRecordsNone() async throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-perf-routes-\(UUID().uuidString)/.simtool")
        defer { try? FileManager.default.removeItem(at: project.deletingLastPathComponent()) }
        let store = DevicePerformanceRecordingStore(root: SimToolDirectory.performanceDirectory(in: project))
        let sample = DevicePerformanceSample(seq: 1, time: 101, fps: 60)
        let saved = DevicePerformanceRecording.make(id: "20261201-100000-abcd", name: "Effect on", start: 100, end: 110,
            device: .init(name: "iPhone"), app: "com.example.app", picturePaused: true, intervalSeconds: 1,
            samples: [sample], marks: [])
        try store.save(saved)

        let port = try freeLoopbackPort()
        let device = SimulatorDevice(udid: "TEST-UDID", name: "iPhone 17", runtime: "iOS", state: "Booted", isAvailable: true)
        let server = StreamServer(config: StreamServerConfig(host: "127.0.0.1", port: port, device: device, captureEnabled: false,
                                                             testSessionsRoot: SimToolDirectory.testSessionsDirectory(in: project)))
        try server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(port)/api/v1/performance"

        let (listed, _) = try await URLSession.shared.data(from: URL(string: base + "/recordings")!)
        let list = try JSONSerialization.jsonObject(with: listed) as? [String: Any]
        let first = (list?["recordings"] as? [[String: Any]])?.first
        XCTAssertEqual(first?["name"] as? String, "Effect on")
        XCTAssertNil(first?["samples"], "a listing leaves the samples out")

        let (one, _) = try await URLSession.shared.data(from: URL(string: base + "/recordings/20261201-100000-abcd")!)
        XCTAssertEqual(try JSON.decoder.decode(DevicePerformanceRecording.self, from: one).samples, [sample])
        let (_, missing) = try await URLSession.shared.data(from: URL(string: base + "/recordings/nothing")!)
        XCTAssertEqual((missing as? HTTPURLResponse)?.statusCode, 404)

        var start = URLRequest(url: URL(string: base + "/recording")!)
        start.httpMethod = "POST"
        start.httpBody = Data(#"{"name":"On a simulator"}"#.utf8)
        let (_, refused) = try await URLSession.shared.data(for: start)
        XCTAssertEqual((refused as? HTTPURLResponse)?.statusCode, 409)

        var delete = URLRequest(url: URL(string: base + "/recordings/20261201-100000-abcd")!)
        delete.httpMethod = "DELETE"
        let (_, deleted) = try await URLSession.shared.data(for: delete)
        XCTAssertEqual((deleted as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.list(), [])
    }
}

// POST /api/v1/app/launch with a profile: an unknown one, or one whose `${VAR}` nothing defines, is refused
// with the reason before anything is launched.
final class LaunchProfileRouteTests: XCTestCase {
    func testAProfileThatCannotBeResolvedIsRefusedWithTheReason() async throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("simtool-launch-routes-\(UUID().uuidString)/.simtool")
        defer { try? FileManager.default.removeItem(at: project.deletingLastPathComponent()) }
        let port = try freeLoopbackPort()
        let device = SimulatorDevice(udid: "TEST-UDID", name: "iPhone 17", runtime: "iOS", state: "Booted", isAvailable: true)
        let server = StreamServer(config: StreamServerConfig(host: "127.0.0.1", port: port, device: device, captureEnabled: false,
            testSessionsRoot: SimToolDirectory.testSessionsDirectory(in: project),
            profiles: [LaunchProfile(name: "staging", arguments: ["-Account", "${SIMTOOL_TEST_UNSET_ACCOUNT_VARIABLE}"]),
                       LaunchProfile(name: "proxied", environment: ["SIMTOOL_PROXY_URL": "${SIMTOOL_PROXY_URL}"])]))
        try server.start()
        defer { server.stop() }

        for (body, expected) in [
            (#"{"bundleId": "com.example.app", "profile": "nowhere"}"#, "No launch profile is called nowhere. The project config has staging, proxied."),
            (#"{"bundleId": "com.example.app", "profile": "proxied"}"#, "Launch profile proxied goes through SimTool's proxy"),
            (#"{"bundleId": "com.example.app", "profile": "staging"}"#, "nothing defines `${SIMTOOL_TEST_UNSET_ACCOUNT_VARIABLE}`"),
        ] {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/app/launch")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400, body)
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(expected), String(decoding: data, as: UTF8.self))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.config.launchHistoryFile.path), "nothing launched, nothing kept")
    }
}
