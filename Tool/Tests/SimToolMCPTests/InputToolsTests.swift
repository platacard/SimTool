import Foundation
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

/// The input tools' calls read into requests — defaults, checks and schemas,
/// with no simulator.
final class InputToolsTests: XCTestCase {
    private let project = ProjectContext(directory: FileManager.default.temporaryDirectory)

    private func tool(_ name: String) throws -> MCPToolDefinition {
        try XCTUnwrap(InputTools.all.first { $0.name == name }, name)
    }

    private func request(_ name: String, _ given: [String: JSONValue]) throws -> InputRequest {
        try InputTools.request(for: name, try MCPArguments(given, for: try tool(name)))
    }

    private func properties(_ name: String) throws -> [String: JSONValue] {
        try tool(name).tool(project: project, waitBudget: 45).inputSchema.objectValue?["properties"]?.objectValue ?? [:]
    }

    private func required(_ name: String) throws -> [String] {
        try tool(name).tool(project: project, waitBudget: 45).inputSchema.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    func testEveryInputToolIsDeclaredAndTheExtendedOnesWaitForAllTools() throws {
        let core = ["input_tap", "input_long_press", "input_type", "input_paste", "input_swipe", "input_scroll", "input_button", "input_keyboard", "tap_and_wait"]
        let extended = ["input_fling", "input_drag", "input_pose", "input_rotate"]
        for name in core { XCTAssertEqual(try tool(name).exposure, .core, name) }
        for name in extended { XCTAssertEqual(try tool(name).exposure, .extended, name) }
        XCTAssertEqual(Set(InputTools.all.map(\.name)).count, InputTools.all.count)
    }

    func testTheRegistryServesThemInPlaceOfTheBridgedOnes() {
        let served = Set(MCPToolRegistry.definitions(legacy: [], allTools: true).map(\.name))
        for name in ["input_tap", "input_rotate", "tap_and_wait", "ax_tree", "ax_find", "ax_wait", "screenshot"] {
            XCTAssertTrue(served.contains(name), name)
        }
    }

    func testTheSchemasKeepTheirParameters() throws {
        XCTAssertEqual(Set(try properties("input_tap").keys), ["device", "x", "y", "id", "label"])
        XCTAssertEqual(Set(try properties("input_long_press").keys), ["device", "x", "y", "id", "label", "duration"])
        XCTAssertEqual(Set(try properties("input_swipe").keys), ["device", "startX", "startY", "endX", "endY", "duration", "velocity", "hold"])
        XCTAssertEqual(Set(try properties("input_scroll").keys), ["device", "direction", "distance", "x", "y"])
        XCTAssertEqual(Set(try properties("input_paste").keys), ["device", "text", "image"])
        XCTAssertEqual(Set(try properties("input_fling").keys), ["device", "direction", "speed", "x", "y"])
        XCTAssertEqual(Set(try properties("input_drag").keys), ["device", "startX", "startY", "endX", "endY", "press", "velocity", "hold"])
        XCTAssertEqual(Set(try properties("tap_and_wait").keys), ["device", "id", "label", "x", "y", "waitId", "waitLabel", "waitText", "gone", "timeout"])
        XCTAssertEqual(try required("input_swipe"), ["startX", "startY", "endX", "endY"])
        XCTAssertEqual(try required("input_scroll"), ["direction"])
        XCTAssertEqual(try required("input_type"), ["text"])
        XCTAssertEqual(try required("input_button"), ["name"])
        XCTAssertEqual(try required("input_keyboard"), ["action"])
        XCTAssertEqual(try required("input_tap"), [])
        XCTAssertEqual(try required("input_rotate"), [])
    }

    func testTheSchemaDefaultsAreTheCommandLinesOwn() throws {
        XCTAssertEqual(try properties("input_long_press")["duration"]?.objectValue?["default"], .number(1))
        XCTAssertEqual(try properties("input_fling")["speed"]?.objectValue?["default"], .string("normal"))
        XCTAssertNil(try properties("input_swipe")["hold"]?.objectValue?["default"], "the swipe's own 0.25 s is the gesture's")
        XCTAssertEqual(try properties("input_scroll")["direction"]?.objectValue?["enum"], .array(["up", "down", "left", "right"].map { .string($0) }))
        XCTAssertEqual(try properties("input_keyboard")["action"]?.objectValue?["enum"], .array(["show", "hide", "toggle"].map { .string($0) }))
    }

    func testALongPressLastsASecondUnlessToldOtherwise() throws {
        XCTAssertEqual(try request("input_long_press", ["label": "Row"]).action, .longPress(x: nil, y: nil, id: nil, label: "Row", duration: 1))
        XCTAssertEqual(try request("input_long_press", ["x": 1, "y": 2, "duration": 2.5]).action, .longPress(x: 1, y: 2, id: nil, label: nil, duration: 2.5))
    }

    func testATapTakesAPointOrATargetAndTheDevice() throws {
        let tap = try request("input_tap", ["x": 10, "y": 20, "device": "iPhone 16"])
        XCTAssertEqual(tap.device, "iPhone 16")
        XCTAssertEqual(tap.action, .tap(x: 10, y: 20, id: nil, label: nil))
        XCTAssertEqual(try request("input_tap", ["id": "go"]).action, .tap(x: nil, y: nil, id: "go", label: nil))
    }

    func testASwipeTakesADurationOrAVelocityNotBoth() throws {
        XCTAssertThrowsError(try request("input_swipe", ["startX": 1, "startY": 2, "endX": 3, "endY": 4, "duration": 1, "velocity": 300]))
        XCTAssertEqual(
            try request("input_swipe", ["startX": 1, "startY": 2, "endX": 3, "endY": 4, "velocity": 300]).action,
            .swipe(startX: 1, startY: 2, endX: 3, endY: 4, duration: nil, velocity: 300, hold: nil)
        )
    }

    func testAMissingCoordinateIsNamed() throws {
        XCTAssertThrowsError(try MCPArguments(["startX": 1], for: tool("input_swipe"))) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("startY"))
        }
    }

    func testAPasteNeedsTextOrAnImage() throws {
        XCTAssertThrowsError(try request("input_paste", [:]))
        XCTAssertThrowsError(try request("input_paste", ["text": "a", "image": "a.png"]))
        XCTAssertEqual(try request("input_paste", ["text": "Привет"]).action, .paste(text: "Привет", image: nil))
        XCTAssertEqual(try request("input_paste", ["image": "a.png"]).action, .paste(text: nil, image: "a.png"))
    }

    func testAFlingTakesAWordOrANumberForItsSpeed() throws {
        XCTAssertEqual(try request("input_fling", ["direction": "up"]).action, .fling(direction: .up, velocity: FlingSpeed.normal, x: nil, y: nil))
        XCTAssertEqual(try request("input_fling", ["direction": "left", "speed": "fast"]).action, .fling(direction: .left, velocity: FlingSpeed.fast, x: nil, y: nil))
        XCTAssertEqual(try request("input_fling", ["direction": "down", "speed": "900"]).action, .fling(direction: .down, velocity: 900, x: nil, y: nil))
        XCTAssertThrowsError(try request("input_fling", ["direction": "up", "speed": "warp"]))
        XCTAssertThrowsError(try request("input_fling", ["direction": "sideways"]))
    }

    func testAScrollReadsItsDirection() throws {
        XCTAssertEqual(try request("input_scroll", ["direction": "up", "distance": 300]).action, .scroll(direction: .up, distance: 300, x: nil, y: nil))
        XCTAssertThrowsError(try request("input_scroll", [:]))
    }

    func testAKeyboardActionIsShowHideOrToggle() throws {
        XCTAssertEqual(try request("input_keyboard", ["action": "hide"]).action, .keyboard(.hide))
        XCTAssertThrowsError(try request("input_keyboard", ["action": "open"]))
    }

    func testAPoseAndARotationMayBeLeftOutToReadThem() throws {
        XCTAssertEqual(try request("input_pose", [:]).action, .pose(nil))
        XCTAssertEqual(try request("input_pose", ["pose": "book"]).action, .pose("book"))
        XCTAssertThrowsError(try request("input_pose", ["pose": "sideways"]))
        XCTAssertEqual(try request("input_rotate", [:]).action, .rotate(nil))
        XCTAssertEqual(try request("input_rotate", ["orientation": "left"]).action, .rotate("left"))
    }

    func testADragTakesItsOwnTimings() throws {
        XCTAssertEqual(
            try request("input_drag", ["startX": 1, "startY": 2, "endX": 3, "endY": 4, "press": 1, "hold": 0]).action,
            .drag(startX: 1, startY: 2, endX: 3, endY: 4, press: 1, velocity: nil, hold: 0)
        )
    }

    func testTapAndWaitNeedsSomethingToWaitFor() throws {
        func build(_ given: [String: JSONValue]) throws -> TapAndWaitRequest {
            try InputTools.tapAndWaitRequest(try MCPArguments(given, for: try tool("tap_and_wait")))
        }
        XCTAssertThrowsError(try build(["label": "Next"]))
        let request = try build(["label": "Next", "waitText": "Save", "gone": true, "timeout": 3])
        XCTAssertEqual(request.label, "Next")
        XCTAssertEqual(request.wait, ElementTarget(text: "Save"))
        XCTAssertTrue(request.gone)
        XCTAssertEqual(request.timeout, 3)
    }

    func testAxWaitNeedsAnElement() throws {
        let wait = try XCTUnwrap(ScreenTools.all.first { $0.name == "ax_wait" })
        XCTAssertThrowsError(try ScreenTools.waitRequest(try MCPArguments([:], for: wait)))
        let request = try ScreenTools.waitRequest(try MCPArguments(["label": "Done", "timeout": 4], for: wait))
        XCTAssertEqual(request.target, ElementTarget(label: "Done"))
        XCTAssertFalse(request.gone)
    }
}
