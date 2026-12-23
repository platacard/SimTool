import CryptoKit
import Foundation
import XCTest
@testable import SimToolCore

final class MCPSkillTests: XCTestCase {
    /// A client parses the file's frontmatter itself and refuses a skill whose
    /// entry says anything else, so every bundled one must get this far.
    func testEveryBundledSkillCanBeServed() throws {
        for skill in AgentSkill.all {
            let served = try MCPSkill(skill)
            XCTAssertEqual(served.uri, "skill://\(skill.name)/SKILL.md")
            XCTAssertEqual(served.frontmatter["name"], .string(skill.name))
            XCTAssertLessThanOrEqual(served.description.count, 1024, "the Agent Skills format's limit")

            let entry = try XCTUnwrap(served.entry.objectValue)
            XCTAssertEqual(entry["frontmatter"], .object(served.frontmatter))
            let files = try XCTUnwrap(entry["resources"]?.arrayValue)
            XCTAssertEqual(files.count, 1)
            let bytes = Data(skill.markdown.utf8)
            XCTAssertEqual(files.first?.objectValue?["uri"], .string(served.uri))
            XCTAssertEqual(files.first?.objectValue?["size"], .number(Double(bytes.count)))
            XCTAssertEqual(
                files.first?.objectValue?["digest"],
                .string("sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
            )
        }
    }

    func testFrontmatterKeepsStringsAndLists() throws {
        let object = try MCPSkill.frontmatter(of: """
            ---
            name: a-skill
            description: 'Answers: "yes", and more'
            argument-hint: [a report, or a path]
            metadata:
              author: someone
            ---
            # Body
            ---
            not: frontmatter
            """)
        XCTAssertEqual(object, [
            "name": .string("a-skill"),
            "description": .string(#"Answers: "yes", and more"#),
            "argument-hint": .array([.string("a report"), .string("or a path")]),
            "metadata": .object(["author": .string("someone")]),
        ])
    }

    func testASkillAClientCouldNotLoadIsRefused() {
        let refused: [(String, String)] = [
            ("name: s\ndescription: a: b", "is not YAML"),
            ("name: s\ndescription: yes", "put it in quotes"),
            ("name: s\ndescription: 2026-07-28", "put it in quotes"),
            ("name: other\ndescription: d", "must have `name: s`"),
            ("name: s", "has no `description`"),
            ("- name", "not a YAML mapping"),
        ]
        for (yaml, reason) in refused {
            XCTAssertThrowsError(try MCPSkill(AgentSkill(name: "s", markdown: "---\n\(yaml)\n---\nBody\n")), yaml) { error in
                XCTAssertTrue("\((error as? SimToolError)?.message ?? "")".contains(reason), "\(yaml): \(error)")
            }
        }
        XCTAssertThrowsError(try MCPSkill(AgentSkill(name: "s", markdown: "# No frontmatter\n")))
    }
}
