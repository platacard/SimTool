import Foundation

/// Log lines the capture does not keep: a stream's every message, a poll's
/// every tick — noise that would push everything else out of the buffer.
/// A line is muted when every field the rule names matches it: `subsystem`
/// and `category` whole, `contains` anywhere in the message, all without
/// regard to case.
public struct LogMuteRule: Codable, Equatable, Hashable, Sendable {
    public var subsystem: String?
    public var category: String?
    public var contains: String?

    public init(subsystem: String? = nil, category: String? = nil, contains: String? = nil) {
        self.subsystem = Self.clean(subsystem)
        self.category = Self.clean(category)
        self.contains = Self.clean(contains)
    }

    /// A rule names something to match; one that names nothing would mute
    /// every line.
    public var isEmpty: Bool { subsystem == nil && category == nil && contains == nil }

    public func matches(subsystem lineSubsystem: String?, category lineCategory: String?, message: String) -> Bool {
        guard !isEmpty else { return false }
        if let subsystem, lineSubsystem?.caseInsensitiveCompare(subsystem) != .orderedSame { return false }
        if let category, lineCategory?.caseInsensitiveCompare(category) != .orderedSame { return false }
        if let contains, message.range(of: contains, options: .caseInsensitive) == nil { return false }
        return true
    }

    public func matches(_ draft: LogEntryDraft) -> Bool {
        matches(subsystem: draft.subsystem, category: draft.category, message: draft.message)
    }

    public func matches(_ entry: LogEntry) -> Bool {
        matches(subsystem: entry.subsystem, category: entry.category, message: entry.message)
    }

    /// The rule as a person reads it: `category "Network" · "Stream received"`.
    public var summary: String {
        [subsystem.map { "subsystem \"\($0)\"" }, category.map { "category \"\($0)\"" }, contains.map { "\"\($0)\"" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private static func clean(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

/// One rule as the server holds it: where it comes from and how many lines
/// it kept out.
public struct LogMute: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable {
        /// `logs.mute` of the project's config.
        case config
        /// Set on the running server — from the viewer or its API; gone when
        /// the server stops.
        case server
    }

    public var id: String
    public var rule: LogMuteRule
    public var source: Source
    public var mutedCount: Int

    public init(id: String, rule: LogMuteRule, source: Source, mutedCount: Int = 0) {
        self.id = id
        self.rule = rule
        self.source = source
        self.mutedCount = mutedCount
    }

    enum CodingKeys: String, CodingKey { case id, subsystem, category, contains, source, mutedCount }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        rule = LogMuteRule(
            subsystem: try container.decodeIfPresent(String.self, forKey: .subsystem),
            category: try container.decodeIfPresent(String.self, forKey: .category),
            contains: try container.decodeIfPresent(String.self, forKey: .contains)
        )
        source = try container.decode(Source.self, forKey: .source)
        mutedCount = try container.decodeIfPresent(Int.self, forKey: .mutedCount) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(rule.subsystem, forKey: .subsystem)
        try container.encodeIfPresent(rule.category, forKey: .category)
        try container.encodeIfPresent(rule.contains, forKey: .contains)
        try container.encode(source, forKey: .source)
        try container.encode(mutedCount, forKey: .mutedCount)
    }
}

/// What `GET /api/v1/logs/mutes` answers: the rules and how many lines they
/// kept out of the capture.
public struct LogMutesPayload: Codable, Equatable, Sendable {
    public var mutes: [LogMute]
    public var mutedCount: Int

    public init(mutes: [LogMute], mutedCount: Int) {
        self.mutes = mutes
        self.mutedCount = mutedCount
    }
}

/// The rules a capture applies, and what each kept out. The config's come
/// and go with it; the server's stay until removed or the server stops.
public final class LogMutes: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [LogMute] = []
    private var nextId = 1
    private var configRules: [LogMuteRule] = []

    public init(config: [LogMuteRule] = []) {
        setConfig(config)
    }

    /// Whether `draft` is muted; a muted line counts for the first rule that
    /// matches it.
    public func mutes(_ draft: LogEntryDraft) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let index = entries.firstIndex(where: { $0.rule.matches(draft) }) else { return false }
        entries[index].mutedCount += 1
        return true
    }

    /// The config's rules, as it says now. A rule it still has keeps its id
    /// and its count; one it dropped goes. Answers whether anything changed.
    @discardableResult
    public func setConfig(_ rules: [LogMuteRule]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wanted = rules.filter { !$0.isEmpty }.reduce(into: [LogMuteRule]()) { if !$0.contains($1) { $0.append($1) } }
        guard wanted != configRules else { return false }
        configRules = wanted
        let kept = entries.filter { $0.source == .config }
        let config = wanted.map { rule in
            kept.first { $0.rule == rule } ?? LogMute(id: takeId(), rule: rule, source: .config)
        }
        entries = config + entries.filter { $0.source == .server }
        return true
    }

    /// A rule set on the running server. The same rule twice is the one
    /// already there.
    public func add(_ rule: LogMuteRule) throws -> LogMute {
        guard !rule.isEmpty else { throw SimToolError("A mute names a subsystem, a category or text the message contains") }
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries.first(where: { $0.rule == rule }) { return existing }
        let mute = LogMute(id: takeId(), rule: rule, source: .server)
        entries.append(mute)
        return mute
    }

    /// Removes a rule set on the server; the config's stay as long as the
    /// config has them.
    public func remove(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw SimToolError("No mute \(id) on this server") }
        guard entries[index].source == .server else {
            throw SimToolError("\(entries[index].rule.summary) comes from logs.mute in the project's config: remove it there")
        }
        entries.remove(at: index)
    }

    public func payload() -> LogMutesPayload {
        lock.lock()
        defer { lock.unlock() }
        return LogMutesPayload(mutes: entries, mutedCount: entries.reduce(0) { $0 + $1.mutedCount })
    }

    public func mutedCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.reduce(0) { $0 + $1.mutedCount }
    }

    public var rules: [LogMuteRule] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map(\.rule)
    }

    private func takeId() -> String {
        defer { nextId += 1 }
        return "m\(nextId)"
    }
}
