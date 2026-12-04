import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

/// The settings tools read a setting without a value and change it with one;
/// their requests refuse what does not go together before the device is
/// touched (what `DeviceCommandSurfaceTests` pinned on the command line).
final class DeviceSettingsOperationsTests: XCTestCase {
    private func project(bundleId: String? = "com.example.App") -> ProjectContext {
        let config = bundleId.map { ProjectConfig(simulator: "iPhone 16 Pro", bundleId: $0, build: ProjectConfig.Build(scheme: "App")) }
        return ProjectContext(config: config, directory: URL(fileURLWithPath: "/tmp/example-project"))
    }

    func testUIAndDebugTakeASettingAndAnOptionalValue() throws {
        XCTAssertEqual(try UIRequest(setting: nil, value: nil, device: nil).plan, .readAll)
        XCTAssertEqual(try UIRequest(setting: "appearance", value: nil, device: nil).plan, .readPart(.appearance, name: "appearance"))
        XCTAssertEqual(
            try UIRequest(setting: "text-size", value: "ax2", device: nil).plan,
            .change(DeviceControlPayload(action: "content-size", value: "ax2"))
        )
        XCTAssertEqual(
            try UIRequest(setting: "contrast", value: "on", device: nil).plan,
            .change(DeviceControlPayload(action: "increase-contrast", enabled: true))
        )
        XCTAssertThrowsError(try UIRequest(setting: "contrast", value: "maybe", device: nil))
        XCTAssertThrowsError(try UIRequest(setting: "wallpaper", value: nil, device: nil))
        XCTAssertThrowsError(try UIRequest(setting: nil, value: "dark", device: nil), "a value needs its setting")

        XCTAssertEqual(try DebugRequest(option: nil, state: nil, device: nil).plan, .readAll)
        XCTAssertEqual(try DebugRequest(option: "memory-warning", state: nil, device: nil).plan, .change(DeviceControlPayload(action: "memory-warning")))
        XCTAssertThrowsError(try DebugRequest(option: "memory-warning", state: "on", device: nil))
        let blended = try DebugRequest(option: "color-blended", state: "on", device: "iPhone 17")
        XCTAssertEqual(blended.device, "iPhone 17")
        guard case .change(let control) = blended.plan else { return XCTFail("a change") }
        XCTAssertEqual(control.action, "debug")
        XCTAssertEqual(control.enabled, true)
        XCTAssertThrowsError(try DebugRequest(option: "color-nothing", state: nil, device: nil))
    }

    func testBiometricsTakesAKnownAction() throws {
        XCTAssertNil(try BiometricsRequest(action: nil, device: nil).action)
        XCTAssertEqual(try BiometricsRequest(action: "match", device: nil).action, .match)
        XCTAssertThrowsError(try BiometricsRequest(action: "blink", device: nil))
    }

    func testAPushTakesExactlyOnePayload() throws {
        XCTAssertEqual(try PushRequest(file: nil, payload: nil, alert: "Hi", app: "com.example.app", device: nil).alert, "Hi")
        XCTAssertEqual(try PushRequest(file: "payload.json", payload: nil, alert: nil, app: nil, device: nil).file, "payload.json")
        XCTAssertThrowsError(try PushRequest(file: nil, payload: nil, alert: nil, app: nil, device: nil))
        XCTAssertThrowsError(try PushRequest(file: "payload.json", payload: nil, alert: "Hi", app: nil, device: nil))
        XCTAssertThrowsError(try PushRequest(file: nil, payload: #"{"aps":{}}"#, alert: "Hi", app: nil, device: nil))
    }

    func testStdinIsRefusedForAPushPayload() {
        XCTAssertThrowsError(try PushRequest(file: "-", payload: nil, alert: nil, app: nil, device: nil)) { error in
            XCTAssertTrue((error as? SimToolError)?.message.contains("stdin") == true, "\(error)")
        }
    }

    func testAPushPayloadIsTheAlertsTheTextOrTheFile() throws {
        let alert = try PushRequest(file: nil, payload: nil, alert: "Shipped", app: nil, device: nil)
        let object = try JSONSerialization.jsonObject(with: alert.data(project: project())) as? [String: Any]
        XCTAssertEqual((object?["aps"] as? [String: Any])?["alert"] as? String, "Shipped")
        let text = try PushRequest(file: nil, payload: #"{"aps":{"badge":1}}"#, alert: nil, app: nil, device: nil)
        XCTAssertEqual(String(decoding: try text.data(project: project()), as: UTF8.self), #"{"aps":{"badge":1}}"#)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("push-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"aps":{}}"#.utf8).write(to: directory.appendingPathComponent("payload.json"))
        let file = try PushRequest(file: "payload.json", payload: nil, alert: nil, app: nil, device: nil)
        XCTAssertEqual(String(decoding: try file.data(project: ProjectContext(directory: directory)), as: UTF8.self), #"{"aps":{}}"#, "a relative file starts at the project")
        let missing = try PushRequest(file: "none.json", payload: nil, alert: nil, app: nil, device: nil)
        XCTAssertThrowsError(try missing.data(project: ProjectContext(directory: directory)))
    }

    func testTheStatusBarTakesAPresetOrFields() throws {
        let fields = SimulatorStatusBar(time: "9:41", batteryState: "discharging", batteryLevel: 20)
        XCTAssertEqual(try StatusBarRequest(preset: nil, fields: fields, device: nil).plan, .fields(fields))
        XCTAssertEqual(try StatusBarRequest(preset: nil, fields: SimulatorStatusBar(), device: nil).plan, .read)
        XCTAssertEqual(try StatusBarRequest(preset: "Clean", fields: SimulatorStatusBar(), device: nil).plan, .clean)
        XCTAssertEqual(try StatusBarRequest(preset: "clear", fields: SimulatorStatusBar(), device: nil).plan, .clear)
        XCTAssertThrowsError(try StatusBarRequest(preset: "tidy", fields: SimulatorStatusBar(), device: nil))
        XCTAssertThrowsError(try StatusBarRequest(preset: "clear", fields: SimulatorStatusBar(time: "9:41"), device: nil))
    }

    func testALocationTakesAnActionAndItsPoints() throws {
        XCTAssertEqual(try LocationRequest(action: nil, points: [], speed: nil, interval: nil, distance: nil, device: nil).plan, .read)
        let route = try LocationRequest(action: "route", points: ["1,2", "3,4"], speed: 15, interval: nil, distance: nil, device: nil)
        guard case .change(let control) = route.plan else { return XCTFail("a change") }
        XCTAssertEqual(control.location?.waypoints.count, 2)
        XCTAssertEqual(control.location?.speed, 15)
        XCTAssertThrowsError(try LocationRequest(action: "route", points: ["1,2"], speed: nil, interval: nil, distance: nil, device: nil))
        XCTAssertThrowsError(try LocationRequest(action: "set", points: ["1,2", "3,4"], speed: nil, interval: nil, distance: nil, device: nil))
        XCTAssertThrowsError(try LocationRequest(action: "clear", points: ["1,2"], speed: nil, interval: nil, distance: nil, device: nil))
        XCTAssertThrowsError(try LocationRequest(action: "set", points: ["north"], speed: nil, interval: nil, distance: nil, device: nil))
        XCTAssertThrowsError(try LocationRequest(action: "teleport", points: [], speed: nil, interval: nil, distance: nil, device: nil))
        XCTAssertThrowsError(try LocationRequest(action: nil, points: ["1,2"], speed: nil, interval: nil, distance: nil, device: nil))
    }

    func testPermissionsTakeADecisionAndAPermission() throws {
        XCTAssertEqual(try PermissionsRequest(decision: nil, permission: nil, app: nil, device: nil).plan, .readAll)
        XCTAssertEqual(try PermissionsRequest(decision: "grant", permission: "camera", app: "com.example.app", device: nil).plan, .set(.grant, .camera))
        XCTAssertEqual(try PermissionsRequest(decision: "reset", permission: "all", app: nil, device: nil).plan, .resetAll)
        XCTAssertThrowsError(try PermissionsRequest(decision: "grant", permission: "all", app: nil, device: nil), "only reset takes all")
        XCTAssertThrowsError(try PermissionsRequest(decision: "grant", permission: nil, app: nil, device: nil))
        XCTAssertThrowsError(try PermissionsRequest(decision: "grant", permission: "teleportation", app: nil, device: nil))
        XCTAssertThrowsError(try PermissionsRequest(decision: "maybe", permission: "camera", app: nil, device: nil))
        XCTAssertThrowsError(try PermissionsRequest(decision: nil, permission: "camera", app: nil, device: nil))
    }

    func testTheKeychainPairsItsActionWithAFile() throws {
        XCTAssertEqual(try KeychainRequest(action: "add-cert", file: "client.cer", device: nil).file, "client.cer")
        XCTAssertEqual(try KeychainRequest(action: "RESET", file: nil, device: nil).action, .reset)
        XCTAssertThrowsError(try KeychainRequest(action: "add-cert", file: nil, device: nil))
        XCTAssertThrowsError(try KeychainRequest(action: "add-root-cert", file: "ca.pem", device: nil), "a proxy installs its own root certificate")
        XCTAssertThrowsError(try KeychainRequest(action: "reset", file: "ca.pem", device: nil))
        XCTAssertThrowsError(try KeychainRequest(action: "wipe", file: nil, device: nil))
    }

    func testTheCameraTakesAFileTheWebcamOffOrNothing() throws {
        XCTAssertEqual(try CameraRequest(source: nil, camera: nil, device: nil).plan, .show)
        XCTAssertEqual(try CameraRequest(source: "fixtures/code.png", camera: nil, device: nil).plan, .file("fixtures/code.png"))
        XCTAssertEqual(try CameraRequest(source: "off", camera: nil, device: nil).plan, .off)
        XCTAssertEqual(try CameraRequest(source: "env", camera: nil, device: nil).plan, .environment)
        XCTAssertEqual(try CameraRequest(source: "webcam", camera: "iPhone", device: nil).plan, .webcam(camera: "iPhone"))
        XCTAssertThrowsError(try CameraRequest(source: "code.png", camera: "iPhone", device: nil), "`camera` goes with webcam")
        XCTAssertThrowsError(try CameraRequest(source: nil, camera: "iPhone", device: nil))
    }

    func testTheNetworkConditionReadsListsOrChanges() {
        XCTAssertTrue(NetworkConditionToolRequest(profile: nil).isRead)
        XCTAssertTrue(NetworkConditionToolRequest(profile: "list").listsProfiles)
        XCTAssertFalse(NetworkConditionToolRequest(profile: nil, down: 512).isRead, "a number alone is a custom condition")
        XCTAssertEqual(NetworkConditionToolRequest(profile: nil, down: 512).wire.profile, "custom")
        XCTAssertEqual(NetworkConditionToolRequest(profile: "3g", delay: 800, relaunch: true).wire.relaunch, true)
    }

    func testTheAppIsTheOneNamedElseTheProjects() throws {
        XCTAssertEqual(try DeviceSettingsSupport.configuredApp("com.example.other", project: project()), "com.example.other")
        XCTAssertEqual(try DeviceSettingsSupport.configuredApp(nil, project: project()), "com.example.App")
        XCTAssertEqual(try DeviceSettingsSupport.configuredApp("", project: project()), "com.example.App")
        XCTAssertThrowsError(try DeviceSettingsSupport.configuredApp(nil, project: project(bundleId: nil)))
    }

    func testAPathStartsAtTheProjectUnlessAbsolute() {
        let project = project()
        XCTAssertEqual(DeviceSettingsSupport.fileURL("fixtures/a.png", project: project).path, "/tmp/example-project/fixtures/a.png")
        XCTAssertEqual(DeviceSettingsSupport.fileURL("/var/a.png", project: project).path, "/var/a.png")
        XCTAssertEqual(DeviceSettingsSupport.fileURL("~/a.png", project: project).path, NSHomeDirectory() + "/a.png")
    }
}
