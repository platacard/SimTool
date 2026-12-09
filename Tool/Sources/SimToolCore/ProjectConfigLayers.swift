import Foundation
import Yams

/// The files a project's config was read from, and what the personal one did
/// to the shared one — what `project_status` and `doctor` show.
public struct ProjectConfigFiles: Equatable, Sendable {
    /// The shared file (`config.yml`, or the file `--config` names), when it was read.
    public var shared: String?
    /// The personal file beside it (`config.local.yml`), when it was read.
    public var local: String?
    /// The config format the files declare (`version:`); 1 when neither says.
    public var version: Int
    /// What the personal file changes in the shared one; empty without both files.
    public var overlay: Overlay
    /// What reading the config did besides reading — the one-time copy of a
    /// personal `config.yml` into `config.local.yml` — said once per process.
    public var notes: [String]

    public init(shared: String? = nil, local: String? = nil, version: Int = ProjectConfigFormat.current, overlay: Overlay = Overlay(), notes: [String] = []) {
        self.shared = shared
        self.local = local
        self.version = version
        self.overlay = overlay
        self.notes = notes
    }

    /// The personal file's keys, by dotted path (`server.port`, `profiles.smoke`),
    /// sorted by what each does to the shared config.
    public struct Overlay: Equatable, Sendable {
        /// Keys whose shared value the personal file replaces.
        public var overrides: [String]
        /// Keys of the shared file the personal one removes with `null`.
        public var removes: [String]
        /// Keys only the personal file sets.
        public var adds: [String]
        /// Keys the personal file sets to what the shared one already says:
        /// lines that change nothing and can be deleted.
        public var repeats: [String]

        public init(overrides: [String] = [], removes: [String] = [], adds: [String] = [], repeats: [String] = []) {
            self.overrides = overrides
            self.removes = removes
            self.adds = adds
            self.repeats = repeats
        }

        /// Every key of the personal file repeats the shared file: a copy.
        public var repeatsEverything: Bool {
            overrides.isEmpty && removes.isEmpty && adds.isEmpty && !repeats.isEmpty
        }
    }

    /// What to tell the person: what reading did (a copy), and lines of the
    /// personal file that repeat the shared one.
    public var hints: [String] {
        notes + [repeatsHint].compactMap { $0 }
    }

    /// One line on which files were read, for `doctor` and messages.
    public var summary: String {
        let names = [shared, local].compactMap { $0.map { ($0 as NSString).lastPathComponent } }
        return names.joined(separator: " + ") + " (format \(version))"
    }

    /// What is worth telling the person about the personal file: lines that
    /// repeat the shared file, said as such. Nil when there is nothing.
    public var repeatsHint: String? {
        guard let local, shared != nil, !overlay.repeats.isEmpty else { return nil }
        let name = (local as NSString).lastPathComponent
        let sharedName = ((shared ?? "") as NSString).lastPathComponent
        if overlay.repeatsEverything {
            return "\(name) repeats \(sharedName) entirely: delete it, or keep only the lines that are yours (simulator, server port…)."
        }
        return "\(name) repeats \(sharedName) in \(overlay.repeats.joined(separator: ", ")): those lines change nothing and can go."
    }
}

/// The config format: the top-level `version:` of `.simtool/config.yml`.
public enum ProjectConfigFormat {
    /// The newest format this SimTool reads, and the one `project_init` writes.
    public static let current = 1
}

/// Reads the shared and the personal config file and merges them: the
/// personal file wins; mappings merge key by key, at every depth; a list or a
/// scalar is replaced whole; `null` in the personal file removes the shared
/// key. Some keys depart from that, on purpose:
///
/// - `build.workspace` and `build.project` are one choice: naming either in
///   the personal file drops the other from the shared one, or the two files
///   would together name both.
/// - `network.redact.keys` and `network.redact.sensitiveOptions` add up: what
///   the team hides stays hidden when someone adds a key of their own, and a
///   key the team adds later reaches everyone. Only `null` drops them.
/// - `logs.mute` adds up the same way: the noise the team mutes stays muted
///   beside a person's own rules.
///
/// Merging is done on YAML nodes, before anything is decoded, so a value keeps
/// its literal text (`15.0` stays `15.0`) and every key merges the same way
/// whichever field it belongs to.
enum ProjectConfigLayers {
    /// One file, parsed.
    struct Layer {
        let url: URL
        /// The document's top-level mapping, `<<` merge keys expanded; empty
        /// for a file of comments alone.
        let root: Node.Mapping
        let version: Int?

        var name: String { url.lastPathComponent }
    }

    /// Which file a value came from.
    enum Source {
        case shared, local, both
    }

    /// Keys whose lists add up instead of replacing each other.
    static let additiveLists: Set<[String]> = [
        ["network", "redact", "keys"],
        ["network", "redact", "sensitiveOptions"],
        ["logs", "mute"],
    ]

    /// Keys that are one choice between alternatives.
    static let alternatives: [[String]: Set<String>] = [["build"]: ["workspace", "project"]]

    // MARK: - Reading

    /// `overlay`: the personal file, whose `null`s remove keys of the shared
    /// one rather than being values of their own.
    static func read(_ url: URL, overlay: Bool = false) throws -> Layer {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw SimToolError("Unable to read project config at \(url.path): \(error.localizedDescription)")
        }
        let node: Node?
        do {
            // The resolver YAMLDecoder itself uses: scalars stay text until a
            // field decodes them.
            node = try Yams.compose(yaml: text, Resolver.basic.appending(.merge))
        } catch {
            throw SimToolError("Failed to parse \(url.path) as YAML: \(error.localizedDescription)")
        }
        guard let node else { return Layer(url: url, root: Node.Mapping([]), version: nil) }
        if isNull(node) { return Layer(url: url, root: Node.Mapping([]), version: nil) }
        guard case .mapping(let mapping) = normalized(node) else {
            throw SimToolError("\(url.path) must be a YAML mapping of keys (`simulator:`, `build:`…).")
        }
        // A format this SimTool does not read is said as such, before its
        // keys fail in ways that would only puzzle.
        let version = try version(in: mapping, url: url)
        // Each file decodes on its own first, so a value of the wrong type is
        // named with the file it is in.
        do {
            _ = try YAMLDecoder().decode(RawProjectConfig.self, from: Node.mapping(overlay ? withoutNulls(mapping) : mapping))
        } catch {
            throw SimToolError("Failed to parse \(url.path) as YAML: \(describe(error))")
        }
        return Layer(url: url, root: mapping, version: version)
    }

    /// The format a file declares, checked against what this SimTool reads.
    static func version(in root: Node.Mapping, url: URL) throws -> Int? {
        guard let node = root["version"], !isNull(node) else { return nil }
        let text = node.scalar?.string.trimmingCharacters(in: .whitespaces) ?? ""
        guard let version = Int(text), version >= 1 else {
            throw SimToolError("`version` in \(url.path) must be a whole number from 1 up, as in `version: \(ProjectConfigFormat.current)`; it is \(text.isEmpty ? "not a number" : "'\(text)'").")
        }
        guard version <= ProjectConfigFormat.current else {
            throw SimToolError("\(url.path) is written in config format \(version), and this SimTool (\(SimToolVersion.base)) reads formats up to \(ProjectConfigFormat.current): update SimTool (brew upgrade simtool) to read it.")
        }
        return version
    }

    /// The format the two files declare together: one may leave it out, and
    /// when both say it, they must say the same.
    static func version(shared: Layer?, local: Layer?) throws -> Int {
        if let shared, let local, let a = shared.version, let b = local.version, a != b {
            throw SimToolError("\(shared.url.path) says `version: \(a)` and \(local.name) beside it says `version: \(b)`: both describe one config, so they must agree — or leave `version` out of \(local.name).")
        }
        return shared?.version ?? local?.version ?? ProjectConfigFormat.current
    }

    // MARK: - Merging

    /// The personal file's mapping over the shared one.
    static func merge(_ base: Node.Mapping, _ overlay: Node.Mapping, path: [String] = []) -> Node.Mapping {
        var pairs = Array(base).map { ($0.key, $0.value) }
        func index(of key: String) -> Int? { pairs.firstIndex { keyName($0.0) == key } }

        if let choices = alternatives[path] {
            for chosen in Array(overlay) where choices.contains(keyName(chosen.key)) && !isNull(chosen.value) {
                for other in choices where other != keyName(chosen.key) {
                    if let at = index(of: other) { pairs.remove(at: at) }
                }
            }
        }
        for (key, value) in Array(overlay) {
            let name = keyName(key)
            if path.isEmpty, name == "version" { continue }
            let at = index(of: name)
            if isNull(value) {
                if let at { pairs.remove(at: at) }
                continue
            }
            let merged: Node
            if let at, case .mapping(let below) = pairs[at].1, case .mapping(let over) = value {
                merged = .mapping(merge(below, over, path: path + [name]))
            } else if let at, additiveLists.contains(path + [name]),
                      case .sequence(let below) = pairs[at].1, case .sequence(let over) = value {
                var items = Array(below)
                for item in over where !items.contains(where: { same($0, item) }) { items.append(item) }
                merged = .sequence(Node.Sequence(items, over.tag, over.style, over.mark))
            } else if case .mapping(let over) = value {
                // Nothing of the shared file below: the personal file's
                // `null`s there remove nothing, and are not values either.
                merged = .mapping(withoutNulls(over))
            } else {
                merged = value
            }
            if let at { pairs[at] = (pairs[at].0, merged) } else { pairs.append((key, merged)) }
        }
        return Node.Mapping(pairs, base.tag, base.style, base.mark)
    }

    /// Which file the value at `path` of the merged config came from.
    static func source(of path: [String], shared: Node.Mapping?, local: Node.Mapping?) -> Source {
        guard let local else { return .shared }
        guard let shared else { return .local }
        // The longest prefix the personal file sets decides: under a value it
        // replaced whole, everything is its.
        var prefix = path
        while !prefix.isEmpty {
            if let mine = node(at: prefix, in: local), !isNull(mine) {
                guard let theirs = node(at: prefix, in: shared), !isNull(theirs) else { return .local }
                if case .mapping = mine, case .mapping = theirs { return prefix == path ? .both : .shared }
                if additiveLists.contains(prefix) { return .both }
                return .local
            }
            prefix.removeLast()
        }
        return .shared
    }

    // MARK: - What the personal file does

    static func overlay(shared: Node.Mapping, local: Node.Mapping) -> ProjectConfigFiles.Overlay {
        var result = ProjectConfigFiles.Overlay()
        func walk(_ theirs: Node.Mapping?, _ mine: Node.Mapping, _ path: [String]) {
            for (key, value) in Array(mine) {
                let name = keyName(key)
                if path.isEmpty, name == "version" { continue }
                let here = path + [name]
                let dotted = here.joined(separator: ".")
                let existing = theirs?[name].flatMap { isNull($0) ? nil : $0 }
                if isNull(value) {
                    if existing != nil { result.removes.append(dotted) } else { result.repeats.append(dotted) }
                    continue
                }
                guard let existing else {
                    // The other alternative of a choice is replaced, not added to.
                    if let choices = alternatives[path], choices.contains(name),
                       choices.contains(where: { $0 != name && theirs?[$0].map { !isNull($0) } == true }) {
                        result.overrides.append(dotted)
                    } else {
                        result.adds.append(dotted)
                    }
                    continue
                }
                if case .mapping(let over) = value, case .mapping(let below) = existing {
                    walk(below, over, here)
                } else if same(existing, value) {
                    result.repeats.append(dotted)
                } else if additiveLists.contains(here), case .sequence(let over) = value, case .sequence(let below) = existing {
                    let new = over.contains { item in !below.contains { same($0, item) } }
                    if new { result.adds.append(dotted) } else { result.repeats.append(dotted) }
                } else {
                    result.overrides.append(dotted)
                }
            }
        }
        walk(shared, local, [])
        return result
    }

    // MARK: - Nodes

    /// `<<` merge keys expanded, as the decoder would, and a key written
    /// twice kept once — the last one, as the decoder reads it.
    static func normalized(_ node: Node) -> Node {
        switch node {
        case .mapping(let mapping):
            var pairs: [(Node, Node)] = []
            func put(_ key: Node, _ value: Node) {
                if let at = pairs.firstIndex(where: { keyName($0.0) == keyName(key) }) {
                    pairs[at] = (pairs[at].0, value)
                } else {
                    pairs.append((key, value))
                }
            }
            for (key, value) in Array(mapping) where key.tag == Tag(.merge) {
                let sources: [Node] = value.sequence.map { Array($0).reversed() } ?? [value]
                for source in sources {
                    guard case .mapping(let merged) = normalized(source) else { continue }
                    for (k, v) in Array(merged) { put(k, v) }
                }
            }
            for (key, value) in Array(mapping) where key.tag != Tag(.merge) {
                put(key, normalized(value))
            }
            return .mapping(Node.Mapping(pairs, mapping.tag, mapping.style, mapping.mark))
        case .sequence(let sequence):
            return .sequence(Node.Sequence(Array(sequence).map(normalized), sequence.tag, sequence.style, sequence.mark))
        default:
            return node
        }
    }

    /// The mapping without its `null` keys, at every depth of mappings.
    static func withoutNulls(_ mapping: Node.Mapping) -> Node.Mapping {
        let pairs: [(Node, Node)] = Array(mapping).compactMap { key, value in
            if isNull(value) { return nil }
            if case .mapping(let below) = value { return (key, .mapping(withoutNulls(below))) }
            return (key, value)
        }
        return Node.Mapping(pairs, mapping.tag, mapping.style, mapping.mark)
    }

    static func node(at path: [String], in root: Node.Mapping) -> Node? {
        var current = Node.mapping(root)
        for key in path {
            guard case .mapping(let mapping) = current, let next = mapping[key] else { return nil }
            current = next
        }
        return current
    }

    static func keyName(_ key: Node) -> String {
        key.scalar?.string ?? "\(key)"
    }

    static func isNull(_ node: Node) -> Bool {
        node.null != nil
    }

    /// The same value, as far as a config line goes: scalars by their text.
    static func same(_ a: Node, _ b: Node) -> Bool {
        switch (a, b) {
        case (.scalar(let x), .scalar(let y)):
            return isNull(a) == isNull(b) && (isNull(a) || x.string == y.string)
        case (.sequence(let x), .sequence(let y)):
            return x.count == y.count && zip(Array(x), Array(y)).allSatisfy { same($0, $1) }
        case (.mapping(let x), .mapping(let y)):
            let left = Dictionary(Array(x).map { (keyName($0.key), $0.value) }, uniquingKeysWith: { _, last in last })
            let right = Dictionary(Array(y).map { (keyName($0.key), $0.value) }, uniquingKeysWith: { _, last in last })
            return left.count == right.count && left.allSatisfy { key, value in right[key].map { same(value, $0) } ?? false }
        default:
            return false
        }
    }

    /// A decoding error, said with the key it is about.
    static func describe(_ error: Error) -> String {
        guard let decoding = error as? DecodingError else { return error.localizedDescription }
        let context: DecodingError.Context
        switch decoding {
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .keyNotFound(_, let c), .dataCorrupted(let c): context = c
        @unknown default: return error.localizedDescription
        }
        let path = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }
            .joined(separator: ".").replacingOccurrences(of: ".[", with: "[")
        return path.isEmpty ? context.debugDescription : "`\(path)`: \(context.debugDescription)"
    }
}
