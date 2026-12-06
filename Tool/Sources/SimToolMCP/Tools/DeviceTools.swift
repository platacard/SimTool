import Foundation
import SimToolCore
import SimToolOperations

/// The device tools: the simulator's settings and switches, its camera and
/// network, and slimming it. All of them are in the extended set.
enum DeviceTools {
    static let all: [MCPToolDefinition] = [
        ui, debug, biometrics, push, statusBar, location, settings, permissions, keychain, camera, networkCondition, deviceSlim,
    ]

    private static let changes = MCPToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: false)

    // MARK: - ui

    static let ui = MCPToolDefinition(
        name: "ui",
        title: "Appearance and accessibility settings",
        summary: "Read or change the appearance, the text size, and the accessibility settings: contrast, motion, transparency, VoiceOver, color filters, Liquid Glass.",
        details: """
        Without `setting` it reads them all; with `setting` it reads one, and with `setting` and `value` it changes it:

          appearance           light|dark
          text-size            extra-small … extra-extra-extra-large, accessibility-medium … accessibility-extra-extra-extra-large (or xs … xxxl, ax1 … ax5, default, bigger, smaller)
          contrast             on|off   (Increase Contrast)
          reduce-motion        on|off
          reduce-transparency  on|off
          button-shapes        on|off
          voiceover            on|off   (the first time, iOS shows its VoiceOver Gestures sheet)
          color-filter         none|grayscale|protanopia|deuteranopia|tritanopia
          liquid-glass         clear|tinted   (iOS 26 and later)

        Color filters change the setting apps read; the simulator's screen, and so screenshots and the stream, show no filter.
        """,
        annotations: changes,
        exposure: .extended,
        parameters: [
            .string("setting", "A setting from the list above. Omit it to read every setting."),
            .string("value", "The new value. Omit it to read the setting."),
            .device,
        ],
        run: { arguments, context in
            let request = try Self.uiRequest(from: arguments)
            return .payload(try await DeviceSettingsOperations.ui(request, context: context.operation))
        }
    )

    static func uiRequest(from arguments: MCPArguments) throws -> UIRequest {
        try UIRequest(setting: arguments.string("setting"), value: arguments.string("value"), device: arguments.string("device"))
    }

    // MARK: - debug

    static let debug = MCPToolDefinition(
        name: "debug",
        title: "Simulator debug switches",
        summary: "Simulator.app's Debug menu: slow animations, the render server's debug colours, a memory warning.",
        details: "Without `option` it reads every switch; with `option` it reads one, and with `option` and `state` (on or off) it flips it. Options: slow-animations, color-blended, color-copies, color-misaligned, color-offscreen. The option memory-warning sends a memory warning to every app. The colours stay on until turned off (or the simulator reboots).",
        annotations: changes,
        exposure: .extended,
        parameters: [
            .string("option", "An option, or memory-warning. Omit it to read every switch."),
            .string("state", "on or off. Omit it to read the option."),
            .device,
        ],
        run: { arguments, context in
            let request = try Self.debugRequest(from: arguments)
            return .payload(try await DeviceSettingsOperations.debug(request, context: context.operation))
        }
    )

    static func debugRequest(from arguments: MCPArguments) throws -> DebugRequest {
        try DebugRequest(option: arguments.string("option"), state: arguments.string("state"), device: arguments.string("device"))
    }

    // MARK: - biometrics

    static let biometrics = MCPToolDefinition(
        name: "biometrics",
        title: "Face ID and Touch ID",
        summary: "Enroll Face ID or Touch ID, or answer the prompt on screen with a matching or non-matching face or finger.",
        details: "match and nomatch answer a Face ID or Touch ID prompt the app has up — the sensor is the device type's. Enrollment is what LAContext.canEvaluatePolicy reads; without an action it is read.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: false),
        exposure: .extended,
        parameters: [
            .string("action", "enroll, unenroll, match or nomatch. Omit it to read the sensor and whether it is enrolled."),
            .device,
        ],
        run: { arguments, context in
            let request = try Self.biometricsRequest(from: arguments)
            return .payload(try await DeviceSettingsOperations.biometrics(request, context: context.operation))
        }
    )

    static func biometricsRequest(from arguments: MCPArguments) throws -> BiometricsRequest {
        try BiometricsRequest(action: arguments.string("action"), device: arguments.string("device"))
    }

    // MARK: - push

    static let push = MCPToolDefinition(
        name: "push",
        title: "Send a push notification",
        summary: "Send a push notification to an app (simctl push).",
        details: "The payload is a JSON object with an `aps` dictionary, at most 4096 bytes: a path in `file`, JSON in `payload` (an object, or text), or `alert` to build a plain one. Give exactly one. The app is `app`, else the project's bundleId. Example: alert \"Your order shipped\". The banner shows only when the app holds notification permission (the permissions tool grants it).",
        annotations: MCPToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: false),
        exposure: .extended,
        parameters: [
            .string("file", "A path to a JSON payload file (relative paths start at the project's directory)."),
            .json("payload", "The payload: a JSON object, or JSON text."),
            .string("alert", "Send a payload with just this alert text."),
            .app(default: .projectBundleId, help: "The app's bundle identifier."),
            .device,
        ],
        run: { arguments, context in
            let request = try Self.pushRequest(from: arguments)
            return .payload(try await DeviceSettingsOperations.push(request, context: context.operation))
        }
    )

    static func pushRequest(from arguments: MCPArguments) throws -> PushRequest {
        try PushRequest(
            file: arguments.string("file"), payload: arguments.jsonText("payload"), alert: arguments.string("alert"),
            app: arguments.string("app"), device: arguments.string("device")
        )
    }

    // MARK: - status_bar

    static let statusBar = MCPToolDefinition(
        name: "status_bar",
        title: "Status bar overrides",
        summary: "Override the status bar — time, network, battery — or clear the overrides.",
        details: "Without arguments it reads the overrides in force. The preset clean sets the 9:41, full-signal, full-battery bar of a screenshot; clear removes every override. The other parameters override single fields and leave the rest, for example time \"9:41\", batteryLevel 20, batteryState \"discharging\". A preset and fields do not go together.",
        annotations: changes,
        exposure: .extended,
        parameters: [
            .string("preset", "clean or clear. Omit it to read the overrides, or to override the fields given."),
            .string("time", "The time (or an ISO date and time)."),
            .string("dataNetwork", "hide, wifi, 3g, 4g, lte, lte-a, lte+, 5g, 5g+, 5g-uwb, 5g-uc."),
            .string("wifiMode", "searching, failed or active."),
            .integer("wifiBars", "0 to 3."),
            .string("cellularMode", "notSupported, searching, failed or active."),
            .integer("cellularBars", "0 to 4."),
            .string("operatorName", "The carrier name; empty hides it."),
            .string("batteryState", "charging, charged or discharging."),
            .integer("batteryLevel", "0 to 100."),
            .device,
        ],
        run: { arguments, context in
            let request = try Self.statusBarRequest(from: arguments)
            return .payload(try await DeviceSettingsOperations.statusBar(request, context: context.operation))
        }
    )

    static func statusBarRequest(from arguments: MCPArguments) throws -> StatusBarRequest {
        let fields = SimulatorStatusBar(
            time: arguments.string("time"), dataNetwork: arguments.string("dataNetwork"), wifiMode: arguments.string("wifiMode"),
            wifiBars: try arguments.int("wifiBars"), cellularMode: arguments.string("cellularMode"),
            cellularBars: try arguments.int("cellularBars"), operatorName: arguments.string("operatorName"),
            batteryState: arguments.string("batteryState"), batteryLevel: try arguments.int("batteryLevel")
        )
        return try StatusBarRequest(preset: arguments.string("preset"), fields: fields, device: arguments.string("device"))
    }

    // MARK: - location

    static let location = MCPToolDefinition(
        name: "location",
        title: "Simulated location",
        summary: "Set the simulated location, move along a route, or clear it.",
        details: "Points are latitude,longitude with a dot for decimals: action \"set\" with points [\"37.3349,-122.0090\"]; action \"route\" with two or more points and speed 15; action \"clear\". Without an action it reads the location SimTool last set — simctl cannot read one back.",
        annotations: changes,
        exposure: .extended,
        parameters: [
            .string("action", "set, route or clear. Omit it to read the location SimTool set."),
            .strings("points", "One point for set; two or more for route."),
            .number("speed", "Metres per second along a route (simctl's default: 20)."),
            .number("interval", "Seconds between updates along a route."),
            .number("distance", "Metres between updates along a route."),
            .device,
        ],
        run: { arguments, context in
            let request = try Self.locationRequest(from: arguments)
            return .payload(try await DeviceSettingsOperations.location(request, context: context.operation))
        }
    )

    static func locationRequest(from arguments: MCPArguments) throws -> LocationRequest {
        try LocationRequest(
            action: arguments.string("action"), points: arguments.strings("points"), speed: arguments.double("speed"),
            interval: arguments.double("interval"), distance: arguments.double("distance"), device: arguments.string("device")
        )
    }

    // MARK: - settings

    static let settings = MCPToolDefinition(
        name: "settings",
        title: "Every device setting",
        summary: "Read every setting the ui, debug, biometrics, status_bar, location and input_rotate tools change, as the device reports it.",
        annotations: .reads,
        exposure: .extended,
        parameters: [.device],
        run: { arguments, context in
            .payload(try await DeviceSettingsOperations.settings(SettingsRequest(device: arguments.string("device")), context: context.operation))
        }
    )

    // MARK: - permissions

    static let permissions = MCPToolDefinition(
        name: "permissions",
        title: "App privacy permissions",
        summary: "Read an app's privacy permissions, or grant, deny or reset one — notifications included.",
        details: """
        Without `decision` it reads every permission of the app (`app`, else the project's bundleId). grant, deny and reset change one; reset puts it back to not asked, so the app prompts again; always is location in the background. The permission all, with reset, resets every one. Example: decision "grant", permission "camera".

        Permissions: notifications, location, camera, microphone, photos, photos-add, contacts, calendar, reminders, motion, media-library, siri, speech, faceid, user-tracking, pasteboard. A change may terminate the app if it runs; a notifications change resprings the simulator — SpringBoard reads it only as it starts — which ends running apps.
        """,
        annotations: changes,
        exposure: .extended,
        parameters: [
            .string("decision", "grant, deny, reset or always. Omit it to read every permission."),
            .string("permission", "The permission, or all (with reset)."),
            .app(default: .projectBundleId, help: "The app's bundle identifier."),
            .device,
        ],
        run: { arguments, context in
            let request = try Self.permissionsRequest(from: arguments)
            return .payload(try await DeviceSettingsOperations.permissions(request, context: context.operation))
        }
    )

    static func permissionsRequest(from arguments: MCPArguments) throws -> PermissionsRequest {
        try PermissionsRequest(
            decision: arguments.string("decision"), permission: arguments.string("permission"),
            app: arguments.string("app"), device: arguments.string("device")
        )
    }

    // MARK: - keychain

    static let keychain = MCPToolDefinition(
        name: "keychain",
        title: "The simulator's keychain",
        summary: "Reset the simulator's keychain, or add a certificate to it.",
        details: "Action add-cert with `file` adds a certificate; action reset empties the keychain — every item and certificate, gone.",
        annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: false),
        exposure: .extended,
        parameters: [
            .string("action", "reset or add-cert.", required: true),
            .string("file", "The certificate file (PEM or DER); relative paths start at the project's directory."),
            .device,
        ],
        run: { arguments, context in
            let request = try Self.keychainRequest(from: arguments)
            return .payload(try await DeviceSettingsOperations.keychain(request, context: context.operation))
        }
    )

    static func keychainRequest(from arguments: MCPArguments) throws -> KeychainRequest {
        try KeychainRequest(action: try arguments.requiredString("action"), file: arguments.string("file"), device: arguments.string("device"))
    }

    // MARK: - camera

    static let camera = MCPToolDefinition(
        name: "camera",
        title: "The simulator's camera",
        summary: "Give the simulator a camera: an image, a video in a loop, or the Mac's webcam — or turn it off.",
        details: """
        The simulator has no camera. SimTool gives one to the apps it launches (app_launch, the viewer's Relaunch, test runs): previews, video frames, photos and QR and barcode scanning show the picture chosen here, as the back and the front camera. UIImagePickerController's camera is never live — its own camera screen is out of SimTool's reach — so it hands the app the current picture as if the photo were taken.

        `source` is a path to an image (a QR code, a document, a card) or a video (played in a loop), or webcam (the Mac's camera; macOS asks once), or off, or env (the variables for an Xcode scheme). Without it the tool shows what the camera shows and which apps have it.

        A new picture reaches running apps at once. An app launched while the camera was off gets it at its next launch through SimTool; an app run from Xcode gets it with the variables env answers with, in its scheme's Run › Arguments › Environment Variables. The webcam needs a SimTool server watching the device — it keeps the webcam running; start one with server_start first.
        """,
        annotations: changes,
        exposure: .extended,
        parameters: [
            .string("source", "A path to an image or a video, webcam, off, or env. Nothing: show the camera."),
            .string("camera", "With webcam: the Mac camera's id, or a part of its name."),
            .device,
        ],
        run: { arguments, context in
            let request = try Self.cameraRequest(from: arguments)
            return .payload(try await DeviceSettingsOperations.camera(request, context: context.operation))
        }
    )

    static func cameraRequest(from arguments: MCPArguments) throws -> CameraRequest {
        try CameraRequest(source: arguments.string("source"), camera: arguments.string("camera"), device: arguments.string("device"))
    }

    // MARK: - network_condition

    static let networkCondition = MCPToolDefinition(
        name: "network_condition",
        title: "Emulate a bad network",
        summary: "Emulate a bad network — 3G, Edge, Very Bad Network, 100% Loss or your own numbers — for the apps SimTool launches on a simulator.",
        details: """
        Network Link Conditioner's profiles, for the app on this simulator only: the delay each way, the bandwidth of the link, lost packets — at 100% loss nothing gets through until it times out. It reaches the apps SimTool launches on this simulator (app_launch, the viewer's Launch, test runs) and nothing else: not the Mac, not another simulator, not this one's system services, and SimTool's own loggers keep reporting. An app launched while it was off gets it at its next launch through SimTool (`relaunch` does that now); an app that has it takes every change at once, Off included. A server watching the device turns it off when it stops.

          no arguments                  what is emulated, and which apps have it
          profile list                  the profiles
          profile 3g, relaunch true     3G, and the app launched again to take it
          profile edge | very-bad | 100% | off
          profile custom, down 512, up 128, delay 300, loss 2
          profile 3g, delay 800         a profile with one number changed
        """,
        annotations: changes,
        exposure: .extended,
        parameters: [
            .string("profile", "A profile (3g, dsl, edge, lte, very-bad, wifi, 100%), custom, off, or list. Nothing: show it."),
            .number("down", "Downlink, kilobits per second (0: no limit)."),
            .number("up", "Uplink, kilobits per second (0: no limit)."),
            .number("delay", "Delay each way, milliseconds."),
            .number("downDelay", "Delay of what arrives, milliseconds."),
            .number("upDelay", "Delay of what leaves, milliseconds."),
            .number("loss", "Packets lost each way, percent."),
            .flag("relaunch", "Launch the server's app again — as it was last launched — when it does not have the conditions yet."),
            .device,
        ],
        run: { arguments, context in
            let request = Self.networkConditionRequest(from: arguments)
            return .payload(try await DeviceSettingsOperations.networkCondition(request, context: context.operation))
        }
    )

    static func networkConditionRequest(from arguments: MCPArguments) -> NetworkConditionToolRequest {
        NetworkConditionToolRequest(
            profile: arguments.string("profile"), down: arguments.double("down"), up: arguments.double("up"),
            delay: arguments.double("delay"), downDelay: arguments.double("downDelay"), upDelay: arguments.double("upDelay"),
            loss: arguments.double("loss"), relaunch: arguments.bool("relaunch") ?? false, device: arguments.string("device")
        )
    }

    // MARK: - device_slim

    static let deviceSlim = MCPToolDefinition(
        name: "device_slim",
        title: "Slim the simulator",
        summary: "Turn off the background services an app under test does not need: about 4 GB of memory down to under 1.",
        details: """
        A stock iOS 26 simulator runs some 280 processes — widgets and wallpaper posters, Siri and on-device intelligence, Spotlight, iCloud, photo analysis, News, Health… — and keeps about 4 GB in them; slim, about 85 and under 1 GB, and a boot costs a third of the CPU. Apps launch, take touches and keys and reach the network as before.

        By default it keeps on what apps under test reach for: push notifications, universal links, StoreKit testing, the photo picker, Contacts and Calendar. `keep` leaves more on — a category or a service, repeated or comma-separated — and `all` turns off the whole catalog. `off` brings everything back; `status` says what is off.

        The list belongs to the simulator and holds through reboots and `simctl erase`, from the next boot: a booted simulator is shut down and booted again (a viewer watching it shows it off for a moment), and then reports what is off; a shut-down one boots slim the next time — before its first boot is best, it skips most of what a first boot does. iOS 18.5 and later. A SimTool server's own simulator is slimmed without a reboot by the server itself.

        Categories: widgets, siri, search, icloud, store, pim, web, family, health, photos, apps, messaging, connectivity, telemetry, mdm, other.
        """,
        annotations: MCPToolAnnotations(readOnly: false, destructive: true, idempotent: true, openWorld: false),
        exposure: .extended,
        longRunning: true,
        parameters: [
            .device,
            .strings("keep", "A category or a service to leave on as well (repeat, or comma-separate)."),
            .flag("all", "Turn off the whole catalog, push, universal links, StoreKit, the photo picker, Contacts and Calendar included."),
            .flag("off", "Bring every service back."),
            .flag("status", "Say what is off, without changing anything."),
        ],
        run: { arguments, context in
            let request = try Self.slimRequest(from: arguments)
            let payload = try await SlimOperations.perform(request, context: context.operation)
            if let problem = SlimOperations.problem(with: payload) {
                return .payload(payload, notes: [problem], isError: true)
            }
            return .payload(payload)
        }
    )

    static func slimRequest(from arguments: MCPArguments) throws -> DeviceSlimRequest {
        try DeviceSlimRequest(
            device: arguments.string("device"), keep: arguments.strings("keep"),
            all: arguments.bool("all") ?? false, off: arguments.bool("off") ?? false, status: arguments.bool("status") ?? false
        )
    }
}
