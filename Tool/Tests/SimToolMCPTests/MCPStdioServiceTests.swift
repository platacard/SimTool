import Foundation
import SimToolCore
import XCTest
@testable import SimToolMCP

/// What a client sees of `simtool mcp`, over a pair of pipes. The protocol is
/// the SDK's; these hold what SimTool's clients rely on in it.
final class MCPStdioServiceTests: XCTestCase {
    private static let handshake = #""capabilities":{},"clientInfo":{"name":"t","version":"1"}"#

    func testHandshakeAgreesOnAVersionAndAdvertisesTools() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26",\#(Self.handshake)}}"#)
        let answer = try await harness.response(id: 1)
        let result = try XCTUnwrap(answer["result"]?.objectValue)
        XCTAssertEqual(result["protocolVersion"], .string("2025-03-26"))
        XCTAssertEqual(result["serverInfo"]?.objectValue?["name"], .string("test"))
        XCTAssertEqual(result["instructions"], .string("Use the tools."))
        XCTAssertNotNil(result["capabilities"]?.objectValue?["tools"])

        harness.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        harness.send(#"{"jsonrpc":"2.0","id":"p","method":"ping"}"#)
        let ping = try await harness.response(id: "p")
        XCTAssertEqual(ping["result"], .object([:]))
        // The notification got no answer: the ping's was the next line.
        XCTAssertEqual(harness.lines.count, 2)

        // A version it does not know gets the newest that shakes hands.
        let other = Harness()
        other.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1999-01-01",\#(Self.handshake)}}"#)
        let newest = try await other.response(id: 1)
        XCTAssertEqual(newest["result"]?.objectValue?["protocolVersion"], .string("2025-11-25"))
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

    /// A screenshot is one line of megabytes; a pipe holds 64 KB.
    func testALargeImageArrivesWhole() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"picture"}}"#)
        let answer = try await harness.response(id: 1)
        let item = answer["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(item?["type"], .string("image"))
        XCTAssertEqual(item?["mimeType"], .string("image/png"))
        XCTAssertEqual(item?["data"]?.stringValue.flatMap { Data(base64Encoded: $0) }, FakeProvider.picture)
    }

    func testArgumentsAndAnswersKeepTheirValues() async throws {
        let harness = Harness()
        let word = #"{"a":[1,-2.5,true,null,"é/\u2028"],"b":{"c":9007199254740991}}"#
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","arguments":{"word":\#(word)}}}"#)
        let answer = try await harness.response(id: 1)
        XCTAssertEqual(
            answer["result"]?.objectValue?["structuredContent"]?.objectValue?["said"],
            try JSONDecoder().decode(JSONValue.self, from: Data(word.utf8))
        )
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

    func testAClientThatGoesAwayStopsItsCallsAndTheServer() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"slow","arguments":{"steps":1000}}}"#)
        try await harness.provider.started.wait()
        harness.close()
        try await harness.provider.stopped.wait()
        try await harness.finished()
    }

    /// `mkfifo`, as `Scripts/mcp-call.sh` has it: macOS says less about the end
    /// of a named pipe than of a plain one.
    func testTheEndOfANamedPipeEndsTheServer() async throws {
        let path = NSTemporaryDirectory() + "mcp-\(UUID().uuidString)"
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        defer { unlink(path) }
        // Open for both at first: opening one end alone waits for the other.
        let both = open(path, O_RDWR), reading = open(path, O_RDONLY), writing = open(path, O_WRONLY)
        close(both)
        let harness = Harness(
            input: FileHandle(fileDescriptor: reading, closeOnDealloc: true),
            client: FileHandle(fileDescriptor: writing, closeOnDealloc: true)
        )
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        _ = try await harness.response(id: 1)
        harness.close()
        try await harness.finished()
    }

    // MARK: - Requests without a handshake

    /// What a request carries in place of an `initialize` before it.
    private static func meta(version: String = "2026-07-28", _ more: String = "") -> String {
        #""_meta":{"io.modelcontextprotocol/protocolVersion":"\#(version)","io.modelcontextprotocol/clientCapabilities":{}\#(more)}"#
    }

    func testDiscoverTellsWhatInitializeWould() async throws {
        let harness = Harness(skills: [Self.skill])
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{\#(Self.meta())}}"#)
        let answer = try await harness.response(id: 1)
        let result = try XCTUnwrap(answer["result"]?.objectValue)
        XCTAssertEqual(result["supportedVersions"]?.arrayValue?.first, .string("2026-07-28"))
        XCTAssertEqual(result["instructions"], .string("Use the tools."))
        XCTAssertEqual(result["resultType"], .string("complete"))
        XCTAssertEqual(result["ttlMs"], .number(0))
        XCTAssertEqual(result["cacheScope"], .string("private"))
        XCTAssertEqual(result["_meta"]?.objectValue?["io.modelcontextprotocol/serverInfo"]?.objectValue?["name"], .string("test"))
        XCTAssertEqual(result["capabilities"]?.objectValue?["extensions"], .object(["io.modelcontextprotocol/skills": .object(["directoryRead": .bool(true)])]))
        XCTAssertEqual(result["capabilities"]?.objectValue?["resources"], .object([:]))

        let shaking = Harness(skills: [Self.skill])
        shaking.send(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-06-18",\#(Self.handshake)}}"#)
        let initialized = try await shaking.response(id: 2)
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
        let harness = Harness(skills: [Self.skill])
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let list = try await harness.response(id: 1)
        XCTAssertEqual(list["result"]?.objectValue.map { Set($0.keys) }, ["tools"])
        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"word":"hi"}}}"#)
        let call = try await harness.response(id: 2)
        XCTAssertEqual(call["result"]?.objectValue.map { Set($0.keys) }, ["content", "structuredContent"])
    }

    // MARK: - Skills

    private static let skill = AgentSkill(name: "a-skill", markdown: "---\nname: a-skill\ndescription: Does it.\n---\n# Body\n")
    private static let entry = json(#"""
        {"uri":"skill://a-skill/SKILL.md","frontmatter":{"name":"a-skill","description":"Does it."},
         "resources":[{"uri":"skill://a-skill/SKILL.md","digest":"sha256:027e3034185596c7436e54517de8f6e6f68393e7fbff16d06098050d82660641","size":51}]}
        """#)
    private static let resource = json(#"""
        {"uri":"skill://a-skill/SKILL.md","name":"a-skill","description":"Does it.","mimeType":"text/markdown","size":51}
        """#)

    private static func json(_ text: String) -> JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .null
    }

    /// A client checks a skill's frontmatter before it offers the skill, and
    /// the SDK checks the same: what is bundled must get through.
    func testEveryBundledSkillCanBeServed() {
        for skill in AgentSkill.all {
            XCTAssertNoThrow(try MCPStdioService.package(skill), skill.name)
        }
        XCTAssertThrowsError(try MCPStdioService.package(AgentSkill(name: "s", markdown: "---\nname: s\n---\nNo description\n")))
        XCTAssertThrowsError(try MCPStdioService.package(AgentSkill(name: "s", markdown: "---\nname: other\ndescription: d\n---\n")))
    }

    func testSkillsAreListedAndRead() async throws {
        let harness = Harness(skills: [Self.skill])
        for (id, meta) in [(10, ""), (20, Self.meta())] {
            let comma = meta.isEmpty ? "" : ","
            harness.send(#"{"jsonrpc":"2.0","id":\#(id),"method":"skills/list","params":{\#(meta)}}"#)
            harness.send(#"{"jsonrpc":"2.0","id":\#(id + 1),"method":"skills/get","params":{"uri":"skill://a-skill/SKILL.md"\#(comma)\#(meta)}}"#)
            harness.send(#"{"jsonrpc":"2.0","id":\#(id + 2),"method":"resources/list","params":{\#(meta)}}"#)
            harness.send(#"{"jsonrpc":"2.0","id":\#(id + 3),"method":"resources/templates/list","params":{\#(meta)}}"#)
            harness.send(#"{"jsonrpc":"2.0","id":\#(id + 4),"method":"resources/read","params":{"uri":"skill://a-skill/SKILL.md"\#(comma)\#(meta)}}"#)
            let list = try await harness.response(id: id)
            XCTAssertEqual(list["result"]?.objectValue?["skills"], .array([Self.entry]))
            let got = try await harness.response(id: id + 1)
            XCTAssertEqual(got["result"]?.objectValue?["skill"], Self.entry)
            let resources = try await harness.response(id: id + 2)
            XCTAssertEqual(resources["result"]?.objectValue?["resources"], .array([Self.resource]))
            let templates = try await harness.response(id: id + 3)
            XCTAssertEqual(templates["result"]?.objectValue?["resourceTemplates"], .array([]))
            let read = try await harness.response(id: id + 4)
            XCTAssertEqual(read["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"], .string(Self.skill.markdown))
            for answer in [list, got, resources, templates, read] {
                XCTAssertEqual(answer["result"]?.objectValue?["ttlMs"], meta.isEmpty ? nil : .number(0))
            }
        }

        harness.send(#"{"jsonrpc":"2.0","id":30,"method":"skills/get","params":{"uri":"skill://nope/SKILL.md"}}"#)
        harness.send(#"{"jsonrpc":"2.0","id":31,"method":"skills/get","params":{}}"#)
        harness.send(#"{"jsonrpc":"2.0","id":32,"method":"resources/read","params":{"uri":"skill://a-skill"}}"#)
        harness.send(#"{"jsonrpc":"2.0","id":33,"method":"resources/read","params":{"uri":"skill://a-skill",\#(Self.meta())}}"#)
        for id in 30 ... 33 {
            let refused = try await harness.response(id: id)
            XCTAssertEqual(refused["error"]?.objectValue?["code"], .number(-32602), "request \(id)")
        }
    }

    func testAServerWithoutSkillsOffersNone() async throws {
        let harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18",\#(Self.handshake)}}"#)
        let answer = try await harness.response(id: 1)
        XCTAssertEqual(answer["result"]?.objectValue?["capabilities"]?.objectValue.map { Set($0.keys) }, ["tools"])
        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"skills/list"}"#)
        let list = try await harness.response(id: 2)
        XCTAssertEqual(list["error"]?.objectValue?["code"], .number(-32601))
    }

    /// The 2025-03-26 transport has batches; each gets one array of answers.
    func testABatchAnswersEachMember() async throws {
        let harness = Harness()
        harness.send(#"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","id":2,"method":"ping"}]"#)
        let answers = try await harness.first(\.arrayValue)
        XCTAssertEqual(Set(answers.compactMap { $0.objectValue?["id"]?.doubleValue }), [1, 2])
    }
}

// MARK: - Fixtures

private final class Harness: @unchecked Sendable {
    let provider = FakeProvider()
    private let client: FileHandle
    private let fromServer = Pipe()
    private let lock = NSLock()
    private var written: [JSONValue] = []
    private var serving: Task<Void, any Error>?

    convenience init(skills: [AgentSkill] = []) {
        let pipe = Pipe()
        self.init(input: pipe.fileHandleForReading, client: pipe.fileHandleForWriting, skills: skills)
    }

    init(input: FileHandle, client: FileHandle, skills: [AgentSkill] = []) {
        self.client = client
        serving = Task { [provider, output = fromServer.fileHandleForWriting] in
            try await MCPStdioService.serve(
                name: "test", version: "0", instructions: "Use the tools.",
                provider: provider, skills: skills, input: input, output: output
            )
        }
        let answers = fromServer.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            var line = Data()
            while case var chunk = answers.availableData, !chunk.isEmpty {
                while let end = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                    let message = try? JSONDecoder().decode(JSONValue.self, from: line + chunk[..<end])
                    guard let self else { return }
                    self.lock.withLock { self.written.append(message ?? .string("not JSON")) }
                    line = Data()
                    chunk = Data(chunk[(end + 1)...])
                }
                line += chunk
            }
        }
    }

    deinit { close() }

    var lines: [[String: JSONValue]] { lock.withLock { written }.compactMap(\.objectValue) }

    func send(_ line: String) {
        try? client.write(contentsOf: Data((line + "\n").utf8))
    }

    /// The client goes away.
    func close() { try? client.close() }

    /// Waits until the server has stopped.
    func finished() async throws {
        let stopped = Signal()
        Task { [serving] in
            _ = try? await serving?.value
            stopped.raise()
        }
        try await stopped.wait()
    }

    func response(id: JSONValue) async throws -> [String: JSONValue] {
        try await first { line in
            guard let message = line.objectValue, message["id"] == id, message["method"] == nil else { return nil }
            return message
        }
    }

    /// The first line `pick` takes, once it is written.
    func first<T>(timeout: TimeInterval = 5, _ pick: (JSONValue) -> T?) async throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = lock.withLock({ written }).lazy.compactMap(pick).first { return found }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure("no such line in \(timeout) s; got \(lock.withLock { written })")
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

    static let picture = Data((0 ..< 4_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

    func tools() async -> [MCPTool] {
        [
            MCPTool(name: "echo", description: "Says it back.", inputSchema: .object(["type": .string("object")]), annotations: .reads),
            MCPTool(name: "slow", description: "Takes steps.", inputSchema: .object(["type": .string("object")])),
        ]
    }

    func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPCallResult {
        switch name {
        case "picture":
            return MCPCallResult(content: [.image(Self.picture, mimeType: "image/png")])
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
