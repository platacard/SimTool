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
            for (method, path) in [("POST", "/api/v1/camera"), ("POST", "/api/v1/logs/capture"), ("GET", "/api/v1/device"), ("POST", "/api/v1/recording"), ("POST", "/api/v1/network/condition")] {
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
            for action in ["shake", "pose", "paste", "software-keyboard"] {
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
        XCTAssertNil(PhysicalDeviceRoutes.refusal(method: "POST", path: "/api/v1/app/launch", device: "D"), "devicectl launches it")
        XCTAssertNil(PhysicalDeviceRoutes.refusal(method: "POST", path: "/api/v1/app/install", device: "D"), "devicectl installs it")
        XCTAssertNil(PhysicalDeviceRoutes.refusal(action: "launch", device: "D"))
        XCTAssertNotNil(PhysicalDeviceRoutes.refusal(action: "shake", device: "D"))
    }

    private func withServer(_ body: (UInt16) async throws -> Void) async throws {
        let port = try freeLoopbackPort()
        let server = StreamServer(config: StreamServerConfig(host: "127.0.0.1", port: port, device: device, captureEnabled: false))
        try server.start()
        defer { server.stop() }
        try await body(port)
    }
}

/// The network door as a proxy for the app SimTool launched on a device.
final class DoorTunnelTests: XCTestCase {
    let policy = DoorTunnelPolicy(token: "s3cret-token", enginePort: 1)

    func head(_ text: String) -> HTTPMessageHead {
        HTTPMessageHead.parse(Data((text + "\r\n\r\n").utf8))!
    }

    func basic(_ credential: String) -> String {
        "Basic " + Data(credential.utf8).base64EncodedString()
    }

    func testTunnelsForTheTokenToAHostTheMacReaches() {
        let request = head("CONNECT api.internal.example:443 HTTP/1.1\r\nHost: api.internal.example:443\r\nProxy-Authorization: \(basic("simtool:s3cret-token"))")
        XCTAssertEqual(DoorRequestPlan.plan(request, bodyLimit: 1024, tunnel: policy), .tunnel(host: "api.internal.example", port: 443))
        let v6 = head("CONNECT [2001:db8::1]:8443 HTTP/1.1\r\nProxy-Authorization: \(basic("any:s3cret-token"))")
        XCTAssertEqual(DoorRequestPlan.plan(v6, bodyLimit: 1024, tunnel: policy), .tunnel(host: "2001:db8::1", port: 8443))
    }

    func testAskForTheTokenWithoutIt() {
        XCTAssertEqual(DoorRequestPlan.plan(head("CONNECT api.example:443 HTTP/1.1"), bodyLimit: 1024, tunnel: policy), .refuseProxyAuthentication)
        let wrong = head("CONNECT api.example:443 HTTP/1.1\r\nProxy-Authorization: \(basic("simtool:guess"))")
        XCTAssertEqual(DoorRequestPlan.plan(wrong, bodyLimit: 1024, tunnel: policy), .refuseProxyAuthentication)
    }

    func testAServerWithoutAProxyIsNone() {
        guard case .refuse(405, _, _) = DoorRequestPlan.plan(head("CONNECT api.example:443 HTTP/1.1"), bodyLimit: 1024, tunnel: nil) else {
            return XCTFail("a CONNECT to a server with no proxy is refused")
        }
    }

    func testTheMacsOwnLoopbackIsNoDestination() {
        for target in ["127.0.0.1:3200", "localhost:22", "[::1]:3200"] {
            let request = head("CONNECT \(target) HTTP/1.1\r\nProxy-Authorization: \(basic("simtool:s3cret-token"))")
            guard case .refuse(403, _, _) = DoorRequestPlan.plan(request, bodyLimit: 1024, tunnel: policy) else {
                return XCTFail("\(target) is the Mac's own")
            }
        }
        XCTAssertNil(DoorTunnelPolicy.target("no-port"))
        XCTAssertNil(DoorTunnelPolicy.target("host:0"))
        XCTAssertNil(DoorTunnelPolicy.target("bad host:443"))
    }

    func testOtherRequestsAreAsBefore() {
        XCTAssertEqual(DoorRequestPlan.plan(head("GET /config HTTP/1.1\r\nHost: mac.local:3200"), bodyLimit: 1024, tunnel: policy), .forward(bodyLength: 0, closeAfter: false))
    }

    func testATokenIsLongAndURLSafe() {
        let token = DoorTunnelPolicy.makeToken()
        XCTAssertGreaterThanOrEqual(token.count, 40)
        XCTAssertTrue(token.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        XCTAssertNotEqual(token, DoorTunnelPolicy.makeToken())
        XCTAssertEqual(DoorTunnelPolicy.token(environment: ["SIMTOOL_PROXY_TOKEN": "pinned-token-0123456789"]), "pinned-token-0123456789")
        XCTAssertNotEqual(DoorTunnelPolicy.token(environment: ["SIMTOOL_PROXY_TOKEN": "short"]), "short", "too short to pin")
    }

    func testDevicectlSaysWhenTheAppRuns() {
        XCTAssertTrue(DeviceAppConsole.saysLaunched("Launched application with com.example.app bundle identifier."))
        XCTAssertFalse(DeviceAppConsole.saysLaunched("Acquired tunnel connection to device."))
        XCTAssertTrue(DeviceAppConsole.isDevicectlsOwn("Waiting for the application to terminate…"))
        let oslog = DeviceConsoleLine.draft("2026-12-01 12:47:21.800274-0300 My App[40270:22174948] [app.session] Session started", app: "a.b")
        XCTAssertEqual(oslog.source, .oslog)
        XCTAssertEqual(oslog.category, "app.session")
        XCTAssertEqual(oslog.message, "Session started")
        XCTAssertEqual(oslog.process, "My App")
        XCTAssertEqual(oslog.pid, 40270)
        XCTAssertTrue(oslog.timestamp.hasPrefix("2026-12-01T15:47:21.800"), oslog.timestamp)
        let nslog = DeviceConsoleLine.draft("2026-12-01 12:47:21.800274-0300 My App[40270:22174948] plain NSLog", app: "a.b")
        XCTAssertEqual(nslog.source, .stdout)
        XCTAssertEqual(nslog.message, "plain NSLog")
        let printed = DeviceConsoleLine.draft("    |12:47:21| [PerformanceKit/MetricMonitorBuilder.swift:L73 — build()]", app: "a.b")
        XCTAssertEqual(printed.source, .stdout)
        XCTAssertEqual(printed.process, "a.b")
        XCTAssertFalse(DeviceAppConsole.isDevicectlsOwn("2026-12-01 12:03:40.618 My App[40191:22141527] message"))
    }
}

