extension AgentSkill {
    public static let simtool = AgentSkill(name: "simtool", markdown: simtoolMarkdown)

    /// Mirrored by `skills/simtool/SKILL.md`, which is the copy to edit;
    /// regenerate this with `Scripts/sync-agent-skills.swift`.
    static let simtoolMarkdown = #"""
        ---
        name: simtool
        description: Build an iOS app and install + launch it on an iOS Simulator through the simtool MCP tools, then drive and inspect it (taps and gestures, accessibility tree, screenshots, logs, network, viewer), mock backend gRPC responses (mock_set — errors, custom bodies, delays for corner cases), and run declarative YAML UI tests (test_run; writing one, and the bug/feature loop, belong to the `simtool-test` skill). Optionally launch with the app's own debug/test arguments — environment switch, jump to a screen, clean state, locale, deeplink, config overrides. Use when asked to "build and run", "запусти app", "rebuild", "пересобери", "build-only", to launch with specific arguments, switch environment, open a screen on launch, reset app state, tap/type/swipe on the simulator, read the accessibility tree, tail app logs (OSLog/stdout), inspect network traffic, mock a backend response ("замокай ответ", "верни ошибку на этот запрос"), open the live viewer, run a YAML UI test ("запусти ui тест", "прогони тест"), or review recorded test sessions.
        argument-hint: [what to do — build, launch with arguments …, tap, mock a call …]
        allowed-tools: [mcp__simtool, Bash, Read, AskUserQuestion]
        ---

        # Build, Run & Drive an iOS App on the Simulator (via simtool)

        Everything here runs through the **`simtool` MCP server**: its tools show up in
        your tool list (as `mcp__simtool__app_launch`, `mcp__simtool__input_tap`, …; this
        document names them bare). If they are not there, the project has not connected
        the server — tell the user to add it to `.mcp.json` at the project's root (for
        Codex, `[mcp_servers.simtool]` in `~/.codex/config.toml`) and restart the agent:

        ```json
        { "mcpServers": { "simtool": { "command": "simtool", "args": ["mcp"] } } }
        ```

        `simtool` itself comes from Homebrew (a `simtool` older than the MCP server has
        no `mcp` command):

        ```bash
        brew tap platacard/simtool
        brew trust platacard/simtool   # recent Homebrew requires this for third-party taps
        brew install simtool           # already installed → brew upgrade simtool
        ```

        `simtool mcp --all-tools` in the server's `args` offers the rest of the tools
        (device settings, finer gestures, processes — see
        [Beyond the default tools](#beyond-the-default-tools)).

        ## Adapt this skill to your app

        This skill is app-agnostic on purpose. Two sections below are **placeholders you
        are expected to fill in for your project**, and once filled they become the
        authoritative reference for the agent:

        1. **[Project options](#project-options)** — your workspace/scheme/configuration.
        2. **[Launch argument catalog](#launch-argument-catalog)** — the debug/test argv
           *your app* reads. simtool knows nothing about them, so nothing but this table
           can document them.

        Everything else works unchanged for any app. A project without a
        `.simtool/config.yml` gets one from `project_init` (it never asks; its notes say
        which `# TODO` fields to fill in — the app's `bundleId` above all).

        ## `project_status` first; the tool descriptions are the truth

        simtool owns its own tool surface, and **it changes between versions** — tools
        appear, parameters get renamed. So do **not** trust remembered parameter names:
        the schema and description of each tool, as your client lists them, are the
        reference. Start every session with `project_status`: it answers what the
        project has — the configured simulator, app, build, launch profiles, deeplinks,
        the YAML tests — and the state of the simulator, the project's SimTool server and
        this session's jobs. The tools are shaped by it: `device` defaults to the
        project's simulator, `profile` is a choice of its profiles, `deeplink_open`'s
        `name` of its deeplinks, `test_run` lists its tests.

        This skill deliberately does **not** reproduce parameter tables — they would
        drift out of date. What it *does* own is everything the descriptions can't tell
        you:

        - **The project options** — the workspace/scheme/configuration values to pass.
        - **The launch-argument catalog** — the debug/test argv the *app itself* reads.
        - **Env-var wiring** for the network/state loggers, and the mock/state caveats.
        - **Gotchas** — simulator lifecycle, the `.simtool/` layout, generated-project desync.

        For the reasoning behind the gestures and what each device setting changes:
        https://github.com/platacard/SimTool/blob/main/docs/tools.md

        ## Project options

        > **Fill this in.** Replace the placeholders with your project's real values, and
        > note the repo root the tools run from (the server serves the project it was
        > started in).

        With a `build:` block in `.simtool/config.yml`, `app_build` / `app_launch` /
        `app_test` take the workspace, scheme, configuration and DerivedData path from
        it — pass a parameter only to override that one key. Without a config, pass
        these on every `app_build` / `app_launch`:

        ```json
        {"workspace": "MyApp.xcworkspace", "scheme": "MyApp", "configuration": "Debug", "derivedDataPath": "DerivedData"}
        ```

        Use `project` (`MyApp.xcodeproj`) instead of `workspace` if the project has no
        workspace.

        - **Configuration**: list yours and what each is wired to — typically a debug
          build against a mock/dev backend (bundle `com.example.myapp.debug`) and a
          staging build against a real test backend (`com.example.myapp.beta`). Note
          which configurations compile the debug arguments in at all: they are usually
          gated out of Release, so a Release build silently ignores the whole catalog.
        - **Device**: every tool that drives a simulator resolves `device` first, then
          `simulator:` from `.simtool/config.yml`, then whatever is booted — and
          **refuses to guess when several simulators are booted and neither was
          given**. That refusal is deliberate: on a machine running parallel checkouts,
          guessing means driving another one's simulator, where the taps land elsewhere
          and the accessibility tree merely looks stale. `app_launch` and `test_run`
          build for the simulator they launch on — its architecture only. `app_build`
          takes `device` too, to do the same (faster); without it, it builds for any
          simulator. Either build is reused by the others: the target is not part of the
          cache key. `app_build` boots nothing; every tool that drives a simulator
          boots a shut-down one first and says so (see *Simulator lifecycle* below).
          `devices` lists them.
        - **Physical device**: a paired iPhone or iPad (`"kind": "physical"` in
          `devices`) is driven only when named in `device`, and only after a person
          allows it: a tool call with no server on the device (once in ten minutes)
          puts an alert on the Mac's screen and waits up to two minutes for Allow — tell
          the person it is there; a refusal, no answer or no screen is an error, not
          something to retry or work around. Its screen is not streamed or
          screenshotted. `input_*` (tap, long press, swipe, scroll, fling, drag, type,
          button, rotate) and `ax_*` go through SimTool's own AXe (by cable or Wi-Fi),
          each gesture as one call, and `input_type` in US key positions (a non-Latin
          keyboard in use on the device turns Latin text into its letters).
          `app_install` installs a build signed for the device, and the server's
          `POST /api/v1/app/launch` launches it; everything else — paste, settings,
          tests — answers that it works on a simulator only. The device must be
          unlocked; when a call cannot reach it, `doctor` with `device` says why. The
          Performance tab, `serve --network` for the loggers, and the rest are in
          https://github.com/platacard/SimTool/blob/main/docs/physical-devices.md
        - **Build settings**: if the project only builds with extra xcodebuild
          settings (e.g. `MACOSX_DEPLOYMENT_TARGET=15.0` for a macro whose generated
          project misses it), put them under `build.settings` in `.simtool/config.yml`
          — every `app_build` / `app_launch` / `app_test` of that workspace picks them
          up — or pass `buildSetting: ["KEY=VALUE"]` per call. Don't run `xcodebuild` by
          hand to get around a missing setting.
        - **Building in Xcode**: `builder: xcode-mcp` in the config's `build:` block
          (or `builder` on `app_build` / `app_launch`) builds in Xcode over its MCP
          tools instead of xcodebuild — often much faster, since Xcode keeps the
          workspace loaded. Xcode builds the scheme's Run configuration with the
          project's own settings, into the DerivedData its own settings name — possibly
          the very folder xcodebuild builds into — so `derivedDataPath` / `settings`
          don't apply. If it fails with "approve", Xcode is waiting for the user to
          approve `simtool`: ask them to, then rerun — don't fall back to xcodebuild
          silently.
        - **Launch profiles**: name the argv recipes your tests and runs need in
          `profiles:` in `.simtool/config.yml`, and refer to them by name — `app_launch`'s
          `profile`, a test's `launch.profile`. Values may interpolate `${VAR}` from
          `vars` (or the server's environment), so accounts and passcodes stay out of
          every file:

          ```yaml
          # .simtool/config.yml
          profiles:
            staging-account1:
              arguments: [-Environment, staging, -AutoLogin, "${ACCOUNT1}"]
              env: { SOME_FLAG: "1" }
          ```
        - **Lifecycle**: a launch is build (cached by source checksum → reuses the `.app`
          when nothing changed, else `xcodebuild` or Xcode) → install if needed → **cold**
          launch (so launch args/env always take effect). `force` bypasses a valid
          cache.
        - **Long builds and jobs**: a build has no time limit unless `build.timeout` in
          the config or `buildTimeout` (`45m`, `1.5h`) sets one, so a cold build of a
          large project may take long — wait for it, don't kill it. A call that is still
          running after 45 s answers `{"job": "job-1", "status": "running", …}`: call
          `job_wait {"job": "job-1"}` (again and again) for its answer, `job_cancel` only
          to stop it on purpose. A second build of the same project waits for the first
          instead of failing; let it. A failed build names its full log
          (`Full log: .simtool/build/<key>.log`, `logPath` in the answer): read that
          rather than rerunning `xcodebuild` by hand.

        ### Canonical calls

        ```
        # With `build:` in .simtool/config.yml: the configured app; a parameter overrides its key
        app_build {}
        app_launch {"launchArguments": ["<app launch arguments>"]}
        app_launch {"profile": "staging-account1", "vars": {"ACCOUNT1": "…"}}

        # Build only — fastest path for a quick syntax check
        app_build {"workspace": "MyApp.xcworkspace", "scheme": "MyApp", "configuration": "Debug", "derivedDataPath": "DerivedData"}

        # Build (cached) + install + cold launch; the app's launch arguments in launchArguments
        app_launch {"workspace": "MyApp.xcworkspace", "scheme": "MyApp", "configuration": "Debug",
                    "derivedDataPath": "DerivedData", "launchArguments": ["<app launch arguments>"]}
        ```

        ## Launch arguments vs. environment

        Two different channels — don't confuse them:

        - **Launch arguments (argv)** — everything in the catalog below. The app reads
          them via `CommandLine.arguments` / the `NSArgumentDomain` of `UserDefaults`.
          Pass them in `launchArguments`, one list element per argv element — a value
          with spaces needs no quoting.
        - **Environment variables** — `env` (`["KEY=VALUE"]`, exported to the app as
          `SIMCTL_CHILD_*`). The SimTool network/state loggers (`SIMTOOL_NETWORK_LOGGER`,
          `SIMTOOL_STATE_LOGGER`, `SIMTOOL_SERVER_URL`) are armed for you when the
          project's server is running — see *Network* below.

        ```
        app_launch {"launchArguments": ["-Environment", "mock", "-InitialScreenName", "Main"]}
        ```

        ## When to invoke this skill

        Trigger phrases (EN/RU):
        - "build and run", "запусти приложение", "запусти app", "rebuild", "пересобери"
        - "build only", "только собери"
        - "open the app on the simulator", "launch with arguments …", "запусти с deeplink …"
        - "switch environment", "open a specific screen on launch", "reset app state"
        - "tap/type/swipe on the simulator", "read the accessibility tree", "tail the
          logs", "inspect the network", "open the live viewer"
        - "mock/stub a backend response", "замокай ответ", "верни ошибку на этот
          запрос", "подмени ответ бэкенда", "протестируй корнер-кейс с моком"
        - "open the viewer on my phone / another Mac", "покажи симулятор на телефоне",
          "install the build from this URL", "поставь сборку по ссылке"

        Do NOT invoke for:
        - Test-scheme orchestration — that belongs to your CI / UI-testing skill.
          (simtool can run schemes via `app_test`, but orchestration doesn't belong
          here.)
        - Pure builds without launch — still OK, just use `app_build`.

        ## CRITICAL: ask the user first when launching with scenario arguments

        A plain build & run (or build-only) needs no questions — just run it.

        But do NOT guess argument values. Accounts, environments, passcodes, screen
        names, deeplinks, etc. are environment- and account-specific. When the user
        wants a scenario but did not give exact values:

        1. Ask with `AskUserQuestion` which scenario / arguments they want and the
           concrete values.
        2. Only then build the argument list and launch.

        If the user already gave exact arguments/values, skip the question and use them.

        ## Launch argument catalog

        > **Fill this in.** These are *your app's* debug/test argv — passed in
        > `launchArguments`, read by the app, and usually compiled only into non-Release
        > builds. They are not simtool parameters, so no tool description lists them;
        > this table is their only reference. A launch is always a cold launch, so they
        > always apply.
        >
        > Group them the way your app groups them. The columns below carry the
        > information an agent actually needs; keep them.

        "Master switch?" = requires your app's UI-testing master switch (if it has one)
        to also be present. "Build" = which configurations compile the option in.

        ### Authentication / session
        | Argument | Value | Master switch? | Build | Effect |
        |---|---|---|---|---|
        | `-AutoLogin…` | account identifier | no | non-Release | Log in automatically at cold start. |
        | `-hardLogout` | flag | yes | non-Release | Reset the session on launch. |

        ### Initial screen
        | Argument | Value | Master switch? | Build | Effect |
        |---|---|---|---|---|
        | `-InitialScreenName` | screen name | no | non-Release | Jump directly to a screen at launch. |
        | `-InitialScreenData` | base64 string | no | non-Release | Data payload for the initial screen. |

        ### Environment & config overrides
        | Argument | Value | Master switch? | Build | Effect |
        |---|---|---|---|---|
        | `-Environment` | `mock`, `dev`, `staging`, `production` | depends | non-Release | Select the backend environment. |
        | `-RemoteConfig` | `<key> <value>` (repeatable) | yes | debug only | Override remote-config values. |
        | `-AppStorage` | `<key> <value>` (repeatable) | yes | non-Release | Set `UserDefaults` values. |

        ### Reset / clean state
        | Argument | Value | Master switch? | Build | Effect |
        |---|---|---|---|---|
        | `-FullCleanUserDefaults` | flag | yes | non-Release | Reset all UserDefaults suites. |
        | `-disableOnboardings` | flag | yes | non-Release | Mark all onboardings as already seen. |

        ### UI / testing / locale
        | Argument | Value | Master switch? | Build | Effect |
        |---|---|---|---|---|
        | `-UITesting` | flag | — | non-Release | Typical master switch: disables animations, clears feature toggles, unlocks the options marked "yes" above. Side effects usually make it unsuitable for testing a real account — and, since it turns animations off, keep it out of `profiles:` and test launches unless the scenario needs what only it unlocks (SimTool waits on the accessibility tree and needs no animations off). |
        | `-ShowLocalizationKeys` | flag | no | — | Show localization keys instead of translated text. |
        | `-AppleLanguages` | e.g. `(es)`, `(en)` | no | any | Standard iOS language override. |
        | `-AppleLocale` | e.g. `es_ES`, `en_US` | no | any | Standard iOS region override. |

        ### Deeplink
        | Argument | Value | Master switch? | Build | Effect |
        |---|---|---|---|---|
        | `-Deeplink` | url, e.g. `myapp://invite` | yes | non-Release | Open a deeplink on launch. |

        A deeplink into the app that is already running needs no launch argument: name
        it under `deeplinks:` in `.simtool/config.yml` (`- name: Home` / `url:
        myapp://home`) and call `deeplink_open {"name": "Home"}`. A launch profile's own
        `deeplink:` is opened once the app runs.

        ### Catalog examples

        ```
        # Mock backend, jump straight into the app
        app_launch {"configuration": "Debug", "launchArguments": ["-Environment", "mock", "-InitialScreenName", "Main"]}

        # Fully reset app state
        app_launch {"configuration": "Debug",
                    "launchArguments": ["-UITesting", "-hardLogout", "-FullCleanUserDefaults", "-disableOnboardings"]}

        # Spanish localization keys visible
        app_launch {"configuration": "Debug", "launchArguments": ["-AppleLanguages", "(es)", "-ShowLocalizationKeys"]}
        ```

        ## Driving & inspecting the running app

        After launch, drive and read the simulator with the tools below. Their
        descriptions carry the parameters; only the wiring and caveats they won't tell
        you are spelled out here. Most take `device`.

        ### Screenshots
        `screenshot` answers the screen as an image (scaled to `maxDimension`, 1000 px by
        default) — look at it directly. The first frame is usually the splash —
        capture again to see the settled screen. An iPhone Duo has two screens: pass
        `display: "primary"` (the cover) or `"primary-1"` (the inner panel). A video of
        the screen is the viewer's, or `POST /api/v1/recording` with a server running
        (`{"bezel": true}` optional), then `POST /api/v1/recording/stop` and
        `GET /api/v1/recording/<id>/video`.

        ### Input · accessibility · logs
        - `input_*` — touches, typing, hardware buttons (`input_button` `app-switcher`
          presses Home twice and opens the app switcher). Coordinates are screen
          **points** (the frames `ax_tree` reports) — on an iPhone Duo, points of the lit
          panel as its screenshot reads (the open inner panel is 951 × 669, landscape) —,
          and every touch is played by SimTool's own HID helper as a timed path:
          - `input_tap` / `input_long_press` — by `label`, `id` or `x`/`y`. A long press
            under ~0.6 s may land as a tap; the default 1 s is safe.
          - `input_scroll` — `direction` is **the way the finger moves** (`up` reveals
            what is below). Moves the content by `distance` (half a screen by default)
            and leaves it there, no inertia.
          - `input_swipe` — an explicit path; rests 0.25 s before lifting so a list
            stops with the finger, `hold: 0` flings; `velocity` or `duration` sets the
            speed.
          - `input_type` reaches only US-keyboard characters; `input_paste` puts any
            text — Cyrillic, accents, emoji, several lines — on the simulator clipboard
            and presses ⌘V in the focused field. It fails when no text field changed and
            no keyboard is up: tap the field first. `input_paste` with `image` pastes an
            image the same way; only fields that take images react. For a photo picker,
            put the image in the library instead: `xcrun simctl addmedia <udid> <file>…`
            (or right-click the viewer's screen › Add files to Photos…).
          - `input_keyboard` `show`/`hide` — the software keyboard, confirmed on screen
            (or off it) through the accessibility tree; idempotent. Hide it when it
            covers the button you need; `show` fails when no text field is focused — tap
            one first. `toggle` presses once without checking.
          - A touch that fails with "Touches are not reaching simulator …" means iOS
            dropped the touch screen for this boot; retrying will not help — reboot the
            simulator with the command the error gives.
        - `ax_tree` (flat and labeled by default — identifiers, labels, frames), `ax_find`
          (nodes containing text) and `ax_wait` (an element appears — or, with `gone`,
          disappears) read the accessibility tree; `tap_and_wait` taps and waits for
          what the tap should bring, ignoring what matched before it. Prefer these to
          sleeping, and `ax_tree` to a screenshot when you need ids.
        - `logs_tail` — a few seconds of OSLog (`lines`, `seconds`, `app`); `stdout: true`
          **relaunches** the app to attach its console (useful when the app logs richly
          to stdout — networking, navigation, etc.). OSLog can be quiet while the app is
          idle. For logs that go on, `logs_follow` reads what the project's server
          captures, from a cursor (needs `server_start`).

        ### Beyond the default tools
        `simtool mcp --all-tools` adds, each described in its own schema (and in
        https://github.com/platacard/SimTool/blob/main/docs/tools.md):
        - `ui`, `debug`, `biometrics`, `push`, `status_bar`, `location`, `permissions`,
          `keychain`, `settings` — what Simulator.app kept in its menus and Device Hub
          (Xcode 27) dropped: appearance, text size, accessibility settings, slow
          animations and debug colours, Face ID/Touch ID, push, status bar, location,
          privacy permissions, keychain. A call without a value reads the setting; with
          one it changes it, and the viewer's Activity shows it like an input. Caveats
          that matter: `biometrics` `match`/`nomatch` answer a prompt the app already has
          up (tap the button that asks, then answer); `push` needs the app to hold
          notification permission to show it; a `permissions` change usually ends the
          running app, and `notifications` resprings the simulator (~8 s, every app
          ends); color filters are read by apps but never drawn in screenshots.
        - `input_rotate`, `input_pose`, `input_fling`, `input_drag` — after a rotation
          `ax_tree` frames, coordinates and screenshots are the turned picture's;
          `input_pose` folds an iPhone Duo and waits for the device to report it.
        - `camera` — the simulator has none; SimTool gives one to the apps **it
          launches** (`app_launch`, the viewer's Relaunch, test runs): an image, a video
          in a loop or the Mac's webcam (which needs the server). A new picture reaches
          running apps at once; an app launched while the camera was off needs a
          relaunch.
        - `network_condition` — a bad network (3g, edge, very-bad, 100% loss, or your own
          numbers) for the apps SimTool launches on **this** simulator only — never the
          Mac or another checkout's simulator, no admin needed. `relaunch: true` makes
          the app take it now.
        - `app_info`, `app_install` (a `.app`, `.ipa` or `.tar`), `app_test`
          (`xcodebuild test`), `app_cache_prune`, `device_slim` (background services
          off: ~4 GB of memory down to ~1 — on a simulator you own, best before its
          first boot), and `ps`, `kill`, `reap`, `network_snapshot`.

        A build that lives at a URL — a CI archive in a bucket — is installed by a
        running server, which downloads it itself; ask the server (`server_start` or
        `sessions` gives its `url`):

        ```bash
        curl -s -X POST http://127.0.0.1:<port>/api/v1/app/install \
          -H 'Content-Type: application/json' \
          -d '{"url": "https://storage.example/builds/app-build.zip", "app": "MyApp.app", "launch": {"arguments": []}}'
        curl -s http://127.0.0.1:<port>/api/v1/app/install   # the job: state, receivedBytes, totalBytes, error
        ```

        `app` picks the bundle when the zip or tar holds several — the app beside its
        UI-test runner — wherever it is nested; without it the archive must hold one.
        `headers` (`{"Authorization": "Bearer …"}`) go to the URL's host alone,
        `clean: true` removes the app and its data first, `launch` starts it once
        installed. The POST answers `202` at once (`409` while another install runs):
        poll the GET until `state` is `done` or `failed`. `POST /api/v1/app/launch`
        (`{"bundleId", "profile", "arguments", "environment"}`) launches an installed
        app with the server's loggers armed; `GET /api/v1/apps` lists the device's apps,
        most recently launched first, with the ways each was launched — yours
        (`app_launch`, the API) apart as `agentLaunches`, which the viewer's apps menu
        shows to the person in full, environment values included: pass no secret you
        would not show them.

        ### Network (the app's calls and streams via the logger)
        `network_events` reads the app-emitted events: calls of any protocol (HTTP,
        gRPC, GraphQL, …) and the events of stream sessions (WebSocket, SSE, streaming
        gRPC, …), each with the protocol name the app gave it. It answers one line of
        facts per call (`brief`, the default): find the call that way, then read it
        whole with `method` (a gRPC method or HTTP path, case-insensitive substring) and
        `brief: false`; `protocol: "websocket"` lists stream events (`stream.sessionId`,
        `kind`, `direction`, `channel`, `payloadPreview`), and `session` one connection,
        in order (`stream.sequence`).

        App events require the app to be **launched with the network logger armed**, and
        the events are kept by the project's server: **`server_start` first, then
        `app_launch`** — with the server running, `app_launch` arms the loggers itself
        (`server: ""` opts out). The viewer's Launch/Relaunch and `serve --app` arm them
        too, and so does a server for a build it installed from a URL and launched
        (`POST /api/v1/app/install` with `launch` — that build becomes its app). Without
        a server, `network_events` reads the app's own container on the simulator.

        ```
        server_start {}                                   # answers session.url — the viewer
        app_launch {"launchArguments": ["-Environment", "mock"]}
        network_events {}                                 # one line a call
        network_events {"method": "GetProfile", "brief": false}
        ```

        ### Mock backend responses (`mock_set`)
        Live-replace **unary gRPC** responses to test corner cases (errors, payloads,
        delays) without the real backend: the app's `SimToolNetworkInterceptor`
        short-circuits a matching call and synthesizes the response. Active only in
        non-Release builds with the network logger armed (see above); the app polls the
        server (~2s) and applies rules on the fly — no relaunch. `mock_set` takes the
        call's `method` plus exactly one of `body` and `error`; `mock_list`,
        `mock_remove` and `mock_clear` manage the rules. What the descriptions won't
        tell you:

        - **Find the method path** first by triggering the call once and reading
          `network_events {"protocol": "grpc"}` (the request `path`).
        - `error` takes a canonical gRPC status name (`unavailable`, `deadlineExceeded`,
          `notFound`, …); unknown names are rejected.
        - A `body` must decode into the method's typed protobuf Response. If it can't
          (wrong/unknown fields), the mock is **not** applied and the real backend
          answers — a malformed mock never breaks the app. Prefer `error` for corner
          cases, or mirror a real response's shape.
        - **Unary only** — streaming RPCs and plain HTTP are not mocked yet.
        - Needs an app linked against a SimTool version that exposes the mock store.
        - Mocked calls carry a **Mock** tag in the viewer's Network tab, and **Copy as
          YAML mock** on any call gives a `mocks:` entry that answers it the same way.
        - **For a test, declare the rules in the test's `mocks:` block instead.** Rules
          set with `mock_set` live outside the test, so a scenario that needs a specific
          backend answer only reproduces on the machine where someone set them. Use
          `mock_set` while exploring, then move what worked into the test — where
          `strict: true` also makes a rule that never fired fail the run.

        ### UI tests (`test_run`)
        Declarative YAML tests in `.simtool/tests/*.yml` drive the app through the
        accessibility tree: every step polls until its target appears (or disappears),
        so tests need no sleeps. A test carries everything needed to stage its scenario,
        so it reproduces on another machine: `launch:` (a named profile from
        `.simtool/config.yml` plus inline argv/env), `reset:` (UserDefaults, data
        container, permission alerts, locale) and `mocks:` (backend answers, applied
        before launch).

        A run needs no `server_start` and no build of your own: with `build:` in
        `.simtool/config.yml` it rebuilds and reinstalls the app when the sources
        changed, and with no server running it starts one on a free port. Both happen
        *before* the recorder starts — together with `reset:` and `setup:` — so the video
        holds the test rather than an Xcode build, while the staging still appears in the
        timeline. The server it started is **left running**, because it is what serves
        the viewer showing that run; once nothing uses it for the idle timeout it shuts
        the simulator down and stays up.

        Every run is recorded as a reviewable test session — timestamped steps, a screen
        recording and the run's evidence — under `.simtool/test-sessions/<id>/`, where a
        `report.md` written for a person sits next to `video.mp4`; the viewer's Tests tab
        lists the tests with Run buttons and live progress, and its History subtab the
        recorded sessions with the timeline synced to the video — including a run an
        agent started, which the tab follows as it happens. `test_run {"test": "<file>"}`
        answers with the report: read its **`verdict`** — `satisfied`, `unsatisfied`,
        `inconclusive` or `infra` (anything but `satisfied` is an answer, not a failed
        call). Its other parameters: `repeat` (an intermittent claim), `evidence`
        (`none`, `failure`, `full`), `noSession`, `noBuild` (judge what is installed),
        `stopServer` (stop a server the run started), `var` (`NAME=value`). A run is a
        long call: past 45 s it answers a job id for `job_wait`. `test_list` lists this
        project's recorded sessions with their verdicts (it needs a server started for
        this project). One test runs at a time.

        **To write one, or to run the bug/feature loop, use the `simtool-test` skill** —
        it owns the file format, the criteria and the verdicts.

        #### Reading live model state (`@SimToolDebugState`)
        To observe view-model state while driving the app, use the state logger:

        1. **Annotate** the model: `import SimToolStateLogger`, put `@SimToolDebugState`
           on the `@Observable` / `ObservableObject` class, and register the instance —
           e.g. at the end of `init`:
           ```swift
           #if DEBUG
           if #available(iOS 17.0, *) {
               Task { @MainActor in SimToolState.track(self, poll: .milliseconds(500)) }
           }
           #endif
           ```
           (`@Observable` → diff via observation; plain `ObservableObject` → polling, so
           pass `poll:`.) Add the `SimToolStateLogger` product to the target's
           dependencies; with a generated project (Tuist, XcodeGen, …) regenerate and
           rebuild afterwards.
        2. **Launch with the logger armed**: `server_start`, then `app_launch` (it arms
           `SIMTOOL_STATE_LOGGER` and `SIMTOOL_SERVER_URL` itself).
        3. **Read snapshots incrementally** from the server (`session.url`):
           ```bash
           curl -s "http://127.0.0.1:<port>/api/v1/state/events?since=<cursor>&limit=500"
           # → { events:[{name, seq, snapshot, launchId, cursor}], nextCursor }
           ```
           Poll with `since=nextCursor`. Keep only events whose `launchId` matches the
           running app (the latest from `GET /api/v1/launches`), or a previous run bleeds
           into step 1.

        **What state logging cannot see — get it from OSLog instead:** the serializer
        emits only scalars and collections of scalars. `Decimal` (money amounts), nested
        structs/classes, and enums-with-payload render as `<Type>` placeholders, so their
        changes produce no event. Likewise, state that never lands in a tracked property
        (e.g. an error routed straight to a presenter, leaving `errorState == nil`) is
        invisible here — grab it from OSLog.

        ### Live browser viewer
        `server_start` starts the project's server and answers its `session.url`: open
        that URL in a browser (the embedded one, if the agent has it) — the viewer shows
        the device beside an inspector (Network, Logs, State, Accessibility, Tests,
        Activity, Device; ⇧⌘P lists every action). The mouse on the screen is a live
        finger — hold, drag, wheel-scroll, Option for pinch; the Accessibility tab picks
        elements and copies them as YAML steps. A person can also annotate the screen
        (toolbar **Annotate**) and paste the notes as one prompt — `SimTool annotations
        — N items · <bundle> · <device>`, then `1. [Change|Question] <Role> "<label>"
        (id: …, frame x,y w×h)` and their words; frames are in points, as `input_tap`
        takes them, and a `Region (frame …)` lists the elements inside it. The server
        captures the served app's OSLog **and** stdout from the start when it was started
        with an `app`. On an iPhone Duo the bar under the device folds it (Closed / Book
        / Open) and its 3D switch shows the folded device with the lit panel live on it —
        clicks on that screen land on the panel; `doctor` says when 3D is unavailable,
        and why. `server_stop` stops it.

        #### The viewer on another device, or on a Mac other people share
        That is a person's `simtool serve` (it has options `server_start` has no
        parameter for). `simtool serve --network` (`server.network: true` in the config;
        macOS 15 or later) opens the server's port to the local network over HTTPS: an
        iPhone, an iPad or another Mac opens the address `serve` prints — the viewer's
        **Network** button shows it as a QR code — while this Mac keeps plain HTTP on
        `127.0.0.1`, so `simtool mcp` and the loggers work as before. What `--help` does
        not say:

        - **A device trusts SimTool's certificate once.** `http://<mac>.local:<port>/`
          opened on that device gives the certificate and the steps; the person installs
          it there, comparing its fingerprint with the one `serve` prints. Until then
          the browser refuses the HTTPS address. `server.tls.certificate` /
          `server.tls.key` in the config serve a certificate the devices already trust
          instead, and then nothing is installed.
        - **macOS Firewall asks once per `simtool` binary** — after every upgrade
          again — and only a person can allow it; until then other devices just wait.
          `serve` prints a reminder while the firewall has no rule for it.
        - **There is no password.** Whoever reaches the port sees the screen, drives
          the device and reads the app's requests and logs, tokens included. Open it
          only when asked to, on a network of people who may see all that — and say so.
        - From the network, what acts on the Mac rather than on the simulator answers
          `403`: stopping SimTool's processes, the webcam, Reveal in the Finder and
          installing a build from a URL (an uploaded build installs) — unless the
          server was started with `--install-from https://builds.example/simulator/`:
          then a build from under that folder installs, without `headers`, and a
          redirect out of it stops the download. A site's page acts as the person on
          it (**User** in Activity), not as an agent.

        One server serves one simulator, so a Mac several people use runs a server per
        simulator, each on a port of its own and started with `--asleep`: it answers at
        once and boots its simulator when it is first used, so a restart of the Mac
        does not boot them all. Without `--network` such a server is reached through
        SSH, with nothing to install or trust: `ssh -N -L <port>:127.0.0.1:<port>
        user@<mac>`, then `http://localhost:<port>`. With `--network`, `--allow-origin
        https://site.example` also lets that site's pages frame the viewer, read `GET
        /api/v1/status` and start the simulator (`POST /api/v1/device/wake`) — and,
        with `--install-from`, install a build from under that folder and follow the
        job (`POST`/`GET /api/v1/app/install`, CORS preflight answered) — nothing
        else. Before booting one more simulator there, read what the Mac has left
        (`machine` in `GET /api/v1/processes`), and slim the simulators (`serve --slim`,
        or `POST /api/v1/device/slim`). The runbook — launchd, what it costs the
        machine, restarting and removing it:
        https://github.com/platacard/SimTool/blob/main/docs/remote.md

        ## Workflow

        1. `project_status`. No config yet? `project_init`, fill in the `# TODO`s.
        2. Decide the configuration (mock-friendly debug vs. a real backend). Ask if
           unclear.
        3. If launching a scenario, ask the user (`AskUserQuestion`) for the concrete
           values — do not guess account/environment/screen. Skip for plain build & run
           / build-only.
        4. Build the `launchArguments` list.
        5. `app_launch` with the project options and chosen config/device. A fresh build
           can take ~30 s to several minutes: when it answers a job id, `job_wait` for it
           (the progress lines are useful feedback).
        6. For UI verification take a `screenshot` (or `ax_tree` for ids), or use the
           live viewer.

        ## Notes

        - **Simulator lifecycle.** A booted simulator burns a core doing nothing, so
          SimTool shuts down what it holds: a simulator it booted, or one a SimTool
          server runs on. It goes down when its server stops (`server_stop`), or once
          nothing used it for the idle timeout — 15 min by default; `idleTimeout:` in
          `.simtool/config.yml` (a running server picks up an edit),
          `SIMTOOL_IDLE_TIMEOUT`, or `simtool serve --idle-timeout` (`off` keeps it up).
          Use is a tool call, a request, a test run, a person in the viewer — not a
          viewer tab left open. An `xcodebuild` running on it keeps it up until the run
          ends.
          - Let SimTool boot it: don't `xcrun simctl boot` first. Every tool that
            drives a simulator (`app_launch`, `input_*`, `ax_*`, `test_run`,
            `server_start`) boots a shut-down one itself, with a note in its answer. A
            simulator you boot by hand and only drive with tools is not SimTool's to shut
            down.
          - After a pause the simulator may be off while its server and viewer stay up
            — the viewer says *Simulator off* and offers **Start simulator**. That is
            expected, not a failure: the next tool call, or a request to the server that
            acts on the device, boots it again first (~10–40 s) and then runs; the
            server takes on a boot a SimTool tool starts by itself. `GET /api/v1/status`
            says `power`. What the app keeps on disk survives; the running app does not.
          - With `--all-tools`, `reap {"dryRun": true}` lists what SimTool holds and how
            long it has been unused; `reap {"all": true}` shuts it all down now.
        - **SimTool's processes.** With `--all-tools`, `ps` lists every SimTool process
          on the Mac — servers from any `simtool` binary with their helpers, the reaper,
          running tool sessions — and marks **orphans**: helpers whose server is gone.
          `kill {"sessionId": "<pid>"}` stops one (a server through its session, so its
          simulator shuts down) and refuses a PID that is not SimTool's; `kill
          {"orphans": true}` stops the orphans. Other agents' servers are in that list
          too (`sessions` lists the servers alone): stop only what you started. A
          server's `GET /api/v1/processes` is the same list with what the Mac spends:
          memory and CPU of each process, of each booted simulator and of the Mac itself
          (`machine`) — check it before booting another simulator on a shared Mac.
        - Scenarios that talk to a real backend (auto-login, remote config) need the
          device to have network access to it; failures are typically logged and leave
          the regular screen for manual entry.
        - simtool keeps per-project state in `.simtool/` at the repo root (self-gitignored
          via an auto-created `.gitignore`): the config `.simtool/config.yml` (simulator,
          app, build, launch profiles), build checksum metadata in `.simtool/build/`,
          YAML tests in `.simtool/tests/`, and recorded sessions with their evidence in
          `.simtool/test-sessions/`. Discovered by walking up from the working directory
          the server was started in. Because the directory is gitignored, a test travels
          as a file: send the YAML, and the session's `report.md` or `video.mp4` when they
          help.
        - With a generated project (Tuist, XcodeGen, …), switching git branches can
          desync it; if a build fails with a missing input file, regenerate the project
          before rebuilding.

        """#
}
