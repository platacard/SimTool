import Foundation

/// What a body's first bytes say it is, when it is a picture a browser may
/// show: its media type. Told by its bytes, not by `Content-Type` — static
/// files come as `binary/octet-stream` as often as not.
public enum ImageKind {
    public static func mimeType<C: Collection>(of bytes: C) -> String? where C.Element == UInt8 {
        let head = Array(bytes.prefix(1024))
        func starts(_ magic: [UInt8], at offset: Int = 0) -> Bool {
            head.count >= offset + magic.count && Array(head[offset..<(offset + magic.count)]) == magic
        }
        if starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
        if starts([0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if starts(Array("GIF87a".utf8)) || starts(Array("GIF89a".utf8)) { return "image/gif" }
        if starts(Array("RIFF".utf8)), starts(Array("WEBP".utf8), at: 8) { return "image/webp" }
        if starts(Array("ftyp".utf8), at: 4), head.count >= 12 {
            switch String(decoding: head[8..<12], as: UTF8.self) {
            case "avif", "avis": return "image/avif"
            case "heic", "heix", "heim", "heis", "mif1", "msf1": return "image/heic"
            default: break
            }
        }
        // BMP and ICO: their magic is short, so the header's reserved zeros
        // have to hold too.
        if starts(Array("BM".utf8)), head.count >= 14, head[6...9].allSatisfy({ $0 == 0 }) { return "image/bmp" }
        if starts([0, 0, 1, 0]), head.count >= 6, head[4] != 0 || head[5] != 0 { return "image/x-icon" }
        if isSVG(head) { return "image/svg+xml" }
        return nil
    }

    /// An `<svg>` root, past an XML declaration, comments and a doctype.
    private static func isSVG(_ head: [UInt8]) -> Bool {
        var text = Substring(String(decoding: head, as: UTF8.self))
        if text.hasPrefix("\u{FEFF}") { text = text.dropFirst() }
        while true {
            text = text.drop { $0.isWhitespace }
            if text.hasPrefix("<?") || text.hasPrefix("<!--") || text.hasPrefix("<!") {
                let close = text.hasPrefix("<!--") ? "-->" : ">"
                guard let end = text.range(of: close) else { return false }
                text = text[end.upperBound...]
                continue
            }
            return text.hasPrefix("<svg") && text.dropFirst(4).first.map { $0.isWhitespace || $0 == ">" } == true
        }
    }
}

/// The pictures among recent bodies through the proxy, whole, for the
/// viewer to show: by the call and its side, within a budget, the oldest let
/// go first. A body the proxy kept only the start of is not among them.
public final class KeptImages: @unchecked Sendable {
    public struct Image: Equatable, Sendable {
        public let mimeType: String
        public let data: Data

        public init(mimeType: String, data: Data) {
            self.mimeType = mimeType
            self.data = data
        }
    }

    public static let defaultBudget = 64 * 1_048_576
    public let budget: Int
    private let lock = NSLock()
    private var images: [String: Image] = [:]
    private var order: [String] = []
    private var size = 0

    public init(budget: Int = KeptImages.defaultBudget) {
        self.budget = budget
    }

    func keep(_ image: Image, id: String, side: String) {
        guard image.data.count <= budget else { return }
        let key = Self.key(id, side)
        lock.withLock {
            if let old = images.removeValue(forKey: key) {
                size -= old.data.count
                order.removeAll { $0 == key }
            }
            images[key] = image
            order.append(key)
            size += image.data.count
            while size > budget, !order.isEmpty {
                if let gone = images.removeValue(forKey: order.removeFirst()) { size -= gone.data.count }
            }
        }
    }

    public func image(id: String, side: String) -> Image? {
        lock.withLock { images[Self.key(id, side)] }
    }

    private static func key(_ id: String, _ side: String) -> String { id + "|" + side }
}
