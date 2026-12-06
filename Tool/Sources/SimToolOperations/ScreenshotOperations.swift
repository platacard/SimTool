import Foundation
import ImageIO
import SimToolCore

/// What `screenshot` answers with: the PNG, and a line saying what it is.
public struct ScreenshotResult: Sendable {
    public var png: Data
    public var caption: String
}

public enum ScreenshotOperations {
    public static let defaultMaxDimension = 1000

    /// The simulator's screen, scaled down to `maxDimension` pixels on its
    /// longer side (at least 64). A physical device's screen is not shown
    /// (see docs/physical-devices.md), so this refuses it.
    public static func capture(device value: String?, display: String?, maxDimension: Int?, context: OperationContext) async throws -> ScreenshotResult {
        let limit = max(64, maxDimension ?? defaultMaxDimension)
        let device = try await resolveDeviceToDrive(value, context: context)
        let original = try await SimulatorScreenshotClient.png(deviceUDID: device.udid, display: display)
        let png = try SimulatorScreenshotClient.downscaled(pngData: original, maxDimension: limit)
        return ScreenshotResult(png: png, caption: caption(device: device.name, original: original, png: png))
    }

    /// What the image is, and how far it was scaled down.
    public static func caption(device: String, original: Data, png: Data) -> String {
        let scaled = png.count == original.count ? "" : ", scaled down from \(size(of: original))"
        return "\(device): \(size(of: png)) px\(scaled)."
    }

    public static func size(of data: Data) -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return "?" }
        return "\(width)×\(height)"
    }
}
