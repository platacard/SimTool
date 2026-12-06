import Foundation
import SimToolCore

/// What an operation runs with: the project, who is calling, and where it
/// says how it is going. An operation reads nothing from the environment it
/// could be handed instead — no working directory, no argv, no terminal.
public struct OperationContext: Sendable {
    public var project: ProjectContext
    /// The tool's name: the consent text for a physical device, and the
    /// source the viewer shows for what the tool does.
    public var caller: String
    /// A step of a long call, for the client: `notifications/progress`.
    public var progress: @Sendable (String) -> Void
    /// A line for the answer's notes — what the command line printed to stderr.
    public var note: @Sendable (String) -> Void
    /// SimTool's own executable, for `serve --detached-child` and the reaper.
    public var executable: URL

    public init(
        project: ProjectContext,
        caller: String,
        progress: @escaping @Sendable (String) -> Void = { _ in },
        note: @escaping @Sendable (String) -> Void = { _ in },
        executable: URL = SelfExecutable.url
    ) {
        self.project = project
        self.caller = caller
        self.progress = progress
        self.note = note
        self.executable = executable
    }
}
