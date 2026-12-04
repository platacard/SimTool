import Foundation
import ImageIO
import SimToolCore
import SimToolOperations

/// The screen tools: reading what the simulator shows.
enum ScreenTools {
    static let all: [MCPToolDefinition] = [screenshot]

    static let screenshot = MCPToolDefinition(
        name: "screenshot",
        title: "Screenshot",
        summary: "The simulator's screen as a PNG image (a physical device's screen is not shown). The image is scaled down to `maxDimension` pixels on its longer side; taps take screen points, which ax_tree reports frames in.",
        annotations: .reads,
        parameters: [
            .device,
            .integer("maxDimension", "Longest side of the image in pixels (default 1000)."),
            .string("display", "One screen of a device with several (an iPhone Duo): simctl's name for it, as primary-1."),
        ],
        run: { arguments, context in
            let maxDimension = max(64, try arguments.int("maxDimension") ?? 1000)
            // A physical device's screen is not shown (see docs/physical-devices.md).
            let device = try await resolveDeviceToDrive(arguments.string("device"), context: context.operation)
            let original = try await SimulatorScreenshotClient.png(deviceUDID: device.udid, display: arguments.string("display"))
            let png = try SimulatorScreenshotClient.downscaled(pngData: original, maxDimension: maxDimension)
            return .image(png, mimeType: "image/png", caption: caption(device: device.name, original: original, png: png))
        }
    )

    /// What the image is, and how far it was scaled down.
    static func caption(device: String, original: Data, png: Data) -> String {
        let scaled = png.count == original.count ? "" : ", scaled down from \(size(of: original))"
        return "\(device): \(size(of: png)) px\(scaled)."
    }

    static func size(of data: Data) -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return "?" }
        return "\(width)×\(height)"
    }
}
