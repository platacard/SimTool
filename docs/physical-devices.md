# A physical iPhone or iPad

SimTool drives a real iPhone or iPad the way it does a simulator: the same
viewer, the same `--device`, the same `input_*` and `ax_*`
tools of [`simtool mcp`](mcp.md). It reaches the device through [AXe](https://github.com/cameroncooke/AXe)
2, which sends touches, keys and buttons and reads the accessibility tree over
the connection Xcode's CoreDevice keeps — by cable or over the network.

It does not show the device's screen: the device is in your hand. The viewer is
there for what the screen does not tell — the app's network calls, logs and
state, the accessibility tree, performance — and for the device's buttons and
keys.

## What it needs

- **AXe** — SimTool carries its own ([install](install.md)); the `doctor` tool
  names it and the devices it sees. A device on the network needs SimTool's: it
  reaches a device over Wi-Fi, where AXe's own release cannot (below).
- **The device paired in Xcode**, with **Developer Mode** on, connected by cable
  or on the same network, and **unlocked**. Neither SimTool nor AXe pairs,
  enables Developer Mode, mounts the disk image or unlocks the device;
  `doctor {"device": "<udid>"}` checks each of these and says what to do.
- Apple silicon and macOS 14, as for the rest of SimTool.

## Finding and serving it

```
devices {}                            // simulators, then the physical devices
```

```sh
simtool serve --device "My iPhone" --web
simtool serve --device 00008150-000A1B2C3D4E5F60
```

The `devices` tool lists the devices AXe can drive under the simulators, with
their model, iOS version and whether they are ready; each physical one is marked
`"kind": "physical"`. `serve --device` and every tool's `device` take a device's hardware UDID or its name (or
a part of it — `Alex's iPhone` matches `Alex’s iPhone`). A device is never
picked for you: `booted` and an empty `device` still mean a simulator.

### A person allows it first

A device is somebody's own, so SimTool asks before it connects to one: an alert
on the Mac's screen — *Allow SimTool to connect to “My iPhone”?* — naming the
program (`simtool mcp` or `simtool serve`) and the directory it was started in, with **Don't Allow** as its default
button.

- `simtool serve` asks every time it starts on a device (`--detach` too: the
  alert comes before the session is reported).
- A tool that drives a device — `input_*`, `ax_*`,
  `app_install` — asks unless a server of SimTool's is
  on that device, or a tool was allowed on it in the last ten minutes: a run
  of taps is one question.
- Nothing is remembered beyond that, and there is no flag or variable that
  answers for a person. Don't Allow, no answer in two minutes, or no screen to
  ask on (SSH, a CI machine) all end the call with an error, and SimTool
  does not connect.

The alert guards against surprise — a script or an agent taking the phone on
your desk — not against intent: it is SimTool's own check, and AXe itself
and Xcode's tools reach a paired device without it.

`serve` prints `Device: <name> — a physical device…` and the viewer shows
*physical device* in its status bar. Nothing is booted, leased or shut down:
`--asleep` and `--idle-timeout` have nothing to do for a device, and stopping
the server leaves the device as it is.

## What works

| | On a physical device |
|---|---|
| **The screen** | Not shown, and not streamed: where a simulator's picture is, the viewer says so. The two ways a device gives its picture are no good for it — its own H.264 stream goes through the media engine of the device's calls (AVConference, `avconferenced`), and while it runs apps on the device get no camera and no microphone; its screenshots are PNGs of some 10 MB each, one or two a second (an iPhone Air with iOS 27.2.1, by cable). One picture when asked is still there: the viewer's screenshot button, `GET /api/v1/screenshot`. |
| **Touches** | `input_tap`, `input_long_press`, `input_swipe`, `input_scroll`, `input_fling`, `input_drag` and `POST /api/v1/input`, in screen points — with no picture in the viewer there is nothing there to put a finger on, and a click where the screen would be does nothing. Through SimTool's own AXe a gesture goes to the device as it moves — down, every move, up (`axe touch-stream`); a finger held still is reported still, so a scroll stops where it stopped. The first touch after half a minute without input waits for AXe to check that the device is unlocked (about half a second). Another AXe (`SIMTOOL_AXE`, PATH) takes a gesture as one command, replayed once it is whole — one finger only. |
| **Keys** | The viewer's keyboard mode presses each key on the device as it goes down, with ⌘ ⇧ ⌥ ⌃ held. |
| **Buttons** | Home, Lock and Siri. Lock locks the device: a person has to unlock it again. |
| **Rotation** | Rotate left / right in the viewer, `input_rotate`, the Device tab's orientation, through AXe — Orientation Lock must be off. iOS on a device follows its own motion sensors and may not keep a turn asked for in software (an iPhone Air with iOS 27.2.1 held upright did not turn, in any app): SimTool checks the screen afterwards and says so instead of reporting a turn that did not happen. For a device turned by hand SimTool reads its orientation every two seconds and turns the touches by it. |
| **Tools** | The `input_*` tools (tap, long press, swipe, scroll, fling, drag, type, button, rotate) and `ax_tree` / `ax_find` with `device`. `input_type` sends US key positions, up to 256 bytes a call (SimTool splits longer text); focus the field first. The device reads the keys with its own hardware keyboard layout: with a non-Latin keyboard in use (Russian, say) Latin text arrives as that layout's letters — `hello` typed as `руддщ` — so make an English keyboard the device's own before typing Latin text. |
| **Accessibility and screenshots** | The Accessibility tab, `ax_tree`, `GET /api/v1/ax/tree` and `GET /api/v1/screenshot`. A device reads its tree in about a second, plus 44 ms an element, and AXe gives up after 20 seconds (`treeUnavailable`): a busy screen — an app's home with dozens of widgets — or a web page in Safari may not read at all, where a simulator's does; a modal alert hides the tree until it is closed on the device. |
| **Performance** | The Performance tab and `GET /api/v1/performance`: frames on the screen, GPU, CPU, the app's energy impact and memory, the busiest processes — a sample a second from the device's Instruments hub once you press Start ([below](#performance-heat-and-frames)). |

## Your app on the device

A device takes a build for `iphoneos`, signed with a development (or ad hoc)
profile that names it — `xcodebuild … -destination 'generic/platform=iOS'`,
or your build system's device build. Install it — `path` is required here:
the config's `appPath:` is a simulator build — then launch it through the
server:

```
app_install {"path": "./DerivedData/Build/Products/Debug-iphoneos/MyApp.app", "device": "My iPhone"}
```

```sh
simtool serve --device "My iPhone" --app com.example.myapp --network
curl -X POST http://127.0.0.1:3200/api/v1/app/launch \
  -H 'Content-Type: application/json' -d '{"bundleId":"com.example.myapp","arguments":["-SkipOnboarding"]}'
```

The viewer's Launch and Relaunch, `POST /api/v1/app/launch` and a build
installed from a URL with `launch` start it through `devicectl`, with the
launch's arguments and variables, and end the one that ran.

**Network and State need `--network`.** The loggers report to the server's
address: on a simulator that is the Mac's loopback, on a device its own. Served
with `--network`, SimTool hands an app it launches on a device the server's
HTTPS address on the network instead (`SIMTOOL_SERVER_URL`), and the app's calls
and state show as they do from a simulator — the same SDK, the same tabs. The
device has to be on the Mac's network and trust SimTool's certificate, once:
open the `http://` address `serve` prints in Safari on the device, install the
profile, and turn it on under Settings → General → About → Certificate Trust
Settings. Without it the app's posts fail TLS and the tabs stay empty.

**Logs carry the app's console and its OSLog.** `devicectl` runs the app with
its console attached, and SimTool launches it with `OS_ACTIVITY_DT_MODE`, as
Xcode does, so the unified log (`os.Logger`, `os_log`) is mirrored onto the
console too. Every line goes to the Logs tab: a line with a category is an
OSLog entry — its time, process, pid and category read from it — any other is
stdout. Two things a simulator's log has are not on the console: the level
(every entry reads Default) and the subsystem. Only the app SimTool launched is
heard, from its launch on.

### The Mac's network, VPN included, for the app

Backends a company reaches only over its VPN are out of reach for a device
without that VPN. The server then offers the app a way through the Mac: an
HTTP CONNECT proxy behind its TLS, on its own port, given to the app it
launches as `SIMTOOL_PROXY_URL` — `https://<launch>:<token>@<this Mac>:<port>`.
The door checks the token and hands each CONNECT to SimTool's proxy on the
Mac's loopback. A connection through it leaves from the Mac, by the Mac's
routes and VPN; TLS to the backend runs inside the tunnel, so the proxy sees the
host and port only — unless the project lists the host in `network.intercept`,
whose traffic the proxy decrypts and logs ([SimTool's proxy](proxy.md); the
device then trusts SimTool's interception authority, offered on the same page
as its certificate). Only the token opens it — a new one each time the server
starts, unless `SIMTOOL_PROXY_TOKEN` pins one (16 or more letters, digits, `-`
or `_`) — and this Mac's own loopback is not a destination. The Network tab
shows each connection through it as a `tunnel` row: its host, how long it was
open and how much went each way.

An app opts in, in its debug build, with the network logger SDK: one call
before its first connection routes its Network.framework connections —
URLSession, and SwiftNIO on Network.framework, gRPC and Connect included —
through the proxy; hosts it reaches directly, or the only hosts it routes, and
where it logs are its own to pass ([the network logger
SDK](network-logger.md#on-a-physical-device)):

```swift
#if DEBUG
import SimToolNetworkLogger

SimToolProxy.routeConnections(log: { logger.info("\($0)") })
#endif
```

The proxy's TLS is checked against SimTool's certificate, which the device
already trusts for the loggers.

## Performance: heat and frames

The viewer's **Performance** tab (⌥8) charts what the device spends while you
use it, a sample a second, on one time axis:

- **Frames per second** — the frames Core Animation put on the screen, the
  whole device's (0 while nothing changes; up to 120 on a ProMotion screen);
- **GPU utilization** — the device's and its renderer's, in percent;
- **CPU** — the whole device's and the app's, in percent of all cores;
- **the app's energy impact** — Xcode's Energy gauge, by cause (CPU, GPU,
  display, networking), in the device's own relative units;
- **the app's memory** — its footprint;
- **the busiest processes** — CPU, memory and the device's power score each.

The app is the one SimTool launched on the device, or the served one
(`--app`). A click on a chart marks that moment with a named line across every
chart — "screen opened", "effect off", typed where you clicked (Enter on a
focused chart marks the moment the arrow keys chose); a click on a mark offers
to delete it. **Export CSV** saves the samples and the marks. The tab keeps the
last 30 minutes.

It reads the device's own Instruments hub, as Xcode's gauges do, through
SimTool's AXe (`axe device-metrics`, by cable or over Wi-Fi) — and only once you
press **Start**, until **Pause**: a server starts with it paused, and opening the
tab reads nothing, as reading costs the device a few percent of a core. Started,
it reads on with the tab closed; a recording reads the device while it runs,
started or not. A device that locks or drops off the network is read again once
it is back.

The device has no thermometer the hub reports. Heat is what it spends: the
energy impact, CPU and GPU. To tell what an app costs, compare runs made the
same way:

- **Over Wi-Fi, not by cable.** On a cable the device charges, and charging heats
  it; the tab says so when it is wired.
- **Watching costs the device too.** The hub and `sysmond` take a few percent of a
  core for the tab; the process list marks what the tab itself costs. Nothing
  else of SimTool's runs on the device: its screen is not captured.
- **Minutes, not seconds.** A device warms slowly and slows itself down when it
  is hot — the frame rate drops a while after the load began. Keep the same
  screen up for several minutes, and set a mark where it changes.

### Recordings, to compare later

**Record** on the tab names a recording and starts it; **Stop** keeps it in the
project, `.simtool/performance/<id>.json`, with every sample, the marks set
meanwhile, and what they come to — as a whole and between each two marks:
frames (avg, p5),
GPU, the device's and the app's CPU, the app's energy impact (avg, p95) and its
memory. The live charts get a mark where a recording started and where it
stopped; the recording itself leaves those two out — they are its edges. While
a recording runs the server reads the device whether the tab is open or not, and
a server that stops keeps the recording with what it has.

**Recordings** lists them, newest first. Open one to see its charts; pick two to
compare them: a table of each figure side by side with the difference — green
where B does better, red where worse — the same for the stretches whose marks
share a name in both ("Effect open"), and both runs on one chart each, from
their starts. The comparison says when the two were not made the same way:
another device or app, a cable.
Download keeps a recording as JSON; Delete removes it from the project.

For a fair comparison record the same screen the same way, minutes each, over
Wi-Fi — and name the marks the same in both runs.

`GET /api/v1/performance` answers the same samples, and the recordings have
their routes ([HTTP API](http-api.md)).

## What only a simulator does

A physical device has no `simctl`. These answer with a sentence naming what is
a simulator's — `… works on a simulator only: <device> is a physical device` —
and never fail half-way: paste and pasting images, the software- and
hardware-keyboard switches, the app switcher button, shake, folding, device
settings (appearance, text size, accessibility, status bar, location, biometrics,
push, permissions, keychain), the camera, network conditions, the app card,
log capture of an app SimTool did not launch, screen recordings, test runs and
test sessions. The
viewer hides the buttons for them; the Device tab keeps the orientation.

## When something goes wrong

- **`doctor` with `device`** (`doctor {"device": "<udid>"}`) — pairing, Developer Mode, the
  connection, the disk image, the lock and the screenshot service, each with its
  fix.
- **"No route to host" from a device on Wi-Fi** — the tunnel macOS keeps to a
  device on the network has a route bound to its own interface only, and AXe's
  release (2.2) dials it without one; on a cable it reaches the device all the
  same. SimTool's AXe dials through the tunnel's interface
  ([`Vendor/AXe`](../Vendor/AXe/README.md)): the error means another AXe runs —
  the `doctor` tool says which.
- **"The CoreDevice service directory port was not found"** — this Mac hides
  network connections from AXe; the error ends with a line to paste in
  Terminal (`axe device-port …`; with SimTool's AXe, `libexec/axe/axe` of the install),
  which saves the port until the device's tunnel is recreated.
- **A gesture or a key did not land** — SimTool's own log (the Logs tab's
  SimTool source, or `serve --verbose`) carries AXe's reason: the device locked,
  the connection lost, the orientation still changing.

## Trying the device path on a simulator

For working on this code without a device at hand, `SIMTOOL_DRIVE_WITH_AXE`
names simulators (UDIDs, comma-separated) that SimTool then drives as it would a
device: touches, keys and buttons through AXe, no picture of its screen, and
the same refusals. It is a development aid, not a feature.

```sh
SIMTOOL_DRIVE_WITH_AXE=<simulator udid> simtool serve --device <simulator udid> --web
```
