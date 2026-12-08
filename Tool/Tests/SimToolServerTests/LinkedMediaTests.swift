import Foundation
import SimToolCore
import Swifter
import XCTest
@testable import SimToolServer

/// The sound or video a link points to, as the viewer's player asks the
/// server for it: played only as sound or video, a range at a time.
final class LinkedMediaTests: XCTestCase {
    func testThePlayerIsToldSoundOrVideoAndNothingElse() {
        let clip = URL(string: "https://cdn.example/clips/a.mp4")!
        let file = URL(string: "https://cdn.example/files/123")!
        XCTAssertEqual(LinkedMedia.playableType(declared: "video/mp4", hint: nil, link: file), "video/mp4")
        XCTAssertEqual(LinkedMedia.playableType(declared: "Audio/MPEG; charset=binary", hint: nil, link: file), "audio/mpeg")
        // A link that says nothing of its bytes: what the viewer read in them, else the extension.
        XCTAssertEqual(LinkedMedia.playableType(declared: "binary/octet-stream", hint: nil, link: clip), "video/mp4")
        XCTAssertEqual(LinkedMedia.playableType(declared: nil, hint: "audio/mp4", link: file), "audio/mp4")
        XCTAssertNil(LinkedMedia.playableType(declared: "application/octet-stream", hint: nil, link: file), "nothing to go by")
        // What says it is something else is never played.
        XCTAssertNil(LinkedMedia.playableType(declared: "text/html", hint: "video/mp4", link: clip))
        XCTAssertNil(LinkedMedia.playableType(declared: "image/webp", hint: nil, link: clip))
        XCTAssertNil(LinkedMedia.playableType(declared: nil, hint: "text/html", link: file))
        XCTAssertNil(LinkedMedia.playableType(declared: nil, hint: "video/mp4\r\nSet-Cookie: a=b", link: file))
    }

    func testTheHeadCarriesTheLinksRangeAndLengthAndNeverAPage() {
        let part = LinkedMedia.head(status: 206, linkHeaders: ["content-length": "100", "content-range": "bytes 0-99/5000", "content-type": "binary/octet-stream"], type: "video/mp4")
        XCTAssertEqual(part.status, 206)
        XCTAssertEqual(part.reason, "Partial Content")
        XCTAssertEqual(part.headers["Content-Type"], "video/mp4")
        XCTAssertEqual(part.headers["Content-Length"], "100")
        XCTAssertEqual(part.headers["Content-Range"], "bytes 0-99/5000")
        XCTAssertEqual(part.headers["Accept-Ranges"], "bytes")
        XCTAssertEqual(part.headers["Content-Disposition"], "attachment")
        XCTAssertTrue(part.headers["Content-Security-Policy"]?.contains("sandbox") == true)
        // Bytes the link compressed: their length on the wire is not the player's.
        let packed = LinkedMedia.head(status: 200, linkHeaders: ["content-length": "10", "content-encoding": "gzip"], type: "audio/mpeg")
        XCTAssertNil(packed.headers["Content-Length"])
        XCTAssertNil(packed.headers["Accept-Ranges"])
    }

    func testOnlyAnHTTPLinkIsPlayed() {
        for link in ["file:///etc/hosts", "javascript:alert(1)", "https://"] {
            XCTAssertThrowsError(try LinkedMedia.open(link, range: nil, hint: nil), link) { error in
                XCTAssertEqual((error as? LinkedMedia.Failure)?.status, 400, link)
            }
        }
    }
}

/// The route the viewer's player asks: the link's own ranges, as it asks.
final class MediaRouteTests: XCTestCase {
    func testAVideoPlaysARangeAtATimeAndAPageIsRefused() async throws {
        // Larger than what waits for a slow player, so the link is held back on the way.
        let video = Data((0..<(LinkedMedia.bufferLimit * 2 + 12_345)).map { UInt8($0 % 251) })
        let upstream = HttpServer()
        upstream["/clips/a.mp4"] = { request in
            if let range = request.headers["range"], let bounds = Self.bounds(range, size: video.count) {
                let slice = video.subdata(in: bounds)
                return .raw(206, "Partial Content", [
                    "Content-Type": "video/mp4", "Content-Length": "\(slice.count)", "Accept-Ranges": "bytes",
                    "Content-Range": "bytes \(bounds.lowerBound)-\(bounds.upperBound - 1)/\(video.count)",
                ]) { try $0.write(slice) }
            }
            return .raw(200, "OK", ["Content-Type": "video/mp4", "Content-Length": "\(video.count)", "Accept-Ranges": "bytes"]) { try $0.write(video) }
        }
        upstream["/files/page.mp4"] = { _ in
            .raw(200, "OK", ["Content-Type": "text/html", "Content-Length": "6"]) { try $0.write(Data("<html>".utf8)) }
        }
        upstream["/clips/gone.mp4"] = { _ in .raw(404, "Not Found", ["Content-Length": "0"], nil) }
        let upstreamPort = try freeLoopbackPort()
        try upstream.start(upstreamPort, forceIPv4: true)
        defer { upstream.stop() }

        let port = try freeLoopbackPort()
        let device = SimulatorDevice(udid: "TEST-UDID", name: "iPhone", runtime: "iOS", state: "Booted", isAvailable: true)
        let server = StreamServer(config: StreamServerConfig(host: "127.0.0.1", port: port, device: device, captureEnabled: false))
        try server.start()
        defer { server.stop() }

        func media(_ path: String, range: String? = nil) async throws -> (HTTPURLResponse, Data) {
            // Encoded as the viewer encodes it (encodeURIComponent).
            let link = "http://127.0.0.1:\(upstreamPort)" + path
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/network/media?url=" + link.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!)
            if let range { request.setValue(range, forHTTPHeaderField: "Range") }
            let (body, response) = try await URLSession.shared.data(for: request)
            return (try XCTUnwrap(response as? HTTPURLResponse), body)
        }

        let (whole, wholeBody) = try await media("/clips/a.mp4")
        XCTAssertEqual(whole.statusCode, 200)
        XCTAssertEqual(whole.value(forHTTPHeaderField: "Content-Type"), "video/mp4")
        XCTAssertEqual(whole.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        XCTAssertEqual(wholeBody, video)

        let (part, partBody) = try await media("/clips/a.mp4", range: "bytes=1000-1999")
        XCTAssertEqual(part.statusCode, 206)
        XCTAssertEqual(part.value(forHTTPHeaderField: "Content-Range"), "bytes 1000-1999/\(video.count)")
        XCTAssertEqual(partBody, video.subdata(in: 1000..<2000))

        let (page, pageBody) = try await media("/files/page.mp4")
        XCTAssertEqual(page.statusCode, 415)
        XCTAssertTrue(String(decoding: pageBody, as: UTF8.self).contains("not sound or video (text"), String(decoding: pageBody, as: UTF8.self))

        let (gone, goneBody) = try await media("/clips/gone.mp4")
        XCTAssertEqual(gone.statusCode, 502)
        XCTAssertTrue(String(decoding: goneBody, as: UTF8.self).contains("answered 404"))
    }

    /// `bytes=a-b` or `bytes=a-` as a range of `size` bytes.
    private static func bounds(_ header: String, size: Int) -> Range<Int>? {
        let parts = header.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard header.hasPrefix("bytes="), parts.count == 2, let first = Int(parts[0]), first < size else { return nil }
        let last = Int(parts[1]).map { min($0, size - 1) } ?? size - 1
        return first..<(last + 1)
    }
}
