import Foundation
import XCTest
import SimToolCore
@testable import SimToolServer

/// A server streaming a physical iPhone answers what AXe does for it and
/// turns down what only a simulator does — before anything reaches simctl.
final class PhysicalDeviceRouteTests: XCTestCase {
    let device = SimulatorDevice(udid: "00008150-000A1B2C3D4E5F60", name: "Test iPhone", runtime: "iOS 27.2.1", state: "Connected", isAvailable: true, kind: .physical, model: "iPhone Air")

    func testTheConfigSaysTheDeviceIsPhysical() async throws {
        try await withServer { port in
            let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/config")!)
            let config = try JSONDecoder().decode(ServerConfigPayload.self, from: data)
            XCTAssertEqual(config.physical, true)
            XCTAssertEqual(config.model, "iPhone Air")
            XCTAssertEqual(config.runtime, "iOS 27.2.1")
        }
    }

    func testWhatOnlyASimulatorDoesIsRefusedWithWhy() async throws {
        try await withServer { port in
            for (method, path) in [("POST", "/api/v1/app/launch"), ("POST", "/api/v1/logs/capture"), ("GET", "/api/v1/device"), ("POST", "/api/v1/recording"), ("POST", "/api/v1/network/condition")] {
                var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
                request.httpMethod = method
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                if method == "POST" { request.httpBody = Data("{}".utf8) }
                let (data, response) = try await URLSession.shared.data(for: request)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 501, "\(method) \(path)")
                let body = try JSONDecoder().decode([String: String].self, from: data)
                XCTAssertTrue(body["error"]?.contains("works on a simulator only: Test iPhone is a physical device") == true, "\(method) \(path): \(body)")
            }
        }
    }

    func testInputThatOnlyASimulatorTakesIsRefusedWithWhy() async throws {
        try await withServer { port in
            for action in ["shake", "pose", "paste", "launch", "software-keyboard"] {
                var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/input")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(SimulatorInputPayload(action: action, text: "x", name: "closed"))
                let (data, response) = try await URLSession.shared.data(for: request)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400, action)
                XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("is a physical device"), action)
            }
        }
    }

    func testTheRefusalsNameEverySimulatorOnlyRoute() {
        XCTAssertNil(PhysicalDeviceRoutes.refusal(method: "POST", path: "/api/v1/input", device: "D"))
        XCTAssertNil(PhysicalDeviceRoutes.refusal(method: "GET", path: "/api/v1/ax/tree", device: "D"))
        XCTAssertNil(PhysicalDeviceRoutes.refusal(method: "GET", path: "/api/v1/screenshot", device: "D"))
        XCTAssertNil(PhysicalDeviceRoutes.refusal(method: "GET", path: "/stream.avcc", device: "D"))
        XCTAssertNotNil(PhysicalDeviceRoutes.refusal(method: "POST", path: "/api/v1/camera", device: "D"))
        XCTAssertNotNil(PhysicalDeviceRoutes.refusal(method: "POST", path: "/api/v1/tests/run", device: "D"))
        XCTAssertNil(PhysicalDeviceRoutes.refusal(action: "tap", device: "D"))
        XCTAssertNil(PhysicalDeviceRoutes.refusal(action: "button", device: "D"))
        XCTAssertNotNil(PhysicalDeviceRoutes.refusal(action: "terminate", device: "D"))
    }

    private func withServer(_ body: (UInt16) async throws -> Void) async throws {
        let port = try freeLoopbackPort()
        let server = StreamServer(config: StreamServerConfig(host: "127.0.0.1", port: port, device: device, captureEnabled: false))
        try server.start()
        defer { server.stop() }
        try await body(port)
    }
}
