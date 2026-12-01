import ArgumentParser
import Foundation
import SimToolCore

/// `simtool axe …`: the AXe SimTool runs — its own in a release — with the
/// arguments as given. A release carries AXe in `libexec/axe` rather than in
/// PATH, so this is how to reach it: `simtool axe doctor --udid <udid>`.
struct AxeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "axe",
        abstract: "Run the AXe SimTool runs — its own in a release — with these arguments.",
        discussion: """
        SimTool drives the accessibility tree, typing and buttons, and every physical iPhone or iPad
        through AXe (https://github.com/cameroncooke/AXe). A release carries its own — AXe's release
        with SimTool's patches — beside the simtool binary; SIMTOOL_AXE names another, and a build
        without one takes axe from PATH. `simtool doctor` says which.

          simtool axe doctor --udid <udid>     whether a device is ready, and what to do if not
          simtool axe list-devices
          simtool axe --version
        """
    )

    @Argument(parsing: .captureForPassthrough, help: "AXe's arguments.")
    var arguments: [String] = []

    func run() async throws {
        let axe = try await AxeClient.url()
        // AXe in this process's place: its own output, exit status and Ctrl+C.
        let argv = ([axe.path] + arguments).map { strdup($0) } + [nil]
        execv(axe.path, argv)
        let reason = String(cString: strerror(errno))
        throw SimToolError("Could not run \(axe.path): \(reason)")
    }
}
