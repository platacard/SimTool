import Foundation
import SimToolCore
import SimToolOperations

/// What the commands that are still here need of the operations layer, which
/// takes a context where they have a working directory and a terminal.

extension OperationContext {
    /// A command line's context: the project found from the working
    /// directory as a person's shell sees it, notes to stderr.
    static func cli() -> OperationContext {
        OperationContext(
            project: ProjectContext.load(explicitConfig: nil, directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)),
            caller: typedCommand(),
            note: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
        )
    }
}

/// The simulator a command acts on, booted — see the operations layer's
/// `resolveDeviceToDrive`; here with the command line's context, and the
/// consent alert naming the command as it was typed.
func resolveDeviceToDrive(_ value: String?, allowsPhysical: Bool = false) async throws -> SimulatorDevice {
    try await resolveDeviceToDrive(value, allowsPhysical: allowsPhysical, context: .cli(), consentCommand: typedCommand())
}

/// The command as it was typed, without its options: `simtool input tap`.
func typedCommand(_ arguments: [String] = CommandLine.arguments) -> String {
    (["simtool"] + arguments.dropFirst().prefix { !$0.hasPrefix("-") }.prefix(2)).joined(separator: " ")
}
