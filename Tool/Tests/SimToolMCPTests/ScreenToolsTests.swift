import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import SimToolMCP
import SimToolCore
import SimToolOperations

/// The screen tools: their schemas and what their calls are read into.
final class ScreenToolsTests: XCTestCase {
    private let project = ProjectContext(directory: FileManager.default.temporaryDirectory)

    private func tool(_ name: String) throws -> MCPToolDefinition {
        try XCTUnwrap(ScreenTools.all.first { $0.name == name }, name)
    }

    private func properties(_ name: String) throws -> [String: JSONValue] {
        try tool(name).tool(project: project, waitBudget: 45).inputSchema.objectValue?["properties"]?.objectValue ?? [:]
    }

    func testTheAxTreeIsFlatAndLabeledUnlessAskedOtherwise() throws {
        let definition = try tool("ax_tree")
        let defaults = ScreenTools.TreeRequest(arguments: try MCPArguments([:], for: definition))
        XCTAssertTrue(defaults.flat)
        XCTAssertTrue(defaults.labeled)
        let nested = ScreenTools.TreeRequest(arguments: try MCPArguments(["flat": false, "device": "iPhone"], for: definition))
        XCTAssertFalse(nested.flat)
        XCTAssertEqual(nested.device, "iPhone")
        XCTAssertEqual(try properties("ax_tree")["flat"]?.objectValue?["default"], .bool(true))
        XCTAssertEqual(try properties("ax_tree")["labeled"]?.objectValue?["default"], .bool(true))
        XCTAssertNil(try properties("ax_tree")["raw"], "the raw payload stays hidden")
    }

    func testAxFindNeedsItsNeedle() throws {
        let definition = try tool("ax_find")
        XCTAssertThrowsError(try MCPArguments([:], for: definition))
        XCTAssertEqual(Set(try properties("ax_find").keys), ["device", "needle"])
    }

    func testTheScreenshotKeepsItsParameters() throws {
        XCTAssertEqual(Set(try properties("screenshot").keys), ["device", "maxDimension", "display"])
        XCTAssertEqual(ScreenshotOperations.defaultMaxDimension, 1000)
    }

    func testTheCaptionSaysHowFarTheImageWasScaled() throws {
        let small = Self.png(width: 20, height: 10)
        XCTAssertEqual(ScreenshotOperations.size(of: small), "20×10")
        XCTAssertEqual(ScreenshotOperations.caption(device: "iPhone", original: small, png: small), "iPhone: 20×10 px.")
        let big = Self.png(width: 200, height: 100)
        XCTAssertTrue(ScreenshotOperations.caption(device: "iPhone", original: big, png: small).hasSuffix("scaled down from 200×100."))
        XCTAssertEqual(ScreenshotOperations.size(of: Data("not an image".utf8)), "?")
    }

    /// A PNG of a given size, drawn with CoreGraphics.
    private static func png(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
