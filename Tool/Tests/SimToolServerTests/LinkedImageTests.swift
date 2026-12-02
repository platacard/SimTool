import Foundation
import SimToolCore
import XCTest
@testable import SimToolServer

/// The picture a link points to, as the viewer asks the server for it:
/// handed over only when the bytes are a picture.
final class LinkedImageTests: XCTestCase {
    private let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13]

    private var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubbedLinks.self]
        return configuration
    }

    func testAPictureComesWithTheTypeItsBytesSay() async throws {
        StubbedLinks.answers["https://cdn.example/icons/a.webp"] = (200, ["Content-Type": "binary/octet-stream"], Data(png))
        let image = try await LinkedImage.fetch("https://cdn.example/icons/a.webp", session: configuration)
        XCTAssertEqual(image.mimeType, "image/png")
        XCTAssertEqual(Array(image.data), png)
    }

    func testWhatIsNotAPictureIsRefused() async {
        StubbedLinks.answers["https://cdn.example/page.png"] = (200, ["Content-Type": "text/html"], Data("<html></html>".utf8))
        await assertFailure("https://cdn.example/page.png", status: 415, saying: "not a picture (text/html)")
    }

    func testOnlyAnHTTPLinkThatAnswersIsFetched() async {
        await assertFailure("file:///etc/hosts", status: 400, saying: "http or https")
        await assertFailure("javascript:alert(1)", status: 400, saying: "http or https")
        StubbedLinks.answers["https://cdn.example/gone.png"] = (404, [:], Data())
        await assertFailure("https://cdn.example/gone.png", status: 502, saying: "answered 404")
    }

    func testAPictureLargerThanTheLimitIsNotRead() async {
        StubbedLinks.answers["https://cdn.example/huge.png"] = (200, ["Content-Length": String(LinkedImage.limit + 1)], Data(png))
        await assertFailure("https://cdn.example/huge.png", status: 413, saying: "larger than")
    }

    private func assertFailure(_ link: String, status: Int, saying text: String, line: UInt = #line) async {
        do {
            _ = try await LinkedImage.fetch(link, session: configuration)
            XCTFail("\(link) was fetched", line: line)
        } catch let failure as LinkedImage.Failure {
            XCTAssertEqual(failure.status, status, line: line)
            XCTAssertTrue(failure.message.contains(text), failure.message, line: line)
        } catch {
            XCTFail("\(link): \(error)", line: line)
        }
    }
}

/// The routes the viewer's picture dialog asks.
final class PictureRouteTests: XCTestCase {
    func testAPictureNoLongerKeptAndABadLinkAreSaidAsSuch() async throws {
        let port = try freeLoopbackPort()
        let device = SimulatorDevice(udid: "TEST-UDID", name: "iPhone", runtime: "iOS", state: "Booted", isAvailable: true)
        let server = StreamServer(config: StreamServerConfig(host: "127.0.0.1", port: port, device: device, captureEnabled: false))
        try server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(port)/api/v1/network/"

        let (kept, keptResponse) = try await URLSession.shared.data(from: URL(string: base + "events/abc/image?side=response")!)
        XCTAssertEqual((keptResponse as? HTTPURLResponse)?.statusCode, 404)
        XCTAssertTrue(String(decoding: kept, as: UTF8.self).contains("no longer keeps this picture"))

        func picture(_ link: String) async throws -> (Int?, String) {
            // Encoded as the viewer encodes it (encodeURIComponent).
            let (body, response) = try await URLSession.shared.data(from: URL(string: base + "image?url=" + link.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!)
            return ((response as? HTTPURLResponse)?.statusCode, String(decoding: body, as: UTF8.self))
        }
        let bad = try await picture("file:///etc/hosts")
        XCTAssertEqual(bad.0, 400)
        XCTAssertTrue(bad.1.contains("http or https"), bad.1)
        // The server's own status: the link arrived whole and was fetched — it just is no picture.
        let page = try await picture("http://127.0.0.1:\(port)/api/v1/status?probe=a%20b&x=1")
        XCTAssertEqual(page.0, 415, page.1)
        XCTAssertTrue(page.1.contains("not a picture (application"), page.1)
    }
}

/// Answers links from a table instead of the network.
private final class StubbedLinks: URLProtocol {
    nonisolated(unsafe) static var answers: [String: (status: Int, headers: [String: String], body: Data)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let answer = Self.answers[url.absoluteString],
              let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
