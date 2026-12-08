import Darwin
import Foundation

/// The one-time copy of a personal `.simtool/config.yml` into
/// `config.local.yml`, made the first time SimTool reads it.
///
/// Before the config had two files, `config.yml` was everybody's own and git
/// ignored it. Once a project commits a shared `config.yml`, `git pull` or a
/// checkout writes it over that personal one without a word: git takes an
/// ignored, untracked file for something it may throw away. A copy in
/// `config.local.yml` — which SimTool reads over `config.yml` — keeps those
/// settings. `config.yml` stays where it is and is read as before, so until
/// then nothing changes.
///
/// Nothing is done unless all of it holds: the file is `config.yml` in a
/// `.simtool` folder (an arbitrary `--config` file is never copied), there is
/// no `config.local.yml` beside it, and git says it does not track
/// `config.yml` in the work tree it is in. Not a git work tree, or no git to
/// ask: nothing — SimTool does not guess.
public enum LocalConfigCopy {
    /// What git says of the file.
    enum Tracking: Equatable {
        case tracked, untracked, unknown
    }

    /// Copies `shared` to `local` when it should, and returns what it said
    /// about it; nil when it copied nothing. `log` hears the one line once,
    /// at the copy — `simtool mcp` and `serve` keep their log on stderr.
    @discardableResult
    static func copyIfNeeded(
        shared: URL,
        local: URL,
        git: (URL) -> Tracking = gitTracking,
        log: (String) -> Void = { FileHandle.standardError.write(Data("simtool: \($0)\n".utf8)) }
    ) -> String? {
        guard shared.lastPathComponent == SimToolDirectory.configFileName,
              local.lastPathComponent == SimToolDirectory.localConfigFileName,
              shared.deletingLastPathComponent().lastPathComponent == SimToolDirectory.directoryName,
              shared.deletingLastPathComponent().standardizedFileURL == local.deletingLastPathComponent().standardizedFileURL
        else { return nil }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: shared.path), !fileManager.fileExists(atPath: local.path) else { return nil }
        // Asked once per process: a project whose config.yml git tracks
        // reads it on every tool call, and the answer does not change there.
        guard !state.isSettled(shared.path) else { return nil }
        guard git(shared) == .untracked else {
            state.settle(shared.path)
            return nil
        }
        guard var original = try? Data(contentsOf: shared) else {
            state.settle(shared.path)
            return nil
        }
        // The comment goes first, so a byte-order mark would land mid-file.
        if original.starts(with: [0xEF, 0xBB, 0xBF]) { original = original.dropFirst(3) }
        let note = "Copied .simtool/config.yml into config.local.yml beside it: git does not track config.yml, so a shared one committed to the project would replace yours on the next pull, and config.local.yml — yours, never committed — keeps your settings over it. Lines in config.local.yml that repeat config.yml can go."
        guard createExclusively(local, contents: header() + original) else {
            // Somebody else made it first, or the folder is not writable.
            state.settle(shared.path)
            return nil
        }
        state.settle(shared.path)
        state.record(note, for: local.deletingLastPathComponent().standardizedFileURL.path)
        log(note)
        return note
    }

    /// What this process copied into `simtoolDirectory`, to show on
    /// `project_status` and `doctor` for as long as it runs.
    public static func note(for simtoolDirectory: URL) -> String? {
        state.note(for: simtoolDirectory.standardizedFileURL.path)
    }

    /// The comment that opens the copy, saying where it came from.
    static func header(date: Date = Date()) -> Data {
        let day = ISO8601DateFormatter.string(from: date, timeZone: .current, formatOptions: [.withFullDate, .withDashSeparatorInDate])
        return Data("""
        # Copied from config.yml by SimTool \(SimToolVersion.base) on \(day). SimTool reads config.yml
        # (the project's, may be committed) and this file (yours, never committed) over it.
        # Keep what is yours here — simulator, server port… — and delete lines that repeat config.yml.


        """.utf8)
    }

    /// Writes `contents` to `url` only if nothing is there, all at once: the
    /// file appears whole or not at all, and an existing one is never
    /// replaced — a second process starting at the same moment finds it and
    /// leaves it.
    static func createExclusively(_ url: URL, contents: Data) -> Bool {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: contents) else { return false }
        defer { unlink(temporary.path) }
        // link(2) fails with EEXIST rather than replace: rename(2) would replace.
        return link(temporary.path, url.path) == 0
    }

    /// Whether git tracks `file`: `ls-files` in its folder, which works in a
    /// worktree too (`.git` a file there). Not in a work tree, a git that
    /// fails or none at all: unknown.
    static func gitTracking(_ file: URL) -> Tracking {
        let git = URL(fileURLWithPath: "/usr/bin/git")
        guard FileManager.default.isExecutableFile(atPath: git.path) else { return .unknown }
        let process = Process()
        process.executableURL = git
        process.arguments = ["-C", file.deletingLastPathComponent().path, "ls-files", "--cached", "-z", "--", file.lastPathComponent]
        // The repository is the one the file is in, whatever a hook or a
        // parent process pointed git at.
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"] { environment.removeValue(forKey: key) }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return .unknown }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return .unknown }
        return data.isEmpty ? .untracked : .tracked
    }

    private static let state = State()

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var settled: Set<String> = []
        private var notes: [String: String] = [:]

        func isSettled(_ path: String) -> Bool { lock.withLock { settled.contains(path) } }
        func settle(_ path: String) { lock.withLock { _ = settled.insert(path) } }
        func record(_ note: String, for directory: String) { lock.withLock { notes[directory] = note } }
        func note(for directory: String) -> String? { lock.withLock { notes[directory] } }
    }
}
