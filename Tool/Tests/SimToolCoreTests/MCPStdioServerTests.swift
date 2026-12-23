import Foundation
import XCTest
@testable import SimToolCore

final class MCPStdioServerTests: XCTestCase {
    func testHandshakeAgreesOnAVersionAndAdvertisesTools() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#)
        let answer = try await harness.response(id: 1)
        let result = try XCTUnwrap(answer["result"]?.objectValue)
        XCTAssertEqual(result["protocolVersion"], .string("2025-03-26"))
        XCTAssertEqual(result["serverInfo"]?.objectValue?["name"], .string("test"))
        XCTAssertEqual(result["instructions"], .string("Use the tools."))
        XCTAssertNotNil(result["capabilities"]?.objectValue?["tools"])

        // A version it does not know gets the newest it does.
        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        let newest = try await harness.response(id: 2)
        XCTAssertEqual(newest["result"]?.objectValue?["protocolVersion"], .string(MCPStdioServer.supportedProtocolVersions[0]))

        harness.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        harness.send(#"{"jsonrpc":"2.0","id":"p","method":"ping"}"#)
        let ping = try await harness.response(id: "p")
        XCTAssertEqual(ping["result"], .object([:]))
        // The notification got no answer: the ping's was the next line.
        XCTAssertEqual(harness.lines.count, 3)
    }

    func testListsAndCallsTools() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let list = try await harness.response(id: 1)
        let tools = try XCTUnwrap(list["result"]?.objectValue?["tools"]?.arrayValue)
        XCTAssertEqual(tools.compactMap { $0.objectValue?["name"]?.stringValue }, ["echo", "slow"])
        let echo = try XCTUnwrap(tools.first?.objectValue)
        XCTAssertEqual(echo["annotations"]?.objectValue?["readOnlyHint"], .bool(true))
        XCTAssertEqual(echo["inputSchema"]?.objectValue?["type"], .string("object"))

        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"word":"hi"}}}"#)
        let called = try await harness.response(id: 2)
        let call = try XCTUnwrap(called["result"]?.objectValue)
        XCTAssertEqual(call["structuredContent"]?.objectValue?["said"], .string("hi"))
        XCTAssertEqual(call["content"]?.arrayValue?.first?.objectValue?["type"], .string("text"))
        XCTAssertNil(call["isError"])

        // A tool's own failure is a result the model reads, not a protocol error.
        harness.send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"nope"}}"#)
        let answered = try await harness.response(id: 3)
        let failed = try XCTUnwrap(answered["result"]?.objectValue)
        XCTAssertEqual(failed["isError"], .bool(true))
    }

    func testAnImageIsImageContent() {
        let result = MCPCallResult(content: [.image(Data([1, 2, 3]), mimeType: "image/png")])
        let item = result.json.objectValue?["content"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(item?["type"], .string("image"))
        XCTAssertEqual(item?["mimeType"], .string("image/png"))
        XCTAssertEqual(item?["data"], .string(Data([1, 2, 3]).base64EncodedString()))
    }

    func testProtocolErrors() async throws {
        let harness = Harness()
        harness.send("not json")
        harness.send(#"{"jsonrpc":"2.0","id":7,"method":"resources/list"}"#)
        harness.send(#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{}}"#)
        let parse = try await harness.response(id: .null)
        XCTAssertEqual(parse["error"]?.objectValue?["code"], .number(-32700))
        let unknown = try await harness.response(id: 7)
        XCTAssertEqual(unknown["error"]?.objectValue?["code"], .number(-32601))
        let noName = try await harness.response(id: 8)
        XCTAssertEqual(noName["error"]?.objectValue?["code"], .number(-32602))
    }

    func testProgressGoesOutUnderTheCallersToken() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"slow","arguments":{"steps":3},"_meta":{"progressToken":"tok"}}}"#)
        _ = try await harness.response(id: 1)
        let progress = harness.lines.filter { $0["method"] == .string("notifications/progress") }
        XCTAssertEqual(progress.count, 3)
        XCTAssertEqual(progress.compactMap { $0["params"]?.objectValue?["progressToken"] }, Array(repeating: .string("tok"), count: 3))
        XCTAssertEqual(progress.compactMap { $0["params"]?.objectValue?["progress"] }, [.number(1), .number(2), .number(3)])

        // No token, no progress.
        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"slow","arguments":{"steps":2}}}"#)
        _ = try await harness.response(id: 2)
        XCTAssertEqual(harness.lines.filter { $0["method"] == .string("notifications/progress") }.count, 3)
    }

    func testACancelledCallStopsAndGetsNoAnswer() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"slow","arguments":{"steps":1000}}}"#)
        try await harness.provider.started.wait()
        harness.send(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1,"reason":"test"}}"#)
        try await harness.provider.stopped.wait()
        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        _ = try await harness.response(id: 2)
        XCTAssertFalse(harness.lines.contains { $0["id"] == .number(1) })
    }

    // MARK: - Requests without a handshake

    /// What a request carries in place of an `initialize` before it.
    private static func meta(version: String = MCPStdioServer.statelessProtocolVersion, _ more: String = "") -> String {
        #""_meta":{"io.modelcontextprotocol/protocolVersion":"\#(version)","io.modelcontextprotocol/clientCapabilities":{}\#(more)}"#
    }

    func testDiscoverTellsWhatInitializeWould() async throws {
        let harness = Harness(skills: [try Self.skill()])
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{\#(Self.meta())}}"#)
        let answer = try await harness.response(id: 1)
        let result = try XCTUnwrap(answer["result"]?.objectValue)
        XCTAssertEqual(result["supportedVersions"]?.arrayValue?.first, .string("2026-07-28"))
        XCTAssertEqual(result["instructions"], .string("Use the tools."))
        XCTAssertEqual(result["resultType"], .string("complete"))
        XCTAssertEqual(result["ttlMs"], .number(0))
        XCTAssertEqual(result["cacheScope"], .string("private"))
        XCTAssertEqual(result["_meta"]?.objectValue?["io.modelcontextprotocol/serverInfo"]?.objectValue?["name"], .string("test"))
        XCTAssertEqual(result["capabilities"]?.objectValue?["extensions"], .object([MCPSkill.extensionName: .object([:])]))
        XCTAssertEqual(result["capabilities"]?.objectValue?["resources"], .object([:]))

        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        let initialized = try await harness.response(id: 2)
        XCTAssertEqual(initialized["result"]?.objectValue?["capabilities"], result["capabilities"])
    }

    /// The same tools, progress and cancellation; only the results say more.
    func testToolsWorkWithoutAHandshake() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{\#(Self.meta())}}"#)
        let list = try await harness.response(id: 1)
        XCTAssertEqual(list["result"]?.objectValue?["tools"]?.arrayValue?.count, 2)
        XCTAssertEqual(list["result"]?.objectValue?["ttlMs"], .number(0))

        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"slow","arguments":{"steps":2},\#(Self.meta(#","progressToken":"tok""#))}}"#)
        let call = try await harness.response(id: 2)
        XCTAssertEqual(call["result"]?.objectValue?["resultType"], .string("complete"))
        XCTAssertNil(call["result"]?.objectValue?["ttlMs"], "a call's answer is not to be cached")
        XCTAssertEqual(harness.lines.filter { $0["method"] == .string("notifications/progress") }.count, 2)

        let cancelled = Harness()
        cancelled.send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"slow","arguments":{"steps":1000},\#(Self.meta())}}"#)
        try await cancelled.provider.started.wait()
        cancelled.send(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}"#)
        try await cancelled.provider.stopped.wait()
        cancelled.send(#"{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{\#(Self.meta())}}"#)
        _ = try await cancelled.response(id: 4)
        XCTAssertFalse(cancelled.lines.contains { $0["id"] == .number(3) })
    }

    func testARequestWithoutAHandshakeMustSayWhatItSpeaks() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{\#(Self.meta(version: "2099-01-01"))}}"#)
        let unknown = try await harness.response(id: 1)
        XCTAssertEqual(unknown["error"]?.objectValue?["code"], .number(-32022))
        let data = unknown["error"]?.objectValue?["data"]?.objectValue
        XCTAssertEqual(data?["requested"], .string("2099-01-01"))
        XCTAssertEqual(data?["supported"]?.arrayValue?.contains(.string("2026-07-28")), true)

        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#)
        let bare = try await harness.response(id: 2)
        XCTAssertEqual(bare["error"]?.objectValue?["code"], .number(-32602))

        // What only one kind of client has is unknown to the other.
        harness.send(#"{"jsonrpc":"2.0","id":3,"method":"ping","params":{\#(Self.meta())}}"#)
        let ping = try await harness.response(id: 3)
        XCTAssertEqual(ping["error"]?.objectValue?["code"], .number(-32601))
        harness.send(#"{"jsonrpc":"2.0","id":4,"method":"server/discover"}"#)
        let discover = try await harness.response(id: 4)
        XCTAssertEqual(discover["error"]?.objectValue?["code"], .number(-32601))
    }

    /// A client that shook hands gets the results it always got.
    func testHandshakeResultsAreUnchanged() async throws {
        let harness = Harness(skills: [try Self.skill()])
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let list = try await harness.response(id: 1)
        XCTAssertEqual(list["result"]?.objectValue.map { Set($0.keys) }, ["tools"])
        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"word":"hi"}}}"#)
        let call = try await harness.response(id: 2)
        XCTAssertEqual(call["result"]?.objectValue.map { Set($0.keys) }, ["content", "structuredContent"])
    }

    // MARK: - Skills

    private static func skill() throws -> MCPSkill {
        try MCPSkill(AgentSkill(name: "a-skill", markdown: "---\nname: a-skill\ndescription: Does it.\n---\n# Body\n"))
    }

    func testSkillsAreListedAndRead() async throws {
        let skill = try Self.skill()
        let harness = Harness(skills: [skill])
        for (id, meta) in [(10, ""), (20, Self.meta())] {
            let comma = meta.isEmpty ? "" : ","
            harness.send(#"{"jsonrpc":"2.0","id":\#(id),"method":"skills/list","params":{\#(meta)}}"#)
            harness.send(#"{"jsonrpc":"2.0","id":\#(id + 1),"method":"skills/get","params":{"uri":"skill://a-skill/SKILL.md"\#(comma)\#(meta)}}"#)
            harness.send(#"{"jsonrpc":"2.0","id":\#(id + 2),"method":"resources/list","params":{\#(meta)}}"#)
            harness.send(#"{"jsonrpc":"2.0","id":\#(id + 3),"method":"resources/templates/list","params":{\#(meta)}}"#)
            harness.send(#"{"jsonrpc":"2.0","id":\#(id + 4),"method":"resources/read","params":{"uri":"skill://a-skill/SKILL.md"\#(comma)\#(meta)}}"#)
            let list = try await harness.response(id: id)
            XCTAssertEqual(list["result"]?.objectValue?["skills"], .array([skill.entry]))
            let got = try await harness.response(id: id + 1)
            XCTAssertEqual(got["result"]?.objectValue?["skill"], skill.entry)
            let resources = try await harness.response(id: id + 2)
            XCTAssertEqual(resources["result"]?.objectValue?["resources"], .array([skill.resource]))
            let templates = try await harness.response(id: id + 3)
            XCTAssertEqual(templates["result"]?.objectValue?["resourceTemplates"], .array([]))
            let read = try await harness.response(id: id + 4)
            XCTAssertEqual(read["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"], .string(skill.markdown))
            for answer in [list, got, resources, templates, read] {
                XCTAssertEqual(answer["result"]?.objectValue?["ttlMs"], meta.isEmpty ? nil : .number(0))
            }
        }

        harness.send(#"{"jsonrpc":"2.0","id":30,"method":"skills/get","params":{"uri":"skill://nope/SKILL.md"}}"#)
        harness.send(#"{"jsonrpc":"2.0","id":31,"method":"skills/get","params":{}}"#)
        harness.send(#"{"jsonrpc":"2.0","id":32,"method":"resources/read","params":{"uri":"skill://a-skill"}}"#)
        harness.send(#"{"jsonrpc":"2.0","id":33,"method":"resources/read","params":{"uri":"skill://a-skill",\#(Self.meta())}}"#)
        for (id, code) in [(30, -32602), (31, -32602), (32, -32002), (33, -32602)] {
            let refused = try await harness.response(id: id)
            XCTAssertEqual(refused["error"]?.objectValue?["code"], .number(Double(code)), "request \(id)")
        }
    }

    func testAServerWithoutSkillsOffersNone() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        let answer = try await harness.response(id: 1)
        XCTAssertEqual(answer["result"]?.objectValue?["capabilities"]?.objectValue.map { Set($0.keys) }, ["tools"])
        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"skills/list"}"#)
        let list = try await harness.response(id: 2)
        XCTAssertEqual(list["error"]?.objectValue?["code"], .number(-32601))
    }

    func testABatchAnswersEachMember() async throws {
        let harness = Harness()
        harness.send(#"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","id":2,"method":"ping"}]"#)
        _ = try await harness.response(id: 1)
        _ = try await harness.response(id: 2)
    }
}

// MARK: - Fixtures

private final class Harness: @unchecked Sendable {
    let provider = FakeProvider()
    private let lock = NSLock()
    private var written: [[String: JSONValue]] = []
    private var server: MCPStdioServer!

    init(skills: [MCPSkill] = []) {
        server = MCPStdioServer(name: "test", version: "0", instructions: "Use the tools.", provider: provider, skills: skills) { [weak self] data in
            guard let self, let message = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue else { return }
            self.lock.withLock { self.written.append(message) }
        }
    }

    var lines: [[String: JSONValue]] { lock.withLock { written } }

    func send(_ line: String) {
        server.receive(Data(line.utf8))
    }

    func response(id: JSONValue, timeout: TimeInterval = 5) async throws -> [String: JSONValue] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = lines.first(where: { $0["id"] == id && $0["method"] == nil }) { return found }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure("no response to \(id) in \(timeout) s; got \(lines)")
    }

    func response(id: Int) async throws -> [String: JSONValue] { try await response(id: .number(Double(id))) }
    func response(id: String) async throws -> [String: JSONValue] { try await response(id: .string(id)) }
}

private struct TestFailure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// Set once, waited for.
private final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    func raise() { lock.withLock { raised = true } }

    func wait(timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !lock.withLock({ raised }) {
            guard Date() < deadline else { throw TestFailure("not signalled in \(timeout) s") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class FakeProvider: MCPToolProvider, @unchecked Sendable {
    let started = Signal()
    let stopped = Signal()

    func tools() async -> [MCPTool] {
        [
            MCPTool(name: "echo", description: "Says it back.", inputSchema: .object(["type": .string("object")]), annotations: .reads),
            MCPTool(name: "slow", description: "Takes steps.", inputSchema: .object(["type": .string("object")])),
        ]
    }

    func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPCallResult {
        switch name {
        case "echo":
            return .json(["said": arguments["word"] ?? .null])
        case "slow":
            started.raise()
            defer { stopped.raise() }
            let steps = Int(arguments["steps"]?.doubleValue ?? 1)
            for step in 1 ... steps {
                if Task.isCancelled { return .error("cancelled") }
                context.report("step \(step)")
                try? await Task.sleep(for: .milliseconds(5))
            }
            return .text("done")
        default:
            return .error("No tool \(name).")
        }
    }
}
