import XCTest
@testable import SimToolCore

final class DeeplinkTests: XCTestCase {
    func testDeeplinkOpenPayloadJSONShape() throws {
        let device = SimulatorDevice(udid: "UDID-1", name: "iPhone 16", runtime: "iOS 18.0", state: "Booted", isAvailable: true)
        let payload = SimulatorDeeplinkOpenPayload(name: "Details", url: "myapp://items/42", device: device)
        let json = try JSON.string(payload, pretty: false)
        XCTAssertTrue(json.contains("\"name\":\"Details\""))
        XCTAssertTrue(json.contains("\"url\":\"myapp://items/42\""))
        XCTAssertTrue(json.contains("\"opened\":true"))
        XCTAssertTrue(json.contains("\"udid\":\"UDID-1\""))
    }

    func testUnknownDeeplinkNameListsAvailable() throws {
        let config = ProjectConfig(
            simulator: "iPhone 16",
            bundleId: "com.example.MyApp",
            build: ProjectConfig.Build(workspace: "App.xcworkspace", scheme: "App"),
            deeplinks: [
                ProjectConfig.Deeplink(name: "Details", url: "myapp://items"),
                ProjectConfig.Deeplink(name: "Settings", url: "myapp://settings"),
            ]
        )
        XCTAssertEqual(try config.deeplink(named: "Details").url, "myapp://items")
        XCTAssertThrowsError(try config.deeplink(named: "Nope")) { error in
            let message = "\(error)"
            XCTAssertTrue(message.contains("Details"))
            XCTAssertTrue(message.contains("Settings"))
        }
    }
}
