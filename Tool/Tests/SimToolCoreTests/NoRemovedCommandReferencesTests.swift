import Foundation
import XCTest

/// The binary has two commands, `mcp` and `serve`; every other `simtool <name>`
/// stopped existing when the command line went away (their jobs are MCP tools
/// and viewer routes now). A source comment, a hint a person reads, the viewer,
/// a doc or a skill that still tells someone to type one misleads them, so the
/// published tree is scanned for them. `simtool mcp`, `simtool serve`,
/// `simtool --version` and `simtool --help` are not in the pattern; the hidden
/// `reap --watch` and `duo-render` the binary starts of itself never take a
/// `simtool` before them in prose.
final class NoRemovedCommandReferencesTests: XCTestCase {
    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // SimToolCoreTests/
        .deletingLastPathComponent()  // Tests/
        .deletingLastPathComponent()  // Tool/
        .deletingLastPathComponent()  // repository root

    private static let removed = [
        "input", "ax", "app", "test", "mock", "network", "logs", "device", "ui", "debug", "biometrics",
        "push", "status-bar", "location", "settings", "permissions", "keychain", "camera", "doctor",
        "devices", "sessions", "status", "kill", "ps", "run", "init", "open", "checksum", "axe",
        // Never released: the proxy's commands, before the command line went away.
        "proxy",
    ]

    /// What is scanned: the sources, the viewer, the docs and the skills.
    private static let scanned = ["Tool/Sources", "web", "docs", "skills", "README.md"]
    private static let textExtensions: Set<String> = ["swift", "js", "html", "css", "md", "json", "yml", "yaml", "txt", "sh", "rb", "template"]

    private func hits(under paths: [String]) throws -> [String] {
        let pattern = try NSRegularExpression(pattern: "simtool (" + Self.removed.joined(separator: "|") + ")\\b")
        var found: [String] = []
        for path in paths {
            let url = Self.repositoryRoot.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            var files: [URL] = []
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if isDirectory.boolValue {
                let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
                while let next = walker?.nextObject() as? URL { files.append(next) }
            } else {
                files = [url]
            }
            for file in files where Self.textExtensions.contains(file.pathExtension) {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    let line = String(line)
                    let range = NSRange(line.startIndex..., in: line)
                    guard let match = pattern.firstMatch(in: line, range: range), let found_ = Range(match.range, in: line) else { continue }
                    let relative = file.path.replacingOccurrences(of: Self.repositoryRoot.path + "/", with: "")
                    found.append("\(relative):\(index + 1): \(line[found_])")
                }
            }
        }
        return found
    }

    private func requireCheckout() throws {
        guard FileManager.default.fileExists(atPath: Self.repositoryRoot.appendingPathComponent("Tool/Sources").path) else {
            throw XCTSkip("building outside a checkout")
        }
    }

    func testTheSourcesAndTheViewerNameNoRemovedCommand() throws {
        try requireCheckout()
        let found = try hits(under: ["Tool/Sources", "web"])
        XCTAssertTrue(found.isEmpty, "a removed command is still named:\n" + found.joined(separator: "\n"))
    }

    func testTheDocsTheSkillsAndTheReadmeNameNoRemovedCommand() throws {
        try requireCheckout()
        let found = try hits(under: ["docs", "skills", "README.md"])
        XCTAssertTrue(found.isEmpty, "a removed command is still named:\n" + found.joined(separator: "\n"))
    }

    func testThePatternCatchesWhatItIsFor() throws {
        let pattern = try NSRegularExpression(pattern: "simtool (" + Self.removed.joined(separator: "|") + ")\\b")
        func matches(_ text: String) -> Bool {
            pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
        XCTAssertTrue(matches("run `simtool input tap`"))
        XCTAssertTrue(matches("simtool test run a.yml"))
        XCTAssertTrue(matches("simtool app launch"))
        XCTAssertFalse(matches("simtool mcp --list-tools"))
        XCTAssertFalse(matches("simtool serve --web"))
        XCTAssertFalse(matches("simtool --version"))
        XCTAssertFalse(matches("simtool inputs"), "a word boundary, not a prefix")
    }
}
