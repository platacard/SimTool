import Darwin
import Foundation
import SimToolCore

/// The protocol's two channels, taken off standard input and output before
/// anything else can touch them.
///
/// Tools run in this process, so what they start inherits its descriptors.
/// Standard input is the client's JSON-RPC channel: a child that read it —
/// `simctl launch --console-pty`, xcodebuild, AXe — would swallow requests.
/// Standard output is the protocol's too: a stray `print` would corrupt a
/// message.
public struct MCPStandardStreams {
    /// The requests: a duplicate of the original standard input.
    public let input: FileHandle
    /// The responses: a duplicate of the original standard output.
    public let output: FileHandle

    /// Dups both channels with `FD_CLOEXEC`, so a detached server a tool
    /// starts does not keep the client's pipes open after this process exits
    /// — a client waiting for EOF would hang — then points standard input at
    /// `/dev/null` and standard output at standard error: whatever is printed
    /// from here on is a diagnostic, not a message.
    public static func takeOver() throws -> MCPStandardStreams {
        let protocolIn = dup(STDIN_FILENO)
        let protocolOut = dup(STDOUT_FILENO)
        guard protocolIn >= 0, protocolOut >= 0 else {
            if protocolIn >= 0 { close(protocolIn) }
            if protocolOut >= 0 { close(protocolOut) }
            throw SimToolError("simtool mcp could not take over standard input and output.")
        }
        _ = fcntl(protocolIn, F_SETFD, FD_CLOEXEC)
        _ = fcntl(protocolOut, F_SETFD, FD_CLOEXEC)
        let null = open("/dev/null", O_RDONLY)
        if null >= 0 {
            dup2(null, STDIN_FILENO)
            close(null)
        }
        dup2(STDERR_FILENO, STDOUT_FILENO)
        return MCPStandardStreams(
            input: FileHandle(fileDescriptor: protocolIn, closeOnDealloc: true),
            output: FileHandle(fileDescriptor: protocolOut, closeOnDealloc: true)
        )
    }
}
