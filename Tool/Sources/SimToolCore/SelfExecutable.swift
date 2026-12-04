import Foundation

/// SimTool's own executable — what a process it starts from itself runs:
/// `serve --detached-child`, the lease reaper, the Duo renderer. Resolved in
/// one place: the bundle's executable when there is one, else `argv[0]`.
public enum SelfExecutable {
    public static var url: URL {
        Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    }
}
