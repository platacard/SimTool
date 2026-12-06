import Foundation
import SimToolCore
import SimToolOperations

/// The input tools: declared here, run in-process.
enum InputTools {
    static let all: [MCPToolDefinition] = [
        tap, longPress, type, paste, swipe, scroll, button, keyboard, tapAndWait,
        fling, drag, pose, rotate,
    ]

    private static let directions = TouchDirection.allCases.map(\.rawValue)

    // MARK: - Declarations

    static let tap = MCPToolDefinition(
        name: "input_tap",
        title: "Tap",
        summary: "Tap screen coordinates (`x`, `y`) or an accessibility target (`id`, `label`).",
        annotations: .acts,
        parameters: [.device] + point + target,
        run: { arguments, context in try await perform("input_tap", arguments, context) }
    )

    static let longPress = MCPToolDefinition(
        name: "input_long_press",
        title: "Long press",
        summary: "Touch down, hold, and release on screen coordinates (`x`, `y`) or an accessibility target (`id`, `label`).",
        annotations: .acts,
        parameters: [.device] + point + target + [
            .number("duration", "Hold duration in seconds (UIKit needs more than 0.5).", default: InputRequest.defaultLongPressDuration),
        ],
        run: { arguments, context in try await perform("input_long_press", arguments, context) }
    )

    static let type = MCPToolDefinition(
        name: "input_type",
        title: "Type text",
        summary: "Type text into the focused field (US-keyboard characters only; input_paste takes any text).",
        annotations: .acts,
        parameters: [
            .string("text", "The text to type.", required: true),
            .device,
        ],
        run: { arguments, context in try await perform("input_type", arguments, context) }
    )

    static let paste = MCPToolDefinition(
        name: "input_paste",
        title: "Paste text or an image",
        summary: "Paste text, or an image, into the focused field through the simulator clipboard.",
        details: """
        Unlike input_type, which only reaches US-keyboard characters, any text works: Cyrillic, accents, emoji, several lines. The text goes onto the simulator clipboard and ⌘V is pressed; the foreground app is granted "Paste from Other Apps" so iOS does not ask to allow it. Fails when no text field changed and no keyboard is up — tap a text field first. With `image` the clipboard holds that image instead (Xcode 27 or newer); only fields that take images react — a plain text field ignores it.
        """,
        annotations: .acts,
        parameters: [
            .string("text", "Text to paste. Omit it and pass `image` instead."),
            .string("image", "Image file to paste instead of text (PNG, JPEG, HEIC, GIF, …), a path in the project or absolute."),
            .device,
        ],
        run: { arguments, context in try await perform("input_paste", arguments, context) }
    )

    static let swipe = MCPToolDefinition(
        name: "input_swipe",
        title: "Swipe",
        summary: "Move a finger from one point to another.",
        details: "The finger moves at `velocity` points per second (or covers the distance in `duration` seconds; 600 pt/s by default), then rests `hold` seconds before lifting. The default quarter-second rest leaves a scroll view where the finger stopped; a `hold` of 0 lifts in motion, so the content keeps going.",
        annotations: .acts,
        parameters: [.device] + span + [
            .number("duration", "Seconds the move takes."),
            .number("velocity", "Finger speed in points per second."),
            .number("hold", "Seconds the finger rests at the end before lifting (default 0.25)."),
        ],
        run: { arguments, context in try await perform("input_swipe", arguments, context) }
    )

    static let scroll = MCPToolDefinition(
        name: "input_scroll",
        title: "Scroll",
        summary: "Scroll the content by a distance and leave it there.",
        details: "The direction is the way the finger moves: `up` drags the content up, revealing what is below. It starts 25% inside the screen (or at `x`/`y`), travels `distance` points plus the ~10 pt a scroll view's pan swallows (half the screen by default), slows down and rests before lifting, so there is no inertia.",
        annotations: .acts,
        parameters: [
            .choice("direction", "up, down, left or right — the way the finger moves.", directions, required: true),
            .device,
            .number("distance", "How far the content moves, in points."),
            .number("x", "Start X in screen points."),
            .number("y", "Start Y in screen points."),
        ],
        run: { arguments, context in try await perform("input_scroll", arguments, context) }
    )

    static let button = MCPToolDefinition(
        name: "input_button",
        title: "Press a hardware button",
        summary: "Press a hardware button.",
        annotations: .acts,
        parameters: [
            .string("name", "home, app-switcher (Home pressed twice), lock, side-button, siri, apple-pay — a physical device takes home, lock and siri", required: true),
            .device,
        ],
        run: { arguments, context in try await perform("input_button", arguments, context) }
    )

    static let keyboard = MCPToolDefinition(
        name: "input_keyboard",
        title: "Software keyboard",
        summary: "Show, hide or toggle the software keyboard.",
        details: "Presses Eject, as Simulator.app's Toggle Software Keyboard does. `show` and `hide` confirm the keyboard on screen (or off it) in the accessibility tree; `show` fails when no text field is focused — tap one first. `toggle` presses once and checks nothing.",
        annotations: .acts,
        parameters: [
            .choice("action", "show, hide or toggle", InputRequest.KeyboardAction.allCases.map(\.rawValue), required: true),
            .device,
        ],
        run: { arguments, context in try await perform("input_keyboard", arguments, context) }
    )

    static let fling = MCPToolDefinition(
        name: "input_fling",
        title: "Fling",
        summary: "Flick the content: ~200 points lifted in motion, so it keeps going.",
        details: "The direction is the way the finger moves: `up` throws the content up.",
        annotations: .acts,
        exposure: .extended,
        parameters: [
            .choice("direction", "up, down, left or right — the way the finger moves.", directions, required: true),
            .device,
            .string("speed", "slow (750 pt/s), normal (1000), fast (1250) or points per second.", default: InputRequest.defaultFlingSpeed),
            .number("x", "Start X in screen points."),
            .number("y", "Start Y in screen points."),
        ],
        run: { arguments, context in try await perform("input_fling", arguments, context) }
    )

    static let drag = MCPToolDefinition(
        name: "input_drag",
        title: "Drag",
        summary: "Press until the item lifts, carry it, and drop it.",
        details: "Long-press-and-drag: reordering lists, moving items, dragging handles. The finger rests `press` seconds (0.8) so the item lifts, moves at `velocity` points per second (300), and rests `hold` seconds (0.5) before dropping.",
        annotations: .acts,
        exposure: .extended,
        parameters: [.device] + span + [
            .number("press", "Seconds the finger rests before moving."),
            .number("velocity", "Finger speed in points per second."),
            .number("hold", "Seconds the finger rests at the end before lifting."),
        ],
        run: { arguments, context in try await perform("input_drag", arguments, context) }
    )

    static let pose = MCPToolDefinition(
        name: "input_pose",
        title: "Fold an iPhone Duo",
        summary: "Fold an iPhone Duo — closed, book, open or a hinge angle — or show how it is folded.",
        details: "Closed (0°) lights the cover; book (130°) and open (180°) the inner panel. The hinge is swept there as a hand would fold it, and the tool answers once the device reports the pose — or fails, saying what it reports instead. Without a pose it answers with the fold: the hinge angle, SpringBoard's posture and the lit panel.",
        annotations: .acts,
        exposure: .extended,
        parameters: [
            .string("pose", "closed, book, open, or a hinge angle from 0 to 180. Omit it to read the fold."),
            .device,
        ],
        run: { arguments, context in try await perform("input_pose", arguments, context) }
    )

    static let rotate = MCPToolDefinition(
        name: "input_rotate",
        title: "Rotate the device",
        summary: "Turn the device — portrait, landscape-left, landscape-right, upside-down, or left / right a quarter — or show how it is held.",
        details: "As Simulator.app's Rotate Left (⌘←) and Rotate Right (⌘→): the device turns and the app follows if it supports the orientation. The tool answers once the device reports the turn. Touches, the accessibility tree and screenshots then read the picture as it is turned.",
        annotations: .acts,
        exposure: .extended,
        parameters: [
            .string("orientation", "portrait, landscape-left, landscape-right, upside-down, left or right. Omit it to read the orientation."),
            .device,
        ],
        run: { arguments, context in try await perform("input_rotate", arguments, context) }
    )

    static let tapAndWait = MCPToolDefinition(
        name: "tap_and_wait",
        title: "Tap, then wait for an element",
        summary: "input_tap and then ax_wait in one call: tap an element (`id`, `label`) or a point (`x`, `y`), then wait for the element the tap should bring (`waitId`, `waitLabel`, `waitText`), or for one to go (`gone`). What already matched before the tap does not count — the wait is for something new; for an element that stays, ax_wait.",
        annotations: .acts,
        parameters: [
            .string("id", "Accessibility identifier to tap."),
            .string("label", "Accessibility label to tap."),
            .number("x", "X to tap, in screen points."),
            .number("y", "Y to tap, in screen points."),
            .string("waitId", "Accessibility identifier to wait for."),
            .string("waitLabel", "Accessibility label to wait for."),
            .string("waitText", "Text to wait for in a label, value or title."),
            .flag("gone", "Wait for that element to disappear instead."),
            .number("timeout", "Seconds to wait after the tap (default 10, at most 45)."),
            .device,
        ],
        run: { arguments, context in
            let request = try tapAndWaitRequest(arguments)
            let result = try await AccessibilityOperations.tapAndWait(request, budget: context.waitBudget, context: context.operation)
            return .payload(result.payload, isError: result.isError)
        }
    )

    // MARK: - Shared parameters

    private static let point: [MCPParameter] = [
        .number("x", "X coordinate in screen points."),
        .number("y", "Y coordinate in screen points."),
    ]

    private static let target: [MCPParameter] = [
        .string("id", "Accessibility identifier."),
        .string("label", "Accessibility label."),
    ]

    /// The two ends of a move.
    private static let span: [MCPParameter] = [
        .number("startX", "Start X in screen points.", required: true),
        .number("startY", "Start Y in screen points.", required: true),
        .number("endX", "End X in screen points.", required: true),
        .number("endY", "End Y in screen points.", required: true),
    ]

    // MARK: - Request

    private static func perform(_ name: String, _ arguments: MCPArguments, _ context: MCPToolContext) async throws -> MCPToolOutput {
        let request = try request(for: name, arguments)
        return .payload(try await InputOperations.perform(request, context: context.operation))
    }

    /// A call to one of the input tools, read and checked — what the command
    /// line's options and `validate()` settled.
    static func request(for tool: String, _ arguments: MCPArguments) throws -> InputRequest {
        let device = arguments.string("device")
        let action: InputRequest.Action
        switch tool {
        case "input_tap":
            action = .tap(x: arguments.double("x"), y: arguments.double("y"), id: arguments.string("id"), label: arguments.string("label"))
        case "input_long_press":
            action = .longPress(
                x: arguments.double("x"), y: arguments.double("y"), id: arguments.string("id"), label: arguments.string("label"),
                duration: arguments.double("duration") ?? InputRequest.defaultLongPressDuration
            )
        case "input_type":
            action = .type(text: try arguments.requiredString("text"))
        case "input_paste":
            action = .paste(text: arguments.string("text"), image: arguments.string("image"))
        case "input_swipe":
            action = .swipe(
                startX: try number(arguments, "startX"), startY: try number(arguments, "startY"),
                endX: try number(arguments, "endX"), endY: try number(arguments, "endY"),
                duration: arguments.double("duration"), velocity: arguments.double("velocity"), hold: arguments.double("hold")
            )
        case "input_scroll":
            action = .scroll(direction: try direction(arguments), distance: arguments.double("distance"), x: arguments.double("x"), y: arguments.double("y"))
        case "input_fling":
            action = .fling(
                direction: try direction(arguments),
                velocity: try InputRequest.flingVelocity(arguments.string("speed") ?? InputRequest.defaultFlingSpeed),
                x: arguments.double("x"), y: arguments.double("y")
            )
        case "input_drag":
            action = .drag(
                startX: try number(arguments, "startX"), startY: try number(arguments, "startY"),
                endX: try number(arguments, "endX"), endY: try number(arguments, "endY"),
                press: arguments.double("press"), velocity: arguments.double("velocity"), hold: arguments.double("hold")
            )
        case "input_button":
            action = .button(name: try arguments.requiredString("name"))
        case "input_keyboard":
            let name = try arguments.requiredString("action")
            guard let keyboard = InputRequest.KeyboardAction(rawValue: name) else { throw SimToolError("`action` is show, hide or toggle, not \"\(name)\".") }
            action = .keyboard(keyboard)
        case "input_pose":
            action = .pose(arguments.string("pose"))
        case "input_rotate":
            action = .rotate(arguments.string("orientation"))
        default:
            throw SimToolError("\(tool) is not an input tool.")
        }
        return try InputRequest(device: device, action: action)
    }

    /// A `tap_and_wait` call, read and checked.
    static func tapAndWaitRequest(_ arguments: MCPArguments) throws -> TapAndWaitRequest {
        try TapAndWaitRequest(
            device: arguments.string("device"),
            x: arguments.double("x"), y: arguments.double("y"), id: arguments.string("id"), label: arguments.string("label"),
            wait: ElementTarget(id: arguments.string("waitId"), label: arguments.string("waitLabel"), text: arguments.string("waitText")),
            gone: arguments.bool("gone") ?? false,
            timeout: arguments.double("timeout")
        )
    }

    private static func number(_ arguments: MCPArguments, _ name: String) throws -> Double {
        guard let value = arguments.double(name) else { throw SimToolError("`\(name)` is required.") }
        return value
    }

    private static func direction(_ arguments: MCPArguments) throws -> TouchDirection {
        let name = try arguments.requiredString("direction")
        guard let direction = TouchDirection(rawValue: name) else { throw SimToolError("`direction` is up, down, left or right, not \"\(name)\".") }
        return direction
    }
}
