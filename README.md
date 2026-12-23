# SimTool

Stream, drive and inspect iOS Simulators — and a connected iPhone or iPad —
from a browser or an AI agent.

![The SimTool viewer: the simulator on the left; on the right the app's network traffic, with a WebSocket session's messages and the picked message's payload](docs/images/simtool-viewer.png)

SimTool runs a local server beside a simulator and gives you:

- **A browser viewer** — the live screen with touch, keyboard, rotation,
  screenshots and recordings, and an inspector beside it: **Network**, **Logs**,
  **State**, **Accessibility**, **Device**, **Tests** and **Activity**. With
  `serve --network` an iPhone, an iPad or another Mac on the same Wi-Fi opens
  it too, over HTTPS ([usage](docs/usage.md#the-viewer-on-other-devices)).
- **An MCP server for coding agents** — `simtool mcp` gives Claude Code, Codex
  and other agents the simulator as tools: install and launch the app, taps and
  gestures, the accessibility tree, a screenshot, logs, network, mocks, device
  settings, a YAML test with a verdict — and a bad network (3G, Edge, 100%
  loss, …) for the app on one simulator, without touching the Mac's
  ([for agents](docs/mcp.md)).
- **YAML tests** — steps that wait for the accessibility tree instead of
  sleeping, each run recorded with its video, network, logs and state per step.
- **Libraries for your app** — `SimToolNetworkLogger` reports calls and streams
  of any protocol (HTTP, gRPC, WebSocket, …), and `SimToolStateLogger` streams
  `@Observable` model state. Both are for debug builds.
- **An HTTP API** — what the viewer and the MCP server's tools use, open to
  your own tools and to a simulator on another Mac.
- **A physical iPhone or iPad** — paired in Xcode, by cable or over the
  network: the same viewer and `device`, with touches, typing, buttons and
  the accessibility tree — its screen stays on the device — through [AXe](https://github.com/cameroncooke/AXe) 2
  ([physical devices](docs/physical-devices.md)).

## Install

Apple silicon (arm64), macOS 15 or newer, and Xcode with simulator runtimes.
SimTool carries its own [AXe](https://github.com/cameroncooke/AXe), which drives
the accessibility tree, typing and physical devices.

```sh
brew tap platacard/simtool
brew trust platacard/simtool
brew install simtool
simtool --version
```

Or pin the version per project with [mise](https://mise.jdx.dev):
`mise use github:platacard/SimTool@1.5.0`. Manual downloads, checksums and
prerequisites: [docs/install.md](docs/install.md).

## Quick start

Add SimTool to your coding agent, in the project's `.mcp.json` (Claude Code) —
[Codex and the options](docs/mcp.md):

```json
{
  "mcpServers": {
    "simtool": {
      "command": "simtool",
      "args": ["mcp"]
    }
  }
}
```

Then ask the agent: *"set up simtool for this project"* — it writes
`.simtool/config.yml` (the app, to commit) and `config.local.yml`
(this machine's simulator) with `project_init`, and launches the app with
`app_launch` — the `.app` your build system made, which `appPath:` in the config
names: SimTool does not build apps. From there: *"tap Continue and tell me what
the screen shows"*, *"mock `GetProfile` to fail and see what the app does"*,
*"write a test for this bug and run it"*. How to write such a test the agent
learns from the [`simtool-test` skill](skills/simtool-test/SKILL.md), which the
server serves [along with the tools](docs/mcp.md#the-skill).

To watch, or to drive it yourself, start the viewer — for the project's
simulator, or any other:

```sh
simtool serve --web                                # the config's simulator
simtool serve --device "iPhone 17 Pro" --web
simtool serve --device "My iPhone" --web           # a paired iPhone, through AXe 2
```

## In your app

Link the libraries in debug builds (iOS 17 or later), pinned to the release of SimTool:

```swift
.package(url: "https://github.com/platacard/SimTool.git", exact: "1.5.0"),
```

```swift
import SimToolNetworkLogger

let logger = SimToolNetworkLogger.resolved()        // nil unless SimTool armed the app
logger?.instrument(URLSessionConfiguration.default) // URLSession traffic
let chat = logger?.startStream(.websocket, url: socketURL)
chat?.received(.text(json), channel: "chat:1")      // and any other protocol, call or stream
```

SimTool arms the loggers for the app it launches — `app_launch`, the viewer's
Launch, `simtool serve --app`. See
[the network logger SDK](docs/network-logger.md) and
[the model state inspector](docs/state-inspector.md).

## Documentation

- [The viewer and the server](docs/usage.md) — the viewer, its tabs, the
  processes and simulators SimTool holds
- [SimTool for coding agents](docs/mcp.md) — `simtool mcp` in Claude Code and
  Codex, the tools, jobs, scripting
- [What the tools do](docs/tools.md) — gestures, device settings, camera,
  network conditions, a slim simulator
- [A physical iPhone or iPad](docs/physical-devices.md) — what AXe 2 drives on a
  real device, what stays a simulator's
- [Tests and sessions](docs/tests.md) — YAML tests, verdicts, evidence, sharing
- [Installing and launching apps](docs/app-launch.md) — where the built app
  comes from, reinstalls, launch arguments
- [The network logger SDK](docs/network-logger.md)
- [SimTool's proxy](docs/proxy.md) — the app's traffic decrypted and logged
  without code in its network layer
- [Model state inspector](docs/state-inspector.md)
- [Project config](docs/project-config.md) — `.simtool/config.yml` shared,
  `config.local.yml` personal, the app's path, launch profiles, deeplinks
- [SimTool on a shared Mac](docs/remote.md) — a CI Mac's simulator for people
  elsewhere: launchd, what it costs the machine, SSH or VPN, the stream's
  settings over a slow link
- [HTTP API](docs/http-api.md)
- [Install](docs/install.md) and [releasing](docs/release-distribution.md)

## Build from source

Two SwiftPM packages: the root vends the app libraries, `Tool/` builds the `simtool` binary.

```sh
swift build --package-path Tool
swift run --package-path Tool simtool mcp --list-tools   # the tools an agent gets
swift test && swift test --package-path Tool
```
