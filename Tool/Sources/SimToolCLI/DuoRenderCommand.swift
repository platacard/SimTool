import ArgumentParser
import Foundation
import SimToolServer
import SimToolStream

/// The 3D preview's renderer, a process of its own that the server starts
/// (`Duo3DWorker`); `--check` only loads the model, for the `doctor` tool.
struct DuoRender: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "duo-render",
        abstract: "Render an iPhone Duo's 3D preview (started by the server).",
        shouldDisplay: false
    )

    @Option var device: String?
    @Option var model: String
    @Option(help: "The cover's framebuffer, WxH.") var cover: String?
    @Option(help: "The inner panel's framebuffer, WxH.") var inner: String?
    @Flag var check = false

    func run() async throws {
        guard #available(macOS 15.0, *) else {
            FileHandle.standardError.write(Data("the 3D preview renders with RealityKit, which needs macOS 15 or newer\n".utf8))
            throw ExitCode(4)
        }
        let modelURL = URL(fileURLWithPath: model)
        if check {
            if let failure = await Duo3DWorker.check(modelURL: modelURL) {
                FileHandle.standardError.write(Data((failure + "\n").utf8))
                throw ExitCode(3)
            }
            print("ok")
            return
        }
        guard let device, let cover = Self.size(cover), let inner = Self.size(inner) else {
            throw ValidationError("duo-render needs --device, --cover and --inner")
        }
        do {
            try await Duo3DWorker.run(Duo3DWorker.Options(deviceUDID: device, modelURL: modelURL, cover: cover, inner: inner))
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            throw ExitCode(2)
        }
    }

    static func size(_ text: String?) -> (width: Int, height: Int)? {
        let parts = (text ?? "").split(separator: "x").compactMap { Int($0) }
        return parts.count == 2 && parts[0] > 0 && parts[1] > 0 ? (parts[0], parts[1]) : nil
    }
}
