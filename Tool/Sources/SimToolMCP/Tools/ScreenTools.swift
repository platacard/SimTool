import Foundation
import SimToolCore
import SimToolOperations

/// The screen tools: reading what the simulator shows.
enum ScreenTools {
    static let all: [MCPToolDefinition] = [screenshot, axTree, axFind, axWait]

    static let screenshot = MCPToolDefinition(
        name: "screenshot",
        title: "Screenshot",
        summary: "The simulator's screen as a PNG image (a physical device's screen is not shown). The image is scaled down to `maxDimension` pixels on its longer side; taps take screen points, which ax_tree reports frames in. Right after a launch the screen is often still the splash: take another, or ax_wait for what should be there.",
        annotations: .reads,
        parameters: [
            .device,
            .integer("maxDimension", "Longest side of the image in pixels (default 1000)."),
            .string("display", "One screen of a device with several (an iPhone Duo): simctl's name for it, as primary-1."),
        ],
        run: { arguments, context in
            let shot = try await ScreenshotOperations.capture(
                device: arguments.string("device"),
                display: arguments.string("display"),
                maxDimension: try arguments.int("maxDimension"),
                context: context.operation
            )
            return .image(shot.png, mimeType: "image/png", caption: shot.caption)
        }
    )

    static let axTree = MCPToolDefinition(
        name: "ax_tree",
        title: "Accessibility tree",
        summary: "The simulator's accessibility tree, with every frame in screen points — where input_tap taps.",
        details: "On an iPhone Duo an app in a compatibility window, and SpringBoard on the open panel, report frames in their own space in AXe's own output; this tool gives them on the screen.",
        annotations: .reads,
        parameters: [
            .device,
            .flag("flat", "Answer a flat node list instead of the nested tree.", default: true),
            .flag("labeled", "With `flat`, keep only nodes that carry an identifier, label, value, or title.", default: true),
        ],
        run: { arguments, context in
            let request = TreeRequest(arguments: arguments)
            let payload = try await AccessibilityOperations.tree(device: request.device, flat: request.flat, labeled: request.labeled, context: context.operation)
            return .payload(payload)
        }
    )

    /// An `ax_tree` call, read.
    struct TreeRequest: Equatable {
        var device: String?
        var flat: Bool
        var labeled: Bool

        init(arguments: MCPArguments) {
            device = arguments.string("device")
            flat = arguments.bool("flat") ?? true
            labeled = arguments.bool("labeled") ?? true
        }
    }

    static let axFind = MCPToolDefinition(
        name: "ax_find",
        title: "Find in the accessibility tree",
        summary: "Find the accessibility nodes whose text contains `needle`, with their paths and frames.",
        annotations: .reads,
        parameters: [
            .string("needle", "Text to look for, case-insensitive.", required: true),
            .device,
        ],
        run: { arguments, context in
            let payload = try await AccessibilityOperations.find(device: arguments.string("device"), needle: try arguments.requiredString("needle"), context: context.operation)
            return .payload(payload)
        }
    )

    static let elementParameters: [MCPParameter] = [
        .string("id", "Accessibility identifier."),
        .string("label", "Accessibility label."),
        .string("text", "Text in a label, value or title, case-insensitive."),
    ]

    static let axWait = MCPToolDefinition(
        name: "ax_wait",
        title: "Wait for an element",
        summary: "Waits until an element is on screen — or, with `gone`, until it is not — by reading the accessibility tree again and again. Name it by `id`, `label` or `text`. Answers with the element and its frame in screen points, or fails with what is on screen.",
        annotations: .reads,
        parameters: elementParameters + [
            .flag("gone", "Wait for the element to disappear instead."),
            .number("timeout", "Seconds to wait (default 10, at most 45)."),
            .device,
        ],
        run: { arguments, context in
            let request = try waitRequest(arguments)
            let result = try await AccessibilityOperations.wait(request, budget: context.waitBudget, context: context.operation)
            return .payload(result.payload, isError: result.isError)
        }
    )

    /// An `ax_wait` call, read and checked.
    static func waitRequest(_ arguments: MCPArguments) throws -> WaitRequest {
        try WaitRequest(
            device: arguments.string("device"),
            target: ElementTarget(id: arguments.string("id"), label: arguments.string("label"), text: arguments.string("text")),
            gone: arguments.bool("gone") ?? false,
            timeout: arguments.double("timeout")
        )
    }
}
