import Foundation
import XCTest
@testable import SimToolCore

/// A formatted number on screen spaces its groups with U+00A0 or U+202F; a
/// test, a tap or a search names it with the space a person types.
final class AccessibilityTextTests: XCTestCase {
    private let shown = "+1\u{00A0}415\u{00A0}555\u{202F}0100"
    private let typed = "+1 415 555 0100"

    func testEverySpaceReadsAsAPlainOne() {
        XCTAssertEqual(AccessibilityText.normalized(shown), typed)
        XCTAssertEqual(AccessibilityText.normalized("Total:\u{2009}12"), "Total: 12")
        XCTAssertEqual(AccessibilityText.normalized(typed), typed)
        XCTAssertEqual(AccessibilityText.normalized("a\u{200B}b"), "a\u{200B}b", "a zero-width space is not a space one reads")
    }

    func testALabelMatchesSpacesAsideAndNothingElse() {
        XCTAssertTrue(AccessibilityText.equals(shown, typed))
        XCTAssertTrue(AccessibilityText.equals(typed, typed))
        XCTAssertFalse(AccessibilityText.equals(shown, "+1 415 555"), "a label is the whole text")
        XCTAssertFalse(AccessibilityText.equals("Save", "save"), "and its case")
        XCTAssertFalse(AccessibilityText.equals(nil, typed))
        XCTAssertTrue(AccessibilityText.contains(shown, "555 0100"))
        XCTAssertTrue(AccessibilityText.contains("Phone NUMBER", "number"))
    }

    func testATestsTargetsFindAFormattedNumber() {
        let node = AccessibilityNode(id: "n", accessibilityIdentifier: "Phone-Value", label: shown, type: "StaticText")
        XCTAssertTrue(TestTarget(kind: .label, query: typed).matches(node))
        XCTAssertTrue(TestTarget(kind: .text, query: "555 0100").matches(node))
        XCTAssertFalse(TestTarget(kind: .label, query: "555 0100").matches(node))
    }

    func testAXFindFindsAFormattedNumber() throws {
        let tree = AccessibilityTreePayload(roots: [
            AccessibilityNode(id: "root", type: "Application", children: [
                AccessibilityNode(id: "n", label: shown, type: "StaticText"),
            ]),
        ])
        let found = try SimulatorAccessibilityClient.findNodes(needle: "415 555", in: tree)
        XCTAssertEqual(found.matches.map(\.node.id), ["n"])
    }
}
