import Foundation
import SimToolCore
import SimToolOperations

/// The test tools: running the project's YAML tests, and what they recorded.
enum TestTools {
    static let all: [MCPToolDefinition] = [testRun, testList]

    // MARK: - test_run

    static let testRun = MCPToolDefinition(
        name: "test_run",
        title: "Run a YAML test",
        summary: "Run a declarative YAML UI test on a simulator, recorded as a test session.",
        details: """
        Test file format:

          name: Settings flow
          kind: feature                   # optional; bug | feature — makes this a verifying test
          reference: "PROJ-42"            # optional; free-form, stored but never parsed
          description: >                  # optional; what is tested and the expected result
            Opening Settings displays the preferences screen and
            lets the user enable an option.
          app: com.example.demo           # optional; relaunched before steps
          variables:                      # optional; values for the ${VAR} below
            ACCOUNT: "+34600000000"       #   the account this test runs as
          launch:                         # optional; how to launch it
            profile: staging-account1     #   a `profiles:` entry from .simtool/config.yml
            arguments: [-SkipOnboarding]  #   appended after the profile's arguments
            env: { SOME_FLAG: "1" }       #   exported to the app as SIMCTL_CHILD_*
            deeplink: myapp://settings    #   opened once the app is running
          reset:                          # optional; simulator state, before launch
            defaults: true                #   clear the app's UserDefaults
            container: false              #   wipe the app's data container
            permissions: { att: deny, location: grant, notifications: grant }
            locale: es_ES                 #   as -AppleLocale / -AppleLanguages
            language: es
          mocks:                          # optional; backend answers, before launch
            - method: "*/GetSettings"     #   gRPC full-method or HTTP path, `*` globs
              body: { items: [] }         #   YAML or a JSON string (or `error: unavailable`)
              strict: true                #   must fire, or the run is reported as infra
          setup:                          # optional; shell commands run before launch,
            - xcrun simctl spawn {udid} … #   {udid}/{app}/{server} substituted, exits recorded
          timeout: 10                     # default per-step wait, seconds
          camera: fixtures/code.png       # optional; what the camera shows from launch,
                                          #   an image or a video, relative to the file
          steps:
            - waitFor: { id: settingsButton, timeout: 20 }
            - tap: { id: settingsButton }
            - longPress: { id: optionToggle, duration: 1.5 }
            - type: "hello"
            - swipe: up                   # = scroll: up — the finger moves up
            - scroll: { direction: up, distance: 300, id: feed }
            - fling: { direction: up, speed: fast }
            - drag: { from: { label: "Milk" }, to: { label: "Eggs" } }
            - keyboard: hide              # or show — the software keyboard
            - appearance: dark            # the device's settings: textSize, contrast too
            - biometrics: match           # enroll | unenroll | match | nomatch
            - push: { aps: { alert: "Hi" } }   # to the test's app
            - location: "37.3349,-122.0090"    # or { route: [...], speed: 20 } or clear
            - statusBar: clean            # or { time: "9:41", batteryLevel: 20 } or clear
            - permission: { camera: deny }     # grant | deny | reset; relaunches an app it ended
            - rotate: landscape-left      # or right / left: a quarter turn
            - camera: fixtures/card.mov   # a new picture from here on, or off
            - assertVisible: { text: "Welcome", criterion: AC-1 }
            - assertHidden: { label: "Loading" }
            - wait: 2

        A target is `id` (the accessibility identifier, exactly), `label` (the
        whole label or title; any kind of space matches a space) or `text` (a
        case-insensitive substring of the identifier, label, title or value);
        a bare string is a `text` target: `- tap: "Continue"`. Only
        assertions (waitFor, assertVisible, assertHidden) may carry
        `criterion:`. Every step polls the accessibility tree until its target
        appears (or disappears for assertHidden), so tests need no explicit
        sleeps.
        Directions are the way the finger moves: `scroll: up` drags the
        content up, revealing what is below, and leaves it where the finger
        stopped (half a screen, or `distance:` points); `fling` lifts in
        motion so the content keeps going; `drag` presses 0.8 s until the
        item lifts, carries it and rests before dropping it — reordering.
        Setup commands reset persisted state; their exit codes are recorded
        in the session but never fail the test. They also learn where this
        run's server is — `{server}` in the command, and `SIMTOOL_SERVER`
        (the server's URL) plus `SIMTOOL_SERVER_URL` (what the app posts to)
        in their environment — so a setup launch needs no hardcoded port.

        A running SimTool server is not a prerequisite: when there is none,
        the run starts one on a free port and leaves it running, because that
        server is what serves the viewer — and the run just recorded is what
        the viewer is opened to read. `stopServer` stops it instead. A
        server that was already running is reused and left alone either way.
        The app's loggers are armed to report to the server the run uses, so
        mock verification and network evidence work without a launch of its own.

        In proxy mode (the project's `network.intercept` names its hosts) the
        server's proxy answers `mocks:` and records the network evidence: a
        rule holds from the moment it is posted, a gRPC `body` that does not
        fit its method is refused before launch, naming the field, and rules
        also take `host`, `status`, `headers`, `bodyBase64`, `passthrough`
        (with `requestHeaders` / `removeRequestHeaders` to change what the
        backend gets), `reset`, `trailers` and `stream:` steps.

        `${VAR}` in a launch profile, in this test's own arguments or in a
        setup command is resolved from `variables:` first, then from the
        environment; `var` (NAME=value) overrides both. A reference nothing
        defines is answered before the simulator is touched. Writing the
        account under `variables:` is what makes a test say which account it
        runs as and travel ready-to-run — at the cost of carrying that value
        in the file. Leave it out of `variables:` to keep it in the
        environment instead.

        An assertion carrying `criterion:` is part of the claim the test
        verifies; every other step merely stages it. That is what lets a run
        report a verdict instead of a bare pass/fail:

          satisfied    every criterion held — the bug does not
                       reproduce, or the feature is confirmed
          unsatisfied  a criterion did not hold — the bug
                       reproduces, or the feature is not done
          inconclusive the run never reached a criterion, so the
                       claim was not tested; fix the test
          infra        the run cannot be trusted: a strict mock
                       never fired, the app never picked up its
                       mock rules (in proxy mode: never connected
                       through the proxy), `reset:` failed

        A `kind: bug` run stops at the first unmet criterion; a
        `kind: feature` run reports all of them. Tests with no `kind:` keep
        the old behaviour: pass or fail.

        A run that never starts is answered by the same scale: a test that
        cannot run as written — unreadable file, parse error, unknown profile,
        a `${VAR}` nothing defines — is `inconclusive`, and an environment
        with nowhere to run it is `infra`; the reason is in `infraReason`.

        Before it records anything, the run installs the app your build system made — `appPath`, else `appPath:` from .simtool/config.yml — when the simulator does not have that very build yet; SimTool does not build apps. In a project with neither, the run is `infra` and says what to set; `noInstall` judges what the simulator has.

        The report's `verdict` is the answer — satisfied, unsatisfied, inconclusive or infra; a verdict other than satisfied is not a failed call. Cancelling the job stops the run and, with `stopServer`, the server it started.
        """,
        annotations: .acts,
        longRunning: true,
        parameters: [
            MCPParameter(
                name: "test",
                kind: .string,
                help: "Path to a YAML test file.",
                required: true,
                projectHelp: { project in
                    guard !project.tests.isEmpty else { return nil }
                    let shown = project.tests.prefix(40)
                    return "This project's tests: " + shown.joined(separator: ", ") + (project.tests.count > shown.count ? ", …" : "") + "."
                }
            ),
            .string("title", "Test session title. Defaults to the test's `name`, then the file name."),
            .flag("noSession", "Run the test without recording a session."),
            .choice("evidence", "Evidence to collect alongside the run: none, failure or full.", TestEvidenceLevel.allCases.map(\.rawValue), default: TestEvidenceLevel.failure.rawValue),
            .integer("repeat", "Run the test this many times; the report says how many runs held the claim.", default: 1),
            .string("config", "Path to .simtool/config.yml (its config.local.yml beside it is read over it), for launch profiles and the default app, in place of this project's own."),
            .strings("var", "Override a ${VAR} as NAME=value. Wins over the test's `variables:` and over the environment; a list."),
            .flag("stopServer", "Stop a server this run started once it finishes. Off by default: the viewer is served by it, and the run is what you want to look at."),
            AppTools.appPathParameter,
            .flag("noInstall", "Install nothing: judge whatever the simulator has. By default the run installs the built app (`appPath`) when the simulator does not have that build yet, before it records anything."),
            .server,
        ],
        run: { arguments, context in
            let operation = try AppTools.withConfig(arguments.string("config"), context.operation)
            let request = try runRequest(arguments, project: operation.project)
            let report = try await TestOperations.run(request, context: operation)
            return .payload(report)
        }
    )

    /// A call read into the run it asks for.
    static func runRequest(_ arguments: MCPArguments, project: ProjectContext) throws -> TestRunParameters {
        let evidence = arguments.string("evidence") ?? TestEvidenceLevel.failure.rawValue
        guard let level = TestEvidenceLevel(rawValue: evidence) else {
            throw SimToolError("`evidence` is one of: none, failure, full — not \"\(evidence)\".")
        }
        return TestRunParameters(
            test: try arguments.requiredString("test"),
            title: arguments.string("title"),
            noSession: arguments.bool("noSession") ?? false,
            evidence: level,
            repeatCount: try arguments.int("repeat") ?? 1,
            variables: arguments.strings("var"),
            stopServer: arguments.bool("stopServer") ?? false,
            appPath: ProjectContext.path(arguments.string("appPath"), in: project.directory),
            noInstall: arguments.bool("noInstall") ?? false,
            server: arguments.string("server")
        )
    }

    // MARK: - test_list

    static let testList = MCPToolDefinition(
        name: "test_list",
        title: "List recorded test sessions",
        summary: "List recorded test sessions of this project's server.",
        annotations: .reads,
        parameters: [
            .string("config", "Path to .simtool/config.yml (or config.local.yml beside it), naming the project whose sessions to list."),
            .server,
        ],
        run: { arguments, context in
            let operation = try AppTools.withConfig(arguments.string("config"), context.operation)
            let payload = try await TestOperations.list(server: arguments.string("server"), context: operation)
            return .payload(payload)
        }
    )
}
