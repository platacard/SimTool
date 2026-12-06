import Foundation
import XCTest
@testable import SimToolClient
import SimToolCore

/// What a failed step keeps of the screen: a short outline in its note, the
/// whole tree in its `-ax.txt`.
final class TestRunnerScreenTests: XCTestCase {
    /// A sheet over a screen: the screen's forty-odd elements come first
    /// breadth-first, the sheet's field and its text are deep down.
    private func sheetOverAScreen() -> AccessibilityTreePayload {
        let background = (0 ..< 45).map { AccessibilityNode(id: "b\($0)", accessibilityIdentifier: "Row-\($0)", type: "Cell") }
        let field = AccessibilityNode(id: "f", accessibilityIdentifier: "Sheet-PhoneField", type: "Group", children: [
            AccessibilityNode(id: "c", type: "Other", children: [
                AccessibilityNode(id: "t", accessibilityIdentifier: "Caption", label: "+1 415 555 0100", type: "StaticText"),
            ]),
        ])
        let sheet = AccessibilityNode(id: "s", accessibilityIdentifier: "Sheet", type: "Group", children: [
            AccessibilityNode(id: "w", type: "Other", children: [field]),
        ])
        return AccessibilityTreePayload(roots: [
            AccessibilityNode(id: "app", label: "Example", type: "Application", children: background + [sheet]),
        ])
    }

    func testTheNoteIsAnOutline() {
        let outline = TestRunner.summary(of: sheetOverAScreen(), limit: 40)
        XCTAssertEqual(outline.count, 40)
        XCTAssertEqual(outline.first, "Application label=Example")
        XCTAssertFalse(outline.contains { $0.contains("415") }, "forty elements are the screen's, not the sheet's")
    }

    func testTheFileKeepsEveryElementUnderItsParent() {
        let dump = TestRunner.dump(of: sheetOverAScreen())
        XCTAssertEqual(dump.count, 1 + 45 + 3, "every element with something to show, and nothing else")
        XCTAssertEqual(Array(dump.suffix(3)), [
            "  Group id=Sheet",
            "    Group id=Sheet-PhoneField",
            "      StaticText id=Caption label=+1 415 555 0100",
        ], "a node with nothing to show adds no depth")
    }
}
