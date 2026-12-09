import Foundation
import XCTest
@testable import SimToolCore

/// Lines the capture does not keep: which a rule covers, what the server's set
/// of rules counts and refuses, and `logs.mute` in the project's config.
final class LogMuteTests: XCTestCase {
    // MARK: - A rule

    func testARuleCoversALineWhenEveryFieldItNamesMatches() {
        let stream = LogMuteRule(category: "Network", contains: "stream received")
        XCTAssertTrue(stream.matches(line(subsystem: "com.example.app", category: "network", message: "Stream received message: Prices")))
        XCTAssertFalse(stream.matches(line(subsystem: "com.example.app", category: "Network", message: "Request finished")), "the text is not there")
        XCTAssertFalse(stream.matches(line(subsystem: "com.example.app", category: "NetworkCore", message: "Stream received")), "a category matches whole")
        XCTAssertFalse(stream.matches(line(subsystem: "com.example.app", category: nil, message: "Stream received")), "a line without the category")

        let subsystem = LogMuteRule(subsystem: "COM.EXAMPLE.APP")
        XCTAssertTrue(subsystem.matches(line(subsystem: "com.example.app", category: "UI", message: "anything")))
        XCTAssertFalse(subsystem.matches(line(subsystem: "com.example.app.widget", category: "UI", message: "anything")))
    }

    func testARuleThatNamesNothingCoversNothing() {
        let empty = LogMuteRule(subsystem: "", category: nil, contains: "")
        XCTAssertTrue(empty.isEmpty)
        XCTAssertNil(empty.subsystem, "an empty field is no field")
        XCTAssertFalse(empty.matches(line(subsystem: "com.example.app", category: "UI", message: "anything")))
    }

    func testAMuteIsWrittenFlatWithWhereItComesFrom() throws {
        let mute = LogMute(id: "m3", rule: LogMuteRule(category: "Network", contains: "Stream"), source: .server, mutedCount: 7)
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(mute), encoding: .utf8))
        XCTAssertTrue(json.contains(#""category":"Network""#) && json.contains(#""contains":"Stream""#) && json.contains(#""source":"server""#), json)
        XCTAssertFalse(json.contains("subsystem"), json)
        XCTAssertEqual(try JSONDecoder().decode(LogMute.self, from: Data(json.utf8)), mute)
    }

    // MARK: - The server's rules

    func testAMutedLineCountsForTheFirstRuleThatCoversIt() {
        let mutes = LogMutes(config: [LogMuteRule(category: "Network")])
        let mine = try? mutes.add(LogMuteRule(contains: "Stream received"))
        XCTAssertNotNil(mine)

        XCTAssertTrue(mutes.mutes(draft(category: "Network", message: "Stream received message")))
        XCTAssertTrue(mutes.mutes(draft(category: "UI", message: "Stream received message")))
        XCTAssertTrue(mutes.mutes(draft(category: "UI", message: "stream RECEIVED again")))
        XCTAssertFalse(mutes.mutes(draft(category: "UI", message: "Tapped Pay")))

        let payload = mutes.payload()
        XCTAssertEqual(payload.mutes.map(\.source), [.config, .server], "the config's rules first")
        XCTAssertEqual(payload.mutes.map(\.mutedCount), [1, 2])
        XCTAssertEqual(payload.mutedCount, 3)
        XCTAssertEqual(mutes.mutedCount(), 3)
    }

    func testTheSameRuleTwiceIsTheOneAlreadyThere() throws {
        let mutes = LogMutes(config: [LogMuteRule(category: "Network")])
        let first = try mutes.add(LogMuteRule(subsystem: "com.example.app"))
        XCTAssertEqual(try mutes.add(LogMuteRule(subsystem: "com.example.app")).id, first.id)
        XCTAssertEqual(try mutes.add(LogMuteRule(category: "Network")).source, .config, "the config already has it")
        XCTAssertEqual(mutes.payload().mutes.count, 2)
        XCTAssertThrowsError(try mutes.add(LogMuteRule(contains: "")), "a rule that names nothing would mute every line")
    }

    func testOnlyARuleSetOnTheServerIsRemovedThere() throws {
        let mutes = LogMutes(config: [LogMuteRule(category: "Network")])
        let mine = try mutes.add(LogMuteRule(contains: "heartbeat"))
        let config = try XCTUnwrap(mutes.payload().mutes.first)

        XCTAssertThrowsError(try mutes.remove(id: config.id)) { error in
            XCTAssertTrue("\(error)".contains("logs.mute"), "\(error)")
        }
        XCTAssertThrowsError(try mutes.remove(id: "m99"))
        try mutes.remove(id: mine.id)
        XCTAssertEqual(mutes.rules, [LogMuteRule(category: "Network")])
        XCTAssertFalse(mutes.mutes(draft(category: "UI", message: "heartbeat")))
    }

    func testTheConfigsRulesFollowTheConfigAndKeepTheirCounts() throws {
        let network = LogMuteRule(category: "Network")
        let mutes = LogMutes(config: [network])
        let mine = try mutes.add(LogMuteRule(contains: "heartbeat"))
        _ = mutes.mutes(draft(category: "Network", message: "x"))
        let before = try XCTUnwrap(mutes.payload().mutes.first)

        XCTAssertFalse(mutes.setConfig([network, LogMuteRule()]), "the same rules, an empty one aside, change nothing")
        XCTAssertTrue(mutes.setConfig([LogMuteRule(subsystem: "com.example.analytics"), network]))
        let after = mutes.payload().mutes
        XCTAssertEqual(after.map(\.rule), [LogMuteRule(subsystem: "com.example.analytics"), network, LogMuteRule(contains: "heartbeat")])
        XCTAssertEqual(after[1].id, before.id)
        XCTAssertEqual(after[1].mutedCount, 1, "a rule the config still has keeps its count")
        XCTAssertEqual(after[2].id, mine.id, "the server's rules stay")

        XCTAssertTrue(mutes.setConfig([]))
        XCTAssertEqual(mutes.rules, [LogMuteRule(contains: "heartbeat")])
    }

    // MARK: - The capture's buffer

    func testTheLinesANewRuleCoversLeaveTheBuffer() {
        let store = LogEntryStore(capacity: 10)
        _ = store.append(draft(category: "Network", message: "Stream received 1"))
        _ = store.append(draft(category: "UI", message: "Tapped Pay"))
        _ = store.append(draft(category: "Network", message: "Stream received 2"))
        let rule = LogMuteRule(contains: "stream received")
        XCTAssertEqual(store.deleteEntries { rule.matches($0) }, 2)
        XCTAssertEqual(store.query(since: nil, limit: 10).entries.map(\.message), ["Tapped Pay"])
    }

    // MARK: - logs.mute in the config

    func testTheConfigNamesTheLinesItMutes() throws {
        let root = try project(shared: """
        simulator: booted
        logs:
          mute:
            - category: Network
              contains: "Stream received message:"
            - subsystem: com.example.analytics
        """)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.logMutes, [
            LogMuteRule(category: "Network", contains: "Stream received message:"),
            LogMuteRule(subsystem: "com.example.analytics"),
        ])
    }

    func testAMuteThatNamesNothingIsRefusedWithWhere() throws {
        let root = try project(shared: "simulator: booted\nlogs:\n  mute:\n    - category: Network\n    - contains: \"\"\n")
        XCTAssertThrowsError(try ProjectConfigLoader.load(startDirectory: root)) { error in
            let message = "\(error)"
            XCTAssertTrue(message.contains("Mute 2 of `logs.mute`") && message.contains("config.yml"), message)
        }
    }

    func testThePersonalFilesMutesAddToTheTeams() throws {
        let root = try project(shared: """
        simulator: booted
        logs:
          mute:
            - category: Network
        """, local: """
        logs:
          mute:
            - contains: heartbeat
            - category: Network
        """)
        let config = try ProjectConfigLoader.load(startDirectory: root)
        XCTAssertEqual(config.logMutes, [LogMuteRule(category: "Network"), LogMuteRule(contains: "heartbeat")])
        XCTAssertEqual(config.files.overlay.adds, ["logs.mute"])

        try Data("logs:\n  mute: null\n".utf8).write(to: root.appendingPathComponent(".simtool/config.local.yml"))
        XCTAssertEqual(try ProjectConfigLoader.load(startDirectory: root).logMutes, [], "only null drops them")
    }

    // MARK: - Helpers

    private func line(subsystem: String?, category: String?, message: String) -> LogEntryDraft {
        LogEntryDraft(timestamp: "2026-12-08T10:00:00Z", source: .oslog, message: message, subsystem: subsystem, category: category)
    }

    private func draft(category: String, message: String) -> LogEntryDraft {
        line(subsystem: "com.example.app", category: category, message: message)
    }

    private func project(shared: String, local: String? = nil) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LogMuteTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let simtool = root.appendingPathComponent(".simtool", isDirectory: true)
        try FileManager.default.createDirectory(at: simtool, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("App.xcworkspace", isDirectory: true), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let required = "bundleId: com.example.app\nbuild:\n  workspace: App.xcworkspace\n  scheme: App\n"
        try Data((required + shared).utf8).write(to: simtool.appendingPathComponent("config.yml"))
        if let local { try Data(local.utf8).write(to: simtool.appendingPathComponent("config.local.yml")) }
        return root
    }
}
