import Foundation
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

/// The device and diagnostics tools: their schemas as the bridged tools had
/// them, and how a call's arguments become a request — no simulator needed.
final class DeviceToolsTests: XCTestCase {
    private let project = ProjectContext(
        config: ProjectConfig(simulator: "iPhone 16 Pro", bundleId: "com.example.App", build: ProjectConfig.Build(scheme: "App")),
        directory: FileManager.default.temporaryDirectory
    )

    private func arguments(_ values: [String: JSONValue], defaults: [String: JSONValue] = [:]) -> MCPArguments {
        MCPArguments(tool: "t", values: values, defaults: defaults)
    }

    private func definition(_ name: String) throws -> MCPToolDefinition {
        try XCTUnwrap((DeviceTools.all + DiagnosticsTools.all).first { $0.name == name }, name)
    }

    private func parameters(_ name: String) throws -> [String: JSONValue] {
        try definition(name).tool(project: project, waitBudget: 45).inputSchema.objectValue?["properties"]?.objectValue ?? [:]
    }

    // MARK: - the catalog

    func testTheToolsAreTheOnesTheBridgeServed() {
        let names = Set((DeviceTools.all + DiagnosticsTools.all).map(\.name))
        XCTAssertEqual(names, ["ui", "debug", "biometrics", "push", "status_bar", "location", "settings", "permissions", "keychain", "camera", "network_condition", "device_slim", "doctor", "ps", "kill", "reap"])
        XCTAssertFalse(names.contains("status"), "dropped")
        XCTAssertFalse(names.contains("axe"), "dropped")
    }

    func testDoctorIsInTheDefaultSetAndTheRestAreExtended() throws {
        for tool in DeviceTools.all + DiagnosticsTools.all {
            XCTAssertEqual(tool.exposure, tool.name == "doctor" ? .core : .extended, tool.name)
        }
        XCTAssertEqual(Set(try parameters("doctor").keys), ["device"], "doctor gains the device parameter")
    }

    func testEveryParameterKeepsItsOldNameAndKind() throws {
        let expected: [String: [String: String]] = [
            "ui": ["setting": "string", "value": "string", "device": "string"],
            "debug": ["option": "string", "state": "string", "device": "string"],
            "biometrics": ["action": "string", "device": "string"],
            "push": ["file": "string", "payload": "anyOf", "alert": "string", "app": "string", "device": "string"],
            "status_bar": ["preset": "string", "time": "string", "dataNetwork": "string", "wifiMode": "string", "wifiBars": "integer", "cellularMode": "string", "cellularBars": "integer", "operatorName": "string", "batteryState": "string", "batteryLevel": "integer", "device": "string"],
            "location": ["action": "string", "points": "array", "speed": "number", "interval": "number", "distance": "number", "device": "string"],
            "settings": ["device": "string"],
            "permissions": ["decision": "string", "permission": "string", "app": "string", "device": "string"],
            "keychain": ["action": "string", "file": "string", "device": "string"],
            "camera": ["source": "string", "camera": "string", "device": "string"],
            "network_condition": ["profile": "string", "down": "number", "up": "number", "delay": "number", "downDelay": "number", "upDelay": "number", "loss": "number", "relaunch": "boolean", "device": "string"],
            "device_slim": ["device": "string", "keep": "array", "all": "boolean", "off": "boolean", "status": "boolean", "waitSeconds": "number"],
            "ps": [:],
            "kill": ["sessionId": "string", "orphans": "boolean"],
            "reap": ["all": "boolean", "dryRun": "boolean"],
        ]
        for (name, kinds) in expected {
            let found = try parameters(name)
            XCTAssertEqual(Set(found.keys), Set(kinds.keys), name)
            for (key, kind) in kinds {
                if kind == "anyOf" {
                    XCTAssertNotNil(found[key]?.objectValue?["anyOf"], "\(name).\(key)")
                } else {
                    XCTAssertEqual(found[key]?.objectValue?["type"]?.stringValue, kind, "\(name).\(key)")
                }
            }
        }
    }

    func testPushTakesTheFileAsAStringAndThePayloadAsAnObjectOrText() throws {
        let found = try parameters("push")
        XCTAssertEqual(found["file"]?.objectValue?["type"]?.stringValue, "string")
        XCTAssertNotNil(found["payload"]?.objectValue?["anyOf"], "an object, an array or text")
    }

    func testOnlyKeychainRequiresAnything() throws {
        for tool in DeviceTools.all + DiagnosticsTools.all {
            let required = tool.tool(project: project, waitBudget: 45).inputSchema.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            XCTAssertEqual(required, tool.name == "keychain" ? ["action"] : [], tool.name)
        }
    }

    func testDeviceSlimRunsAsAJobAndTheRestDoNot() throws {
        for tool in DeviceTools.all + DiagnosticsTools.all {
            XCTAssertEqual(tool.longRunning, tool.name == "device_slim", tool.name)
        }
    }

    func testTheDeviceFollowsTheProjectAndNoTextNamesACommandLine() throws {
        for tool in DeviceTools.all.filter({ $0.parameters.contains { $0.name == "device" } }) where tool.name != "doctor" {
            let device = try XCTUnwrap(try parameters(tool.name)["device"]?.objectValue?["description"]?.stringValue)
            XCTAssertTrue(device.contains("This project's: iPhone 16 Pro."), tool.name)
        }
        let app = try XCTUnwrap(try parameters("push")["app"]?.objectValue?["description"]?.stringValue)
        XCTAssertTrue(app.contains("com.example.App"), app)
        for tool in DeviceTools.all + DiagnosticsTools.all {
            let described = tool.tool(project: project, waitBudget: 45).description
            XCTAssertFalse(described.contains("--"), "\(tool.name): \(described)")
            XCTAssertFalse(described.contains("simtool "), "\(tool.name): \(described)")
        }
    }

    // MARK: - requests

    func testUIAndDebugRequestsReadTheirArguments() throws {
        let read = try DeviceTools.uiRequest(from: arguments(["setting": .string("appearance")]))
        XCTAssertEqual(read.plan, .readPart(.appearance, name: "appearance"))
        let change = try DeviceTools.uiRequest(from: arguments(["setting": .string("text-size"), "value": .string("ax2"), "device": .string("iPhone 17")]))
        XCTAssertEqual(change.device, "iPhone 17")
        XCTAssertEqual(try DeviceTools.debugRequest(from: arguments([:])).plan, .readAll)
    }

    func testAPushIsExactlyOnePayloadAndAnObjectIsText() throws {
        XCTAssertThrowsError(try DeviceTools.pushRequest(from: arguments([:])))
        XCTAssertThrowsError(try DeviceTools.pushRequest(from: arguments(["file": .string("a.json"), "alert": .string("Hi")])))
        XCTAssertThrowsError(try DeviceTools.pushRequest(from: arguments(["file": .string("-")])), "stdin is refused")
        let object = try DeviceTools.pushRequest(from: arguments(["payload": .object(["aps": .object(["alert": .string("Hi")])])]))
        XCTAssertEqual(object.payload, #"{"aps":{"alert":"Hi"}}"#)
        let text = try DeviceTools.pushRequest(from: arguments(["payload": .string(#"{"aps":{}}"#)]))
        XCTAssertEqual(text.payload, #"{"aps":{}}"#)
    }

    func testTheStatusBarRequestReadsItsFields() throws {
        let request = try DeviceTools.statusBarRequest(from: arguments(["time": .string("9:41"), "batteryLevel": .number(20), "batteryState": .string("discharging")]))
        XCTAssertEqual(request.plan, .fields(SimulatorStatusBar(time: "9:41", batteryState: "discharging", batteryLevel: 20)))
        XCTAssertEqual(try DeviceTools.statusBarRequest(from: arguments(["preset": .string("clean")])).plan, .clean)
        XCTAssertThrowsError(try DeviceTools.statusBarRequest(from: arguments(["preset": .string("clear"), "time": .string("9:41")])))
        XCTAssertThrowsError(try DeviceTools.statusBarRequest(from: arguments(["wifiBars": .number(2.5)])), "a whole number")
    }

    func testTheOtherRequestsReadTheirArguments() throws {
        let route = try DeviceTools.locationRequest(from: arguments(["action": .string("route"), "points": .array([.string("1,2"), .string("3,4")]), "speed": .number(15)]))
        guard case .change(let control) = route.plan else { return XCTFail("a change") }
        XCTAssertEqual(control.location?.speed, 15)
        XCTAssertEqual(try DeviceTools.permissionsRequest(from: arguments(["decision": .string("grant"), "permission": .string("camera")])).plan, .set(.grant, .camera))
        XCTAssertEqual(try DeviceTools.keychainRequest(from: arguments(["action": .string("add-cert"), "file": .string("c.cer")])).file, "c.cer")
        XCTAssertThrowsError(try DeviceTools.keychainRequest(from: arguments(["action": .string("add-cert")])))
        XCTAssertThrowsError(try DeviceTools.cameraRequest(from: arguments(["source": .string("a.png"), "camera": .string("iPhone")])))
        let condition = DeviceTools.networkConditionRequest(from: arguments(["profile": .string("3g"), "delay": .number(800), "relaunch": .bool(true)]))
        XCTAssertEqual(condition.profile, "3g")
        XCTAssertEqual(condition.delay, 800)
        XCTAssertTrue(condition.relaunch)
        XCTAssertFalse(DeviceTools.networkConditionRequest(from: arguments([:])).relaunch)
    }

    func testTheSlimRequestKeepsItsRules() throws {
        XCTAssertEqual(try DeviceTools.slimRequest(from: arguments(["keep": .array([.string("siri")])])).slimming.keep, ["siri"])
        XCTAssertThrowsError(try DeviceTools.slimRequest(from: arguments(["status": .bool(true), "off": .bool(true)])))
        XCTAssertThrowsError(try DeviceTools.slimRequest(from: arguments(["off": .bool(true), "keep": .array([.string("siri")])])))
    }

    func testDiagnosticsRequestsReadTheirArguments() throws {
        XCTAssertEqual(DiagnosticsTools.doctorRequest(from: arguments(["device": .string("0000-ABC")])).device, "0000-ABC")
        XCTAssertNil(DiagnosticsTools.doctorRequest(from: arguments([:])).device)
        XCTAssertEqual(try DiagnosticsTools.killRequest(from: arguments(["orphans": .bool(true)])).plan, .orphans)
        XCTAssertEqual(try DiagnosticsTools.killRequest(from: arguments(["sessionId": .string("4242")])).plan, .pid(4242))
        XCTAssertThrowsError(try DiagnosticsTools.killRequest(from: arguments(["sessionId": .string("4242"), "orphans": .bool(true)])))
        XCTAssertEqual(DiagnosticsTools.reapRequest(from: arguments(["all": .bool(true), "dryRun": .bool(true)])), ReapRequest(all: true, dryRun: true))
        XCTAssertEqual(DiagnosticsTools.reapRequest(from: arguments([:])), ReapRequest())
    }

    func testCallsAreCheckedAgainstTheSchema() throws {
        let keychain = try definition("keychain")
        XCTAssertThrowsError(try MCPArguments([:], for: keychain), "action is required")
        XCTAssertThrowsError(try MCPArguments(["action": .string("reset"), "verbose": .bool(true)], for: keychain))
        XCTAssertNoThrow(try MCPArguments(["action": .string("reset")], for: keychain))
        let slim = try definition("device_slim")
        XCTAssertNoThrow(try MCPArguments(["keep": .string("siri,widgets"), "waitSeconds": .number(10)], for: slim))
    }
}
