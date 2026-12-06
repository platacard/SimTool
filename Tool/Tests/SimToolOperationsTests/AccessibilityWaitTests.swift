import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore

/// Waiting for an element, and for what a tap brings — against a screen
/// the test drives, with no simulator.
final class AccessibilityWaitTests: XCTestCase {
    /// A screen that shows `current` until a tap moves it on to `afterTap`.
    private final class FakeScreen: @unchecked Sendable {
        private let lock = NSLock()
        private var current: [AccessibilityFlatNode]
        private var afterTap: [AccessibilityFlatNode]?

        init(_ nodes: [AccessibilityFlatNode], afterTap: [AccessibilityFlatNode]?) {
            current = nodes
            self.afterTap = afterTap
        }

        var reader: ScreenReader {
            { [self] in
                lock.lock()
                defer { lock.unlock() }
                return current
            }
        }

        func tap() -> CommandResultPayload {
            lock.lock()
            defer { lock.unlock() }
            if let afterTap { current = afterTap }
            return CommandResultPayload(ok: true, stdout: "", stderr: "")
        }
    }

    private let title = AccessibilityFlatNode(label: "Save", type: "StaticText", depth: 1, frame: [10, 10, 50, 20])
    private let button = AccessibilityFlatNode(label: "Save", type: "Button", depth: 1, frame: [10, 500, 80, 44])

    private func tapAndWait(_ screen: FakeScreen, target: ElementTarget, gone: Bool = false, timeout: Double) async throws -> WaitResult {
        try await AccessibilityOperations.tapAndWait(
            wait: target, gone: gone, timeout: timeout, budget: 5, read: screen.reader, pollInterval: .milliseconds(50)
        ) {
            screen.tap()
        }
    }

    func testTapAndWaitWaitsForWhatTheTapBrought() async throws {
        // "Save" is on the screen the tap leaves; the wait is for the one it brings.
        let screen = FakeScreen([title], afterTap: [title, button])
        let brought = try await tapAndWait(screen, target: ElementTarget(text: "Save"), timeout: 3)
        XCTAssertFalse(brought.isError, "\(brought)")
        XCTAssertEqual(brought.payload.node?.type, "Button")
        XCTAssertEqual(brought.payload.found, true)
        XCTAssertEqual(brought.payload.tap?.ok, true, "the tap's answer rides along")
    }

    func testATapThatChangesNothingDoesNotPassForOneThatDid() async throws {
        let screen = FakeScreen([title], afterTap: nil)
        let unchanged = try await tapAndWait(screen, target: ElementTarget(text: "Save"), timeout: 1)
        XCTAssertTrue(unchanged.isError)
        XCTAssertEqual(unchanged.payload.found, false)
        XCTAssertTrue(unchanged.payload.message?.contains("before the tap") == true, "\(unchanged.payload)")
        XCTAssertNotNil(unchanged.payload.tap)
    }

    func testAFormattedNumbersNoBreakSpacesReadAsTypedOnes() async throws {
        let number = AccessibilityFlatNode(label: "+1\u{00A0}415\u{202F}555 0100", type: "StaticText", depth: 1, frame: [40, 360, 142, 20])
        let screen = FakeScreen([], afterTap: [number])
        let found = try await tapAndWait(screen, target: ElementTarget(label: "+1 415 555 0100"), timeout: 3)
        XCTAssertFalse(found.isError, "\(found)")
    }

    func testTheSameTextAtAnotherPlaceIsAnotherElement() async throws {
        let moved = AccessibilityFlatNode(label: "Save", type: "StaticText", depth: 1, frame: [10, 300, 50, 20])
        let screen = FakeScreen([title], afterTap: [moved])
        let found = try await tapAndWait(screen, target: ElementTarget(label: "Save"), timeout: 3)
        XCTAssertFalse(found.isError, "\(found)")
        XCTAssertEqual(found.payload.node?.frame, [10, 300, 50, 20])
    }

    func testAnElementAlreadyThereIsFoundByAWaitAtOnce() async throws {
        let screen = FakeScreen([title, button], afterTap: nil)
        let found = try await AccessibilityOperations.waitFor(ElementTarget(label: "Save"), gone: false, timeout: 1, budget: 5, read: screen.reader)
        XCTAssertFalse(found.isError)
        XCTAssertEqual(found.payload.node?.type, "StaticText", "the first match")
    }

    func testAWaitForAnElementToGoSeesItGo() async throws {
        let screen = FakeScreen([title], afterTap: [])
        let gone = try await tapAndWait(screen, target: ElementTarget(label: "Save"), gone: true, timeout: 3)
        XCTAssertFalse(gone.isError, "\(gone)")
        XCTAssertEqual(gone.payload.gone, true)
        XCTAssertNil(gone.payload.found)
    }

    func testAnElementThatStaysIsReportedWithWhatIsOnScreen() async throws {
        let screen = FakeScreen([title], afterTap: nil)
        let stayed = try await AccessibilityOperations.waitFor(ElementTarget(label: "Save"), gone: true, timeout: 0.2, budget: 5, read: screen.reader, pollInterval: .milliseconds(50))
        XCTAssertTrue(stayed.isError)
        XCTAssertEqual(stayed.payload.gone, false)
        XCTAssertTrue(stayed.payload.message?.contains("still on screen") == true)
        XCTAssertEqual(stayed.payload.onScreen, ["label=Save"])

        let missing = try await AccessibilityOperations.waitFor(ElementTarget(id: "nope"), gone: false, timeout: 0.2, budget: 5, read: screen.reader, pollInterval: .milliseconds(50))
        XCTAssertTrue(missing.isError)
        XCTAssertTrue(missing.payload.message?.contains("not on screen") == true)
    }

    func testTheWaitIsAtMostTheBudget() async throws {
        let screen = FakeScreen([], afterTap: nil)
        let started = Date()
        let result = try await AccessibilityOperations.waitFor(ElementTarget(text: "x"), gone: false, timeout: 60, budget: 0.3, read: screen.reader, pollInterval: .milliseconds(50))
        XCTAssertTrue(result.isError)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testACancelledWaitStops() async throws {
        let screen = FakeScreen([], afterTap: nil)
        let waiting = Task {
            try await AccessibilityOperations.waitFor(ElementTarget(text: "x"), gone: false, timeout: 30, budget: 45, read: screen.reader, pollInterval: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(100))
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("it was cancelled")
        } catch is CancellationError {}
    }

    func testTheElementMustBeNamed() {
        XCTAssertThrowsError(try WaitRequest(device: nil, target: ElementTarget())) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("Name the element"))
        }
        XCTAssertThrowsError(try TapAndWaitRequest(device: nil, x: 1, y: 2, id: nil, label: nil, wait: ElementTarget())) { error in
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("`waitId`"))
        }
        XCTAssertNoThrow(try WaitRequest(device: nil, target: ElementTarget(text: "Done")))
    }

    func testTheAnswerKeepsItsShape() throws {
        let found = WaitPayload(found: true, node: button, elapsedSeconds: 0.3)
        let object = try JSONDecoder().decode(JSONValue.self, from: JSON.compactEncoder.encode(found)).objectValue
        XCTAssertEqual(Set((object ?? [:]).keys), ["found", "node", "elapsedSeconds"])
        let failed = WaitPayload(found: false, message: "m", onScreen: [])
        let failedObject = try JSONDecoder().decode(JSONValue.self, from: JSON.compactEncoder.encode(failed)).objectValue
        XCTAssertEqual(Set((failedObject ?? [:]).keys), ["found", "message", "onScreen"])
    }
}
