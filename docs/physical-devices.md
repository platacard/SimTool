# A physical iPhone or iPad

SimTool streams and drives a real iPhone or iPad the way it does a simulator:
the same viewer, the same `--device`, the same `simtool input` and `simtool ax`
commands. It reaches the device through [AXe](https://github.com/cameroncooke/AXe)
2, which sends touches, keys and buttons and reads the screen and the
accessibility tree over the connection Xcode's CoreDevice keeps — by cable or
over the network.

## What it needs

- **AXe 2 or later** — `brew tap cameroncooke/axe && brew install axe`, or
  `brew upgrade axe`. `simtool doctor` names the installed version and the
  devices AXe sees.
- **The device paired in Xcode**, with **Developer Mode** on, connected by cable
  or on the same network, and **unlocked**. Neither SimTool nor AXe pairs,
  enables Developer Mode, mounts the disk image or unlocks the device;
  `axe doctor --udid <udid>` checks each of these and says what to do.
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
| **The viewer's finger** | Taps, long presses, swipes, flings, scrolls and drags. A device takes a gesture as one AXe command, so the finger is gathered until it lifts and replayed then, along the path it drew and in the time it took: the screen answers a moment after the finger lifts, not while it moves. Two-finger gestures are not replayed. |
| **Keys** | The viewer's keyboard mode presses each key on the device as it goes down, with ⌘ ⇧ ⌥ ⌃ held. |
| **Buttons** | Home, Lock and Siri. Lock locks the device: a person has to unlock it again. |
| **Rotation** | Rotate left / right in the viewer, `simtool input rotate`, the Device tab's orientation, through AXe — Orientation Lock must be off. iOS on a device follows its own motion sensors and may not keep a turn asked for in software (an iPhone Air with iOS 27.2.1 held upright did not turn, in any app): SimTool checks the screen afterwards and says so instead of reporting a turn that did not happen. For a device turned by hand SimTool reads its orientation every two seconds and turns the picture and the touches by it. |
| **CLI** | `simtool input tap / long-press / swipe / scroll / fling / drag / type / button / rotate` and `simtool ax tree / find` with `--device`. `type` sends US key positions, up to 256 bytes a command (SimTool splits longer text); focus the field first. The device reads the keys with its own hardware keyboard layout: with a non-Latin keyboard in use (Russian, say) Latin text arrives as that layout's letters — `simtool axe` typed as `ышьещщд фчу` — so make an English keyboard the device's own before typing Latin text. |
| **Accessibility and screenshots** | The Accessibility tab, `simtool ax`, `GET /api/v1/ax/tree` and `GET /api/v1/screenshot`. A device reads its tree in about a second, plus 44 ms an element; a modal alert hides the tree until it is closed on the device. |

## What only a simulator does

A physical device has no `simctl`. These answer with a sentence naming what is
a simulator's — `… works on a simulator only: <device> is a physical device` —
and never fail half-way: paste and pasting images, the software- and
hardware-keyboard switches, the app switcher button, shake, folding, device
settings (appearance, text size, accessibility, status bar, location, biometrics,
push, permissions, keychain), the camera, network conditions, apps (install,
launch, terminate, the app card), log capture, screen recordings, test runs and
test sessions. The viewer hides the buttons for them; the Device tab keeps the
stream settings and the orientation.

## When something goes wrong

- **`axe doctor --udid <udid>`** — pairing, Developer Mode, the connection, the
  disk image, the lock and the screenshot service, each with its fix.
- **"The CoreDevice service directory port was not found"** — this Mac hides
  network connections from AXe; the error ends with a line to paste in
  Terminal (`axe device-port …`), which saves the port until the device's tunnel
  is recreated.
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
