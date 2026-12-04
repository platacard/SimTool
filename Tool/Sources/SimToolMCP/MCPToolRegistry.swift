import Foundation

/// Every tool declared in this module, by area. An area adds its tools to its
/// own `XTools.all` and nothing here changes.
public enum MCPToolRegistry {
    public static var declared: [MCPToolDefinition] {
        ProjectTools.all
            + ScreenTools.all
            + InputTools.all
            + AppTools.all
            + TestTools.all
            + NetworkTools.all
            + LogTools.all
            + ServerTools.all
            + DeviceTools.all
            + DiagnosticsTools.all
    }

    /// The tools to serve: every declared one, or only the core set — the
    /// extended ones wait for `--all-tools`.
    public static func definitions(allTools: Bool) -> [MCPToolDefinition] {
        declared.filter { allTools || $0.exposure == .core }
    }
}
