import Foundation
import SimToolCore
import XCTest
@testable import SimToolServer

// /api/v1/device/slim: what the served simulator has turned off, and turning
// services off or back on for its next boot — the remote Mac's "slim before
// the first boot", without a command line.
final class DeviceSlimRouteTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [SimulatorSlimRequest] = []
        var requests: [SimulatorSlimRequest] { lock.withLock { seen } }
        func record(_ request: SimulatorSlimRequest) { lock.withLock { seen.append(request) } }
    }

    private func start(_ recorder: Recorder, physical: Bool = false) throws -> (StreamServer, String) {
        let port = try freeLoopbackPort()
        let device = SimulatorDevice(
            udid: "TEST-SLIM-ROUTE", name: "iPhone", runtime: "iOS", state: "Booted", isAvailable: true,
            kind: physical ? .physical : nil
        )
        let slimming = SimulatorSlimmingControl { request, device in
            recorder.record(request)
            if request.keep.contains("broken") { throw SimToolError("no such service") }
            return SimulatorSlimPayload(
                udid: device.udid, name: device.name, servicesOff: request.off ? 0 : 42,
                categoriesOff: [], categoriesPartly: [], categoriesOn: [],
                rebooted: false, verified: nil, mismatched: nil, overrides: "/tmp/disabled.plist",
                fromNextBoot: request.status || request.off ? nil : true
            )
        }
        let server = StreamServer(config: StreamServerConfig(host: "127.0.0.1", port: port, device: device, captureEnabled: false), slimming: slimming)
        try server.start()
        return (server, "http://127.0.0.1:\(port)/api/v1")
    }

    private func send(_ method: String, _ url: String, body: String? = nil) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    func testGetAsksForTheStatusAndChangesNothing() async throws {
        let recorder = Recorder()
        let (server, base) = try start(recorder)
        defer { server.stop() }
        let (status, data) = try await send("GET", base + "/device/slim")
        XCTAssertEqual(status, 200)
        let payload = try JSON.decoder.decode(SimulatorSlimPayload.self, from: data)
        XCTAssertEqual(payload.servicesOff, 42)
        XCTAssertEqual(recorder.requests, [SimulatorSlimRequest(status: true)])

        let (feedData, _) = try await URLSession.shared.data(from: URL(string: base + "/activity")!)
        let feed = try JSON.decoder.decode(DeviceActivityPayload.self, from: feedData)
        XCTAssertTrue(feed.entries.isEmpty, "reading is no activity")
    }

    func testPostTurnsServicesOffForTheNextBootAsOneActivity() async throws {
        let recorder = Recorder()
        let (server, base) = try start(recorder)
        defer { server.stop() }
        let (status, data) = try await send("POST", base + "/device/slim", body: #"{"keep":["siri","widgets"]}"#)
        XCTAssertEqual(status, 200, String(decoding: data, as: UTF8.self))
        let payload = try JSON.decoder.decode(SimulatorSlimPayload.self, from: data)
        XCTAssertEqual(payload.fromNextBoot, true, "a running simulator is not rebooted from here")
        XCTAssertEqual(recorder.requests, [SimulatorSlimRequest(keep: ["siri", "widgets"])])

        let (feedData, _) = try await URLSession.shared.data(from: URL(string: base + "/activity")!)
        let feed = try JSON.decoder.decode(DeviceActivityPayload.self, from: feedData)
        XCTAssertEqual(feed.entries.map(\.kind), ["slim"])
        XCTAssertEqual(feed.entries.first?.status, .done)

        let all = try await send("POST", base + "/device/slim", body: #"{"all":true}"#)
        XCTAssertEqual(all.0, 200)
        let off = try await send("POST", base + "/device/slim", body: #"{"off":true}"#)
        XCTAssertEqual(try JSON.decoder.decode(SimulatorSlimPayload.self, from: off.1).servicesOff, 0)
        XCTAssertEqual(recorder.requests.last, SimulatorSlimRequest(off: true))
    }

    func testPartsThatDoNotGoTogetherAreRefusedBeforeAnythingRuns() async throws {
        let recorder = Recorder()
        let (server, base) = try start(recorder)
        defer { server.stop() }
        for body in [#"{"off":true,"all":true}"#, #"{"off":true,"keep":["siri"]}"#, #"{"status":true,"all":true}"#, "not json", ""] {
            let (status, data) = try await send("POST", base + "/device/slim", body: body)
            XCTAssertEqual(status, 400, "\(body): \(String(decoding: data, as: UTF8.self))")
        }
        XCTAssertTrue(recorder.requests.isEmpty, "nothing reached the simulator")
    }

    func testAFailureIsTheCallersAndTheActivityFailsWithIt() async throws {
        let recorder = Recorder()
        let (server, base) = try start(recorder)
        defer { server.stop() }
        let (status, data) = try await send("POST", base + "/device/slim", body: #"{"keep":["broken"]}"#)
        XCTAssertEqual(status, 400)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("no such service"))
        let (feedData, _) = try await URLSession.shared.data(from: URL(string: base + "/activity")!)
        let feed = try JSON.decoder.decode(DeviceActivityPayload.self, from: feedData)
        XCTAssertEqual(feed.entries.first?.status, .failed)
    }

    func testAPhysicalDeviceIsNotSlimmed() async throws {
        let recorder = Recorder()
        let (server, base) = try start(recorder, physical: true)
        defer { server.stop() }
        let (status, data) = try await send("POST", base + "/device/slim", body: "{}")
        XCTAssertEqual(status, 400)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("physical device"))
        XCTAssertTrue(recorder.requests.isEmpty)
    }

    // Slimming writes one file for this server's own simulator and never
    // reboots it, so it is open to the network like the device's other routes
    // — unlike stopping SimTool's processes, the Mac's camera or its Finder.
    func testTheRouteIsOpenToTheNetworkLikeTheDevicesOthers() {
        let policy = SameOriginPolicy(serverHost: "127.0.0.1")
        XCTAssertNil(policy.macOnly(method: "POST", path: "/api/v1/device/slim", headers: [:]))
        XCTAssertNil(policy.macOnly(method: "GET", path: "/api/v1/device/slim", headers: [:]))
        XCTAssertNotNil(policy.macOnly(method: "POST", path: "/api/v1/processes/1/kill", headers: [:]), "unlike stopping processes")
    }
}
