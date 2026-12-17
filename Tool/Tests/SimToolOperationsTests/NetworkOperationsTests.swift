import Foundation
import XCTest
@testable import SimToolOperations
import SimToolCore
import SimToolNetworkLogger

final class NetworkOperationsTests: XCTestCase {
    private var payload: NetworkLoggerEventsPayload {
        NetworkLoggerEventsPayload(events: [
            NetworkLoggerEvent(
                id: "1", timestamp: "2026-01-01T00:00:01.000Z", appBundleID: "com.example.MyApp", networkProtocol: "grpc",
                durationMilliseconds: 12.6,
                request: NetworkLoggerRequest(path: "/example.v1.Profile/GetProfile", bodyPreview: String(repeating: "x", count: 2000)),
                response: NetworkLoggerResponse(grpcStatusCode: "0")
            ),
            NetworkLoggerEvent(
                id: "2", timestamp: "2026-01-01T00:00:02.000Z", networkProtocol: "grpc", durationMilliseconds: 3,
                request: NetworkLoggerRequest(path: "/example.v1.Profile/CheckDetails"),
                response: NetworkLoggerResponse(grpcStatusCode: "14", grpcStatusMessage: "mocked"),
                mocked: true, mockRuleId: "mock-1"
            ),
            NetworkLoggerEvent(
                id: "3", timestamp: "2026-01-01T00:00:03.000Z", networkProtocol: "http", durationMilliseconds: 40,
                request: NetworkLoggerRequest(method: "GET", url: "https://api.example.com/profile/details"),
                response: NetworkLoggerResponse(statusCode: 200)
            ),
        ])
    }

    func testTheMethodFilterKeepsTheLatestMatches() {
        let details = NetworkOperations.filter(payload, method: "details", limit: 10)
        XCTAssertEqual(details.events.map(\.id), ["2", "3"])
        XCTAssertEqual(details.eventCount, 2)
        XCTAssertEqual(NetworkOperations.filter(payload, method: "PROFILE", limit: 1).events.map(\.id), ["3"], "the latest that match")
        XCTAssertEqual(NetworkOperations.filter(payload, method: "profile", limit: 0).events, [])
    }

    func testTheBriefListHasFactsWithoutBodies() throws {
        let brief = NetworkOperations.brief(payload)
        XCTAssertEqual(brief.events.map(\.request), [
            "/example.v1.Profile/GetProfile",
            "/example.v1.Profile/CheckDetails",
            "GET https://api.example.com/profile/details",
        ])
        XCTAssertEqual(brief.events.map(\.status), ["0", "14 mocked", "200"])
        XCTAssertEqual(brief.events[0].durationMilliseconds, 13)
        XCTAssertEqual(brief.events.map(\.mocked), [false, true, false])
        XCTAssertEqual(brief.events[1].mockRuleId, "mock-1")
        XCTAssertEqual(brief.events[0].app, "com.example.MyApp")
        XCTAssertNil(brief.events[1].app)
        let encoded = String(decoding: try JSON.compactEncoder.encode(NetworkEventsAnswer.brief(brief)), as: UTF8.self)
        XCTAssertFalse(encoded.contains("xxxx"), "no bodies: \(encoded)")
        XCTAssertTrue(encoded.contains("\"eventCount\":3"), encoded)
        XCTAssertTrue(encoded.contains("\"protocol\":\"grpc\""), encoded)
    }

    // SimTool's proxy logs the connections it only lets through as `tunnel` rows.
    func testTunnelRowsAreLeftOutUnlessAskedFor() {
        var events = payload.events
        events.insert(NetworkLoggerEvent(id: "t1", timestamp: "2026-01-01T00:00:02.500Z", networkProtocol: "tunnel", durationMilliseconds: 0, request: NetworkLoggerRequest(url: "https://ads.example.net")), at: 2)
        events.append(NetworkLoggerEvent(id: "t2", timestamp: "2026-01-01T00:00:04.000Z", networkProtocol: "tunnel", durationMilliseconds: 0, request: NetworkLoggerRequest(url: "https://cdn.example.net")))
        let mixed = NetworkLoggerEventsPayload(events: events)
        XCTAssertEqual(NetworkOperations.filter(mixed, method: nil, hidingTunnels: true, limit: 2).events.map(\.id), ["2", "3"], "the limit counts the calls")
        XCTAssertEqual(NetworkOperations.filter(mixed, method: "details", hidingTunnels: true, limit: 10).events.map(\.id), ["2", "3"])
        XCTAssertEqual(NetworkOperations.filter(mixed, method: nil, limit: 2).events.map(\.id), ["3", "t2"])
    }

    /// A call a rule rewrote says so in the brief list; the changes are in
    /// the whole event.
    func testARewrittenCallIsMarkedInTheBriefList() throws {
        var events = payload.events
        events[1].rawMetadata["rewrittenHeaders"] = .object(["x-device-model": .object(["from": .string("iPhone Duo"), "to": .string("iPhone 17 Pro")])])
        let brief = NetworkOperations.brief(NetworkLoggerEventsPayload(events: events))
        XCTAssertEqual(brief.events.map(\.rewritten), [nil, true, nil])
        let encoded = String(decoding: try JSON.compactEncoder.encode(brief.events[0]), as: UTF8.self)
        XCTAssertFalse(encoded.contains("rewritten"), "left out when nothing was: \(encoded)")
    }

    func testAStreamsEventsCarryTheirSessionInTheBriefList() {
        let streamed = NetworkLoggerEventsPayload(events: [
            NetworkLoggerEvent(id: "s1", timestamp: "2026-01-01T00:00:05.000Z", networkProtocol: "websocket", durationMilliseconds: 0, request: NetworkLoggerRequest(url: "wss://api.example.com/socket"),
                               stream: NetworkLoggerStream(sessionId: "ws-7", kind: "connected")),
        ])
        XCTAssertEqual(NetworkOperations.brief(streamed).events.first?.session, "ws-7")
        XCTAssertNil(NetworkOperations.brief(payload).events.first?.session)
    }

    func testTheWholeAnswerEncodesAsThePayload() throws {
        let data = try JSON.compactEncoder.encode(NetworkEventsAnswer.events(payload))
        XCTAssertEqual(try JSONDecoder().decode(NetworkLoggerEventsPayload.self, from: data).events.count, 3)
    }

    func testARequestIsBriefAndHoldsTwoHundredByDefault() {
        let request = NetworkEventsRequest()
        XCTAssertTrue(request.brief)
        XCTAssertEqual(request.limit, 200)
    }

    func testEmptyTextCountsAsNotGiven() {
        let request = NetworkEventsRequest(app: "", networkProtocol: "", session: "", since: "", method: "", device: "")
        XCTAssertEqual(request, NetworkEventsRequest())
    }

    func testWithoutAServerTheContainerNeedsAnApp() async {
        let context = OperationContext(project: ProjectContext(directory: FileManager.default.temporaryDirectory), caller: "network_events")
        do {
            _ = try await NetworkOperations.events(NetworkEventsRequest(), server: nil, context: context)
            XCTFail("an app is needed")
        } catch {
            XCTAssertTrue(((error as? SimToolError)?.message ?? "").contains("`app`"))
        }
    }
}
