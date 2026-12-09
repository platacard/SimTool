import Foundation

/// The sound or video a link in a call points to, played through this Mac for
/// the viewer: over http or https, without the Mac's cookies, passed on as it
/// comes — the range the viewer's player asks for, as it asks — and only as
/// sound or video, never as a page or a file the link happens to name.
final class LinkedMedia: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Failure = LinkedImage.Failure

    /// What the viewer's player gets: the link's status and the headers it
    /// needs to play and seek.
    struct Head: Equatable {
        let status: Int
        let reason: String
        let headers: [String: String]
    }

    /// The type of sound or video a link's path names, by its extension.
    static let extensionTypes: [String: String] = [
        "mp3": "audio/mpeg", "m4a": "audio/mp4", "aac": "audio/aac", "wav": "audio/wav",
        "oga": "audio/ogg", "ogg": "audio/ogg", "opus": "audio/ogg", "flac": "audio/flac",
        "mp4": "video/mp4", "m4v": "video/mp4", "mov": "video/quicktime", "webm": "video/webm",
    ]

    /// Answers that say nothing of what the bytes are: static files come as
    /// these as often as not.
    static let unsaidTypes: Set<String> = ["", "application/octet-stream", "binary/octet-stream", "application/binary", "application/unknown"]

    /// What the player is told the bytes are: the link's own type when it is
    /// sound or video; when the link says nothing, what the viewer read in the
    /// call's bytes (`hint`), else the path's extension. Nil — a page, JSON, a
    /// picture, or nothing to go by — is refused.
    static func playableType(declared: String?, hint: String?, link: URL) -> String? {
        let declared = (declared ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if isPlayable(declared) || declared == "application/ogg" { return declared }
        guard unsaidTypes.contains(declared) else { return nil }
        if let hint = hint?.lowercased(), isPlayable(hint), hint.allSatisfy({ $0.isLetter || $0.isNumber || "/.+-".contains($0) }) { return hint }
        return extensionTypes[link.pathExtension.lowercased()]
    }

    private static func isPlayable(_ type: String) -> Bool {
        type.hasPrefix("audio/") || type.hasPrefix("video/")
    }

    /// How much of the link's answer waits for a player that reads slower
    /// than the link sends, before the link is held back.
    static let bufferLimit = 2 * 1_048_576

    private let condition = NSCondition()
    private var response: HTTPURLResponse?
    private var chunks: [Data] = []
    private var buffered = 0
    private var finished = false
    private var failure: Error?
    private var stopped = false
    private var session: URLSession?

    /// Asks `link` for `range` (the player's own Range header) and waits for
    /// its answer's head; the body follows through `next()`.
    static func open(
        _ link: String,
        range: String?,
        hint: String?,
        session configured: URLSessionConfiguration = .ephemeral,
        timeout: TimeInterval = 20
    ) throws -> (Head, LinkedMedia) {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host?.isEmpty == false else {
            throw Failure(status: 400, reason: "Bad Request", message: "Give an http or https link as url")
        }
        let configuration = configured
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        var request = URLRequest(url: url)
        if let range, range.lowercased().hasPrefix("bytes=") { request.setValue(range, forHTTPHeaderField: "Range") }
        // Bytes as they are: a length and a range count the bytes on the wire.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let relay = LinkedMedia()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: relay, delegateQueue: queue)
        relay.session = session
        session.dataTask(with: request).resume()

        let answer: HTTPURLResponse
        do {
            answer = try relay.head(timeout: timeout)
        } catch {
            relay.stop()
            throw error
        }
        let headers = answer.allHeaderFields.reduce(into: [String: String]()) { result, pair in
            if let name = pair.key as? String, let value = pair.value as? String { result[name.lowercased()] = value }
        }
        guard (200..<300).contains(answer.statusCode) || answer.statusCode == 416 else {
            relay.stop()
            throw Failure(status: 502, reason: "Bad Gateway", message: "The link answered \(answer.statusCode)")
        }
        // A range past the end says so in whatever type; the player only reads its status.
        let playable = playableType(declared: headers["content-type"], hint: hint, link: answer.url ?? url)
        guard let type = playable ?? (answer.statusCode == 416 ? "application/octet-stream" : nil) else {
            relay.stop()
            throw Failure(status: 415, reason: "Unsupported Media Type", message: "The link is not sound or video" + (headers["content-type"].map { " (\($0))" } ?? ""))
        }
        return (Self.head(status: answer.statusCode, linkHeaders: headers, type: type), relay)
    }

    /// The head the player gets: the link's own status, length and range, the
    /// type decided above, and nothing that would let the bytes be a page.
    static func head(status: Int, linkHeaders headers: [String: String], type: String) -> Head {
        var head: [String: String] = [
            "Content-Type": type,
            "Cache-Control": "no-store",
            "Content-Disposition": "attachment",
            "Content-Security-Policy": "default-src 'none'; sandbox",
        ]
        let identity = (headers["content-encoding"] ?? "identity").lowercased() == "identity"
        if identity, let length = headers["content-length"] { head["Content-Length"] = length }
        if let range = headers["content-range"] { head["Content-Range"] = range }
        if status == 206 || (headers["accept-ranges"] ?? "").lowercased() == "bytes" { head["Accept-Ranges"] = "bytes" }
        let reason = [200: "OK", 206: "Partial Content", 416: "Range Not Satisfiable"][status] ?? HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        return Head(status: status, reason: reason, headers: head)
    }

    /// The next piece of the link's answer, as soon as it has come; nil when
    /// the answer has ended — whole, cut off, or stopped.
    func next() -> Data? {
        condition.lock()
        defer { condition.unlock() }
        while chunks.isEmpty && !finished && !stopped { condition.wait() }
        guard !stopped, !chunks.isEmpty else { return nil }
        let chunk = chunks.removeFirst()
        buffered -= chunk.count
        condition.broadcast()
        return chunk
    }

    /// Lets the link go: the player went away, or the answer was refused.
    func stop() {
        condition.lock()
        stopped = true
        chunks.removeAll()
        buffered = 0
        condition.broadcast()
        let session = self.session
        self.session = nil
        condition.unlock()
        session?.invalidateAndCancel()
    }

    private func head(timeout: TimeInterval) throws -> HTTPURLResponse {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while response == nil && !finished {
            if !condition.wait(until: deadline) { break }
        }
        if let response { return response }
        if let failure { throw Failure(status: 502, reason: "Bad Gateway", message: "The link did not answer: \(failure.localizedDescription)") }
        throw Failure(status: 504, reason: "Gateway Timeout", message: "The link did not answer in \(Int(timeout)) s")
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        condition.lock()
        self.response = response as? HTTPURLResponse
        condition.broadcast()
        condition.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.lock()
        defer { condition.unlock() }
        // A player that reads slower than the link sends holds the link back.
        while buffered >= Self.bufferLimit && !stopped { condition.wait() }
        guard !stopped else { return }
        chunks.append(data)
        buffered += data.count
        condition.broadcast()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        condition.lock()
        finished = true
        failure = error
        condition.broadcast()
        condition.unlock()
        session.finishTasksAndInvalidate()
    }
}
