import Foundation
import SimToolCore
import SimToolProxy

/// The picture a link in a call points to, fetched from this Mac for the
/// viewer: over http or https, at most `limit` bytes, without the Mac's
/// cookies, and handed over only when its bytes are a picture — never a page
/// or a file the link happens to name.
enum LinkedImage {
    static let limit = 10 * 1_048_576

    struct Failure: Error, LocalizedError {
        let status: Int
        let reason: String
        let message: String
        var errorDescription: String? { message }
    }

    static func fetch(_ link: String, session configured: URLSessionConfiguration = .ephemeral) async throws -> KeptImages.Image {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host?.isEmpty == false else {
            throw Failure(status: 400, reason: "Bad Request", message: "Give an http or https link as url")
        }
        let configuration = configured
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure(status: 502, reason: "Bad Gateway", message: "The link answered \(http.statusCode)")
        }
        if response.expectedContentLength > limit {
            throw Failure(status: 413, reason: "Content Too Large", message: "The picture is larger than \(limit / 1_048_576) MB")
        }
        var data = Data()
        data.reserveCapacity(max(0, Int(min(response.expectedContentLength, Int64(limit)))))
        for try await byte in bytes {
            data.append(byte)
            if data.count > limit {
                throw Failure(status: 413, reason: "Content Too Large", message: "The picture is larger than \(limit / 1_048_576) MB")
            }
        }
        guard let type = ImageKind.mimeType(of: data) else {
            throw Failure(status: 415, reason: "Unsupported Media Type", message: "The link is not a picture" + (response.mimeType.map { " (\($0))" } ?? ""))
        }
        return KeptImages.Image(mimeType: type, data: data)
    }
}
