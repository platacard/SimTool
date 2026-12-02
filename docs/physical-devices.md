# A physical iPhone or iPad

SimTool streams and drives a real iPhone or iPad the way it does a simulator:
the same viewer, the same `--device`, the same `simtool input` and `simtool ax`
commands. It reaches the device through [AXe](https://github.com/cameroncooke/AXe)
2, which sends touches, keys and buttons and reads the screen and the
accessibility tree over the connection Xcode's CoreDevice keeps — by cable or
over the network.

## What it needs

- **AXe** — SimTool carries its own ([install](install.md)); `simtool doctor`
  names it and the devices it sees. A device on the network needs SimTool's: it
  reaches a device over Wi-Fi, where AXe's own release cannot (below).
- **The device paired in Xcode**, with **Developer Mode** on, connected by cable
  or on the same network, and **unlocked**. Neither SimTool nor AXe pairs,
  enables Developer Mode, mounts the disk image or unlocks the device;
  `simtool axe doctor --udid <udid>` checks each of these and says what to do.
- Apple silicon and macOS 14, as for the rest of SimTool.

## Finding and streaming it

```sh
simtool devices                       # simulators, then the physical devices
simtool serve --device "My iPhone" --web
simtool serve --device 00008150-000A1B2C3D4E5F60
```

`simtool devices` lists the devices AXe can drive under the simulators, with
their model, iOS version and whether they are ready; `--json` marks each with
`"kind": "physical"`. `--device` takes a device's hardware UDID or its name (or
a part of it — `Alex's iPhone` matches `Alex’s iPhone`). A device is never
picked for you: `booted` and an empty `--device` still mean a simulator.

`serve` prints `Device: <name> — a physical device…` and the viewer shows
*physical device* in its status bar. Nothing is booted, leased or shut down:
`--asleep` and `--idle-timeout` have nothing to do for a device, and stopping
the server leaves the device as it is.

## What works

| | On a physical device |
|---|---|
| **The picture** | The device's own H.264 stream (`axe stream-video --format h264`, 60 frames a second on an iPhone Air), decoded, cut to the screen (a device codes it in whole macroblocks: an iPhone Air's 1260 × 2736 arrives as 1264 × 2752) and sent to every viewer as a simulator's is — its frame rate, bitrate and size settings apply. It is turned upright as the interface turns. When Xcode's Device Hub shows the screen it takes the device's one native stream; SimTool then falls back to AXe's screenshot stream (fewer frames, up to 30 a second, upright as it is) and says so in its log. Close Device Hub's screen view and restart `serve` to get the native stream back. |
| **The viewer's finger** | Taps, long presses, swipes, flings, scrolls, drags, and two fingers. Through SimTool's own AXe the finger goes to the device as it moves — down, every move, up (`axe touch-stream`) — so the content follows it as on a simulator, a moment behind (the picture's own delay, about a tenth of a second); a finger held still is reported still, so a scroll stops where it stopped. The first touch after half a minute without input waits for AXe to check that the device is unlocked (about half a second). Another AXe (`SIMTOOL_AXE`, PATH) takes a gesture as one command: the finger is gathered until it lifts and replayed then, faster than it moved — one lifted in motion as a swipe at the speed it lifted with, one that came to rest along its path and kept still before it lifts — one finger only. |
| **Keys** | The viewer's keyboard mode presses each key on the device as it goes down, with ⌘ ⇧ ⌥ ⌃ held. |
| **Buttons** | Home, Lock and Siri. Lock locks the device: a person has to unlock it again. |
| **Rotation** | Rotate left / right in the viewer, `simtool input rotate`, the Device tab's orientation, through AXe — Orientation Lock must be off. iOS on a device follows its own motion sensors and may not keep a turn asked for in software (an iPhone Air with iOS 27.2.1 held upright did not turn, in any app): SimTool checks the screen afterwards and says so instead of reporting a turn that did not happen. For a device turned by hand SimTool reads its orientation every two seconds and turns the picture and the touches by it. |
| **CLI** | `simtool input tap / long-press / swipe / scroll / fling / drag / type / button / rotate` and `simtool ax tree / find` with `--device`. `type` sends US key positions, up to 256 bytes a command (SimTool splits longer text); focus the field first. The device reads the keys with its own hardware keyboard layout: with a non-Latin keyboard in use (Russian, say) Latin text arrives as that layout's letters — `simtool axe` typed as `ышьещщд фчу` — so make an English keyboard the device's own before typing Latin text. |
| **Accessibility and screenshots** | The Accessibility tab, `simtool ax`, `GET /api/v1/ax/tree` and `GET /api/v1/screenshot`. A device reads its tree in about a second, plus 44 ms an element, and AXe gives up after 20 seconds (`treeUnavailable`): a busy screen — an app's home with dozens of widgets — or a web page in Safari may not read at all, where a simulator's does; a modal alert hides the tree until it is closed on the device. |
| **Performance** | The Performance tab and `GET /api/v1/performance`: frames on the screen, GPU, CPU, the app's energy impact and memory, the busiest processes — a sample a second from the device's Instruments hub once you press Start ([below](#performance-heat-and-frames)). |

## Your app on the device

A device takes a build for `iphoneos`, signed with a development (or ad hoc)
profile that names it — `xcodebuild … -destination 'generic/platform=iOS'`;
`simtool app build` builds for simulators. Install it, then launch it through
the server:

```sh
simtool app install ./DerivedData/Build/Products/Debug-iphoneos/MyApp.app --device "My iPhone"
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
  core for the tab. The picture costs more: the device captures its screen every
  frame (`backboardd`, and the GPU), encodes it (`avconferenced`) and sends it
  through its tunnel (`kernel_task`, `remotepairingdeviced`) — about three quarters
  of a core and a sixth of the GPU on an iPhone Air, at 60 frames a second at full
  size whatever the viewer's stream settings, which shape only what the Mac sends
  on. The pause button under the device, right of the keyboard (a physical
  device's only), stops it: the device no longer sends its screen, every viewer
  keeps the last frame, dimmed, and says why, touches still reach the device,
  and the charts get a mark where it went off and on — the same button or
  **Resume** turns it on again (a phone takes a few seconds to let the old
  stream go). The process list marks what is the viewer's.
- **The picture takes the camera and the microphone.** The device sends its
  screen through the media engine of its calls (AVConference, `avconferenced`):
  while it does, apps on it get no camera and no microphone — an iPhone Air with
  iOS 27.2 showed it in Camera and Voice Memos. Pause the picture to use them, or
  to measure an app that does: they come back once the device has ended the
  stream, about 15 seconds after the pause.
- **Minutes, not seconds.** A device warms slowly and slows itself down when it
  is hot — the frame rate drops a while after the load began. Keep the same
  screen up for several minutes, and set a mark where it changes.

### Recordings, to compare later

**Record** on the tab names a recording and starts it; **Stop** keeps it in the
project, `.simtool/performance/<id>.json`, with every sample, the marks set
meanwhile, and what they come to — as a whole and between each two marks (the
picture's own *Picture off* / *Picture on* marks included): frames (avg, p5),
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
another device or app, the picture paused in one and not the other, a cable.
Download keeps a recording as JSON; Delete removes it from the project.

For a fair comparison record the same screen the same way, minutes each, with
the picture paused, over Wi-Fi — and name the marks the same in both runs.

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
viewer hides the buttons for them; the Device tab keeps the stream settings
and the orientation.

## When something goes wrong

- **`simtool axe doctor --udid <udid>`** — pairing, Developer Mode, the
  connection, the disk image, the lock and the screenshot service, each with its
  fix.
- **"No route to host" from a device on Wi-Fi** — the tunnel macOS keeps to a
  device on the network has a route bound to its own interface only, and AXe's
  release (2.2) dials it without one; on a cable it reaches the device all the
  same. SimTool's AXe dials through the tunnel's interface
  ([`Vendor/AXe`](../Vendor/AXe/README.md)): the error means another AXe runs —
  `simtool doctor` says which.
- **"The CoreDevice service directory port was not found"** — this Mac hides
  network connections from AXe; the error ends with a line to paste in
  Terminal (`axe device-port …`; with SimTool's AXe, `simtool axe device-port …`),
  which saves the port until the device's tunnel is recreated.
- **A gesture or a key did not land** — SimTool's own log (the Logs tab's
  SimTool source, or `serve --verbose`) carries AXe's reason: the device locked,
  the connection lost, the orientation still changing.
- **The picture is frozen** — the screen may simply be still; a picture that
  stays frozen while the device changes means the stream stopped: SimTool starts
  it again by itself and logs why — at once after a stream that gave pictures,
  less often while the device does not answer (locked, out of reach); three
  starts in a row without a picture switch to AXe's screenshot stream.

## Trying the device path on a simulator

For working on this code without a device at hand, `SIMTOOL_DRIVE_WITH_AXE`
names simulators (UDIDs, comma-separated) that SimTool then drives as it would a
device: touches, keys and buttons through AXe, the picture from AXe's screenshot
stream, and the same refusals. It is a development aid, not a feature.

```sh
SIMTOOL_DRIVE_WITH_AXE=<simulator udid> simtool serve --device <simulator udid> --web
```
