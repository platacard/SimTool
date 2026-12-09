import Foundation

/// The per-project `.simtool/` directory: the project config, build checksum
/// metadata, and test sessions all live here. Discovered by walking up from
/// the invocation directory; created lazily on first write, together with a
/// `.gitignore` that keeps all of it out of git but the shared `config.yml`.
public enum SimToolDirectory {
    public static let directoryName = ".simtool"
    /// The project's config, shared: the file a project commits.
    public static let configFileName = "config.yml"
    /// The personal config beside it, read over the shared one; never committed.
    public static let localConfigFileName = "config.local.yml"

    /// What a new `.simtool` folder's `.gitignore` says: nothing in it goes
    /// into git but the shared config and this file — not the personal
    /// config, the build cache, test sessions or launch history.
    public static let gitignoreContents = """
        # Written by SimTool. Only the shared config.yml (and this file) belong in git;
        # config.local.yml, caches, test sessions and launch history stay on this Mac.
        *
        !/.gitignore
        !/config.yml

        """

    /// The `.gitignore` an older SimTool wrote, which ignores the shared config too.
    public static let legacyGitignoreContents = "*\n"

    /// The personal file paired with a config file: `config.local.yml` beside
    /// `config.yml`, `foo.local.yml` beside `foo.yml`.
    public static func localConfig(pairedWith config: URL) -> URL {
        let name = config.lastPathComponent
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let paired = ext.isEmpty ? "\(name).local" : "\(base).local.\(ext)"
        return config.deletingLastPathComponent().appendingPathComponent(paired)
    }

    /// First existing `.simtool` directory walking up from `startDirectory`.
    ///
    /// Walks using filesystem path strings rather than `URL` path
    /// manipulation: `NSString.deletingLastPathComponent` converges
    /// deterministically at the root ("/" -> "/"), whereas
    /// `URL.deletingLastPathComponent()` does not reach a `.path` fixed point
    /// on newer Foundation `URL` backends, which would loop forever.
    public static func locate(
        startDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) -> URL? {
        var directory = startDirectory.standardizedFileURL.path
        while true {
            let candidate = (directory as NSString).appendingPathComponent(directoryName)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), isDirectory.boolValue {
                return URL(fileURLWithPath: candidate, isDirectory: true).standardizedFileURL
            }
            let parent = (directory as NSString).deletingLastPathComponent
            if parent == directory { return nil }
            directory = parent
        }
    }

    /// The located `.simtool` directory, or `<startDirectory>/.simtool` when
    /// none exists anywhere up the tree. Does not touch the filesystem; the
    /// fallback is created later, on first write, via `ensure`.
    public static func resolve(
        startDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) -> URL {
        locate(startDirectory: startDirectory)
            ?? startDirectory.standardizedFileURL.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Creates the directory (with intermediates) and a `.gitignore` that
    /// ignores everything in it but the shared `config.yml` and itself. An
    /// existing `.gitignore` is never overwritten — user edits win.
    public static func ensure(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let gitignore = directory.appendingPathComponent(".gitignore")
        if !FileManager.default.fileExists(atPath: gitignore.path) {
            try Data(gitignoreContents.utf8).write(to: gitignore, options: [.atomic])
        }
    }

    /// Whether the folder's `.gitignore` is the one an older SimTool wrote,
    /// which keeps the shared `config.yml` out of git as well.
    public static func hasLegacyGitignore(_ directory: URL) -> Bool {
        let gitignore = directory.appendingPathComponent(".gitignore")
        return (try? String(contentsOf: gitignore, encoding: .utf8)) == legacyGitignoreContents
    }

    /// Ensures the nearest `.simtool` ancestor of `path` (including `path`
    /// itself). No-op when `path` is not inside a `.simtool` directory, so
    /// stores rooted at arbitrary paths (test fixtures) stay untouched.
    public static func ensureEnclosing(_ path: URL) throws {
        var directory = path.standardizedFileURL.path
        while true {
            if (directory as NSString).lastPathComponent == directoryName {
                try ensure(URL(fileURLWithPath: directory, isDirectory: true))
                return
            }
            let parent = (directory as NSString).deletingLastPathComponent
            if parent == directory { return }
            directory = parent
        }
    }

    /// `<.simtool>/build` — per-project build checksum metadata.
    public static func buildMetadataDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent("build", isDirectory: true)
    }

    /// `<.simtool>/launch-history/<device>.json` — the apps launched on a device
    /// through SimTool, how, and by whom.
    public static func launchHistoryFile(in directory: URL, deviceUDID: String) -> URL {
        let safe = String(deviceUDID.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" })
        return directory.appendingPathComponent("launch-history", isDirectory: true).appendingPathComponent(safe + ".json")
    }

    /// `<.simtool>/test-sessions` — recorded agent test sessions.
    public static func testSessionsDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent("test-sessions", isDirectory: true)
    }

    /// `<.simtool>/performance` — a physical device's performance recordings, kept to be compared.
    public static func performanceDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent("performance", isDirectory: true)
    }

    /// `<.simtool>/tests` — declarative YAML UI tests for the `test_run` tool.
    public static func testsDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent("tests", isDirectory: true)
    }
}
