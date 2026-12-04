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

    /// The tools to serve: those declared here, then `legacy` ones whose
    /// names no declared tool has — a declared tool shadows its bridged
    /// version of the same name. `allTools` includes the extended set.
    public static func definitions(legacy: [MCPToolDefinition] = [], allTools: Bool) -> [MCPToolDefinition] {
        let declared = Self.declared
        let names = Set(declared.map(\.name))
        let combined = declared + legacy.filter { !names.contains($0.name) }
        return combined.filter { allTools || $0.exposure == .core }
    }
}
