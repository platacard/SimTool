# What the tools do

The tools of [`simtool mcp`](mcp.md) are the ways an agent drives a simulator —
and a physical iPhone or iPad, paired in Xcode — and each tool's description is
the reference for its parameters. This page is what the descriptions have no
room for: how the gestures move, what a setting really changes, and what a
change looks like in the viewer.

`input_tap`, `input_long_press`, `input_swipe`, `input_scroll`, `input_type`,
`input_button` and `ax_tree` / `ax_find` also take a physical iPhone or iPad as
`device` (its UDID or name, from the `devices` tool): they go through AXe 2,
each gesture as one call, and so do `input_fling`, `input_drag` and
`input_rotate` of the extended set. The other tools are a simulator's and say
so for a device — see [physical devices](physical-devices.md).

```
input_button {"name": "home"}
input_button {"name": "app-switcher"}     // Home pressed twice
input_keyboard {"action": "hide"}         // show | hide | toggle the software keyboard
ax_tree {}
ax_tree {"flat": false}                   // the nested tree
ax_find {"needle": "Continue"}
logs_tail {"lines": 20, "seconds": 2}
logs_tail {"app": "com.example.MyApp", "lines": 20, "seconds": 2}
logs_tail {"app": "com.example.MyApp", "stdout": true, "seconds": 4}
network_snapshot {"seconds": 2, "limit": 50}   // extended set
```

`ax_tree` and `ax_find` omit the bulky raw AXe payload. For the cheapest screen
summary `ax_tree` answers with a flat, depth-annotated node list — identifiers,
labels and frames — and keeps only the nodes an agent can address
(`labeled`); `flat: false` asks for the nested tree. Over HTTP the same are
`?format=flat`, `&labeled=1` and `?raw=1` on `/api/v1/ax/tree` and
`/api/v1/ax/find`.

`logs_tail`'s `app` takes a bundle identifier, a subsystem prefix or a process
name; for a dotted bundle identifier SimTool also matches the final component as
a process name, so the app's `print` output is found more reliably. By default
it samples only unified logging (OSLog). With `stdout` (and `app`) it also
captures the app's `print`/stdout output through `simctl launch --console-pty`,
which **terminates and relaunches the app** to attach its console; each captured
line is tagged with its `source` (`oslog` or `stdout`). For logs that go on,
`logs_follow` reads what the project's server captures.

## Device settings

The simulator's settings and Simulator.app's Debug menu, which Device Hub
(Xcode 27) left out, are tools of the extended set (`--all-tools`). Each one
reads the setting when called without a value, changes it with one, and reports
the change to the viewers watching the device:

```
settings {}                                                  // all of them, as the device reports them
ui {"setting": "appearance", "value": "dark"}                // light | dark
ui {"setting": "text-size", "value": "ax2"}                  // xs…xxxl, ax1…ax5, default, bigger, smaller
ui {"setting": "contrast", "value": "on"}                    // Increase Contrast
debug {"option": "color-blended", "state": "on"}             // slow-animations, color-blended, color-copies, color-misaligned, color-offscreen
debug {"option": "memory-warning"}
biometrics {"action": "enroll"}                              // enroll | unenroll | match | nomatch
push {"alert": "Your order shipped", "app": "com.example.MyApp"}
status_bar {"preset": "clean"}                               // 9:41, full Wi-Fi, charged; or time, batteryLevel…; clear
location {"action": "route", "points": ["37.3349,-122.0090", "37.3318,-122.0312"], "speed": 15}   // set | clear
ui {"setting": "reduce-motion", "value": "on"}               // reduce-transparency, button-shapes, voiceover
ui {"setting": "color-filter", "value": "grayscale"}         // none, grayscale, protanopia, deuteranopia, tritanopia
ui {"setting": "liquid-glass", "value": "tinted"}            // clear | tinted, iOS 26 and later
input_rotate {"orientation": "left"}                         // right, portrait, landscape-left, landscape-right, upside-down
permissions {"app": "com.example.MyApp"}                     // every permission, as the device has it
permissions {"app": "com.example.MyApp", "permission": "notifications", "decision": "deny"}   // grant | deny | reset | always (location)
keychain {"action": "reset"}                                 // add-cert with a file adds a certificate
app_info {"app": "com.example.MyApp", "reveal": "data"}      // the card; bundle | data opens Finder
app_install {"path": "Build/MyApp.ipa"}                      // an .app, an .ipa, or a tar of an .app
camera {"source": "fixtures/code.png"}                       // the camera shows an image; a .mov/.mp4 loops
camera {"source": "webcam"}                                  // the Mac's camera (`camera` names one); off; env
network_condition {"profile": "3g", "relaunch": true}        // a bad network for the app: 3g, dsl, edge, lte, very-bad, wifi, 100%
network_condition {"profile": "custom", "down": 512, "up": 128, "delay": 300, "loss": 2}   // off; list; nothing: show it
```
The colours are the guest render server's own debug options, which CoreSimulator
forwards (`-[SimDevice setCADebugOption:enabled:]`, by number); slow animations
is the darwin notification UIKit reads; a memory warning reaches every process as
memory pressure, which UIKit turns into `didReceiveMemoryWarning`. `match` and
`nomatch` answer a Face ID or Touch ID prompt the app already shows. simctl
cannot read a location back, so the `location` tool and the viewer show the one SimTool last set. Naming any cellular field of the status bar makes simctl fill
in the rest — 5G, full bars, "Carrier" — so `clean` leaves them out.

The accessibility settings go through a helper SimTool builds and runs inside the
simulator, which calls the guest's own libAccessibility setters — the ones
Settings calls — so running apps follow at once; Liquid Glass is UIKit's
`UIViewGlassLegibilitySetting`. A rotation is the device-orientation event
Simulator.app sends; the picture is then read back from CoreDevice whenever the
guest says it turned, whoever turned it, so touches land where they point.
Permissions go through `simctl privacy` where it has them (camera and pasteboard
included), through the device's TCC database for Face ID, speech recognition and
tracking, and through SpringBoard's own record for notifications: SpringBoard
reads that only as it starts, so a notifications change resprings the simulator —
backboardd restarts and takes SpringBoard with it (restarting SpringBoard alone
would leave it unable to turn its interface until the simulator reboots).

## Gestures

Touches are played by SimTool's own HID helper as timed paths, in screen points
(the space `ax_tree` reports frames in) — the same helper the viewer's live
finger uses:

```
input_tap {"label": "Continue"}
input_long_press {"id": "photo", "duration": 1.2}
input_scroll {"direction": "up", "distance": 300}     // content moves 300 pt and stays
input_fling {"direction": "up", "speed": "fast"}      // lifted in motion, keeps going (extended set)
input_swipe {"startX": 200, "startY": 700, "endX": 200, "endY": 300, "hold": 0}
input_drag {"startX": 200, "startY": 140, "endX": 200, "endY": 290}   // extended set
```
On an iPhone Duo every touch — a tool's, the API's, a test's and the viewer's live finger — lands on the panel that is lit, in points of its picture as a screenshot and `ax_tree` show it: the open inner panel reads
951 × 669 pt (landscape) although its framebuffer is portrait, and SimTool turns
each point onto it. The accessibility frames are put on that picture too: an app
built against an older SDK runs in a compatibility window — in the middle of the
open panel, at the cover's leading edge — and reports frames from the window's
corner, and SpringBoard reports its alerts on the panel upright; SimTool moves
both to where they show (the window's place is read off a screenshot once per
app process and panel), so a tap by id or label lands on the element. The viewer shows the lit panel upright, with its own corners, and
follows it as the device folds. The inner panel takes SimTool's own Indigo touches (target
`0x40000003`); the cover is touched through the simulator's HID daemon,
dtuhidd, as Device Hub does — while dtuhidd runs, SimulatorHID keeps the cover's
own touch screen stood down, and an Indigo event sent into it would abort
backboardd.

An iPhone Duo folds from a tool (`input_pose`, extended set), the API, a test and the bar under the device in the viewer:

```
input_pose {"pose": "book"}      // closed | book | open | a hinge angle 0–180
input_pose {}                   // the fold now: open · 180°, inner panel lit
```

Closed (0°) lights the cover; book (130°) and open (180°) the inner panel. The
hinge is swept there as a hand would fold it — SpringBoard folds with
hysteresis, and a jump can leave the panel that was lit — by a helper SimTool
runs inside the simulator, which posts the hinge the way Device Hub's slider
does. A pose returns once the device reports it: the hinge as the guest's
motion service took it and the panel CoreDevice says is lit; one the device does
not take is an error naming what it reports instead. The fold is read back
continuously too — Device Hub's own slider included: `/config` and the event
stream's `device` topic carry it as `fold` (`hingeDegrees`, `pose`, SpringBoard's
`posture`, the lit `panel`), the viewer shows it beside the device's size, under
its Closed / Book / Open buttons, and the activity feed has a pose's result, or a
fold made elsewhere, as an entry. YAML tests take a `pose:` step.

YAML tests change the device's settings with steps too — `appearance: dark`,
`textSize: ax2`, `contrast: on`, `biometrics: match`, `push: { aps: { alert: "…" } }`
(to the test's app), `location: "37.33,-122.01"` (or a `route:`), `statusBar:
clean`, `permission: { camera: deny }`, `rotate: landscape-left` — where the
scenario needs them, so a Face ID prompt is answered after the tap that raised
it. A permission step that ends the app, as iOS does, relaunches it the way the
run launched it. `reset.permissions` pre-answers notifications, camera, Face ID,
speech and tracking too.

Directions are the way the finger moves: scrolling `up` drags the content up, revealing what is below. A `scroll` (and a `swipe`, unless `hold` is 0) slows
down and rests a quarter second before lifting, which leaves the content where
the finger stopped; a `fling` lifts in motion. A `drag` presses 0.8 s until the
item lifts, carries it at 300 pt/s and rests 0.5 s before dropping it — list
reordering and moving items. A long press shorter than ~0.6 s warns that it may
land as a tap. `POST /api/v1/input` takes the same gestures (`scroll`, `fling`,
`drag`, and `swipe` with `velocity`/`hold`), and YAML tests have `scroll:`,
`fling:` and `drag:` steps.

A touch fails rather than answering `ok` when iOS has dropped the touch screen
for the current boot. iOS 26.4 and 27 do that when the simulator's HID daemon
(dtuhidd) starts before anything has touched the screen; the helper claims the
screen as it starts, so only a tool that reached the device before SimTool can
cause it. The error gives the command to reboot the simulator, which brings
touches back.

`input_type` reaches only characters on a US keyboard. For anything else — Cyrillic, accents, emoji, several lines — use `input_paste`: it puts the text on
the simulator clipboard and presses ⌘V in the focused field.

```
input_paste {"text": "Привет, señor 🎉"}
input_paste {"text": "line one\nline two"}
input_paste {"image": "screenshot.png"}
```

Paste grants the foreground app "Paste from Other Apps" (`simctl privacy …
grant pasteboard`), so iOS does not ask "Allow Paste?" each time; iOS still
shows its "… pasted from …" banner for a few seconds, over the top of the
screen. It fails when no text field changed and no keyboard is up — tap a text field first. `image` pastes an image the same way (Xcode 27 or newer); only
fields that take images react — a text view with attributed editing, notes or
chat composers — while a plain text field ignores it. From Xcode 27 on, the
simulator clipboard belongs to CoreDevice and `simctl pbcopy` is silently
ignored; SimTool writes through `devicectl device pasteboard copy` and falls
back to `simctl pbcopy` (text only) on older Xcode.

## In the viewer

In the browser viewer, ⌘V anywhere on the page outside its own fields pastes
the Mac clipboard — text, or an image when it holds no text — into the
simulator. Right-clicking the device screen opens a menu with the same
**Paste** (it asks the browser for clipboard access), **Add clipboard image to
Photos** and **Add files to Photos…** (images and videos) — both put the media
in the simulator's Photos library (`simctl addmedia`), where a photo picker
offers it — **Save** or **Copy screenshot** and **Record video**. While the Accessibility tab
picks elements, a right-click opens the element's menu instead.

The **Device** tab (⌥7) — its sections start folded and stay as you leave them —
is what Simulator.app kept in its menus and Device Hub dropped, as the device
reports it: the appearance, the text size (Dynamic Type)
and Increase Contrast; the render server's debug colours — Color Blended
Layers, Copied Images, Misaligned Images, Off-screen Rendered — and Slow
Animations, each a switch, with Simulate memory warning beside them; Face ID or
Touch ID (whichever the device has): enrolled or not, and a matching or
non-matching face or finger for the prompt on screen; status bar overrides (a
9:41 preset for screenshots, or time, battery and network one by one); the
simulated location — a point or a route — network conditions for the app (a
Network Link Conditioner profile or your own numbers; see below) and a push
notification with its JSON payload. It also holds the accessibility settings Simulator.app reached through
Settings — Reduce Motion, Reduce Transparency, Button Shapes, VoiceOver, Color
Filters (apps read the filter; the simulator's screen shows none) and Liquid
Glass clear or tinted —, the orientation, the app under test's card (version
and build, minimum iOS, its process, its bundle and data container with
Reveal in Finder and Copy), each of its privacy permissions as a choice —
notifications too —, and the keychain: reset it (a proxy such as Proxyman
installs its own root certificate). Each change is an entry in Activity; the
tab reads the device again after it, every few seconds while it is open, and
whenever an agent or a test changes a setting. The command palette has them
too. The rotate button under the device turns it left (⌘←; ⌘→ turns it right), and the stream, touches,
accessibility frames and screenshots follow the turned picture. Files dropped
on the screen go where Simulator.app sent them: images and videos to Photos, an
`.app` bundle or an `.ipa` installed on the device.

## The camera and the network

**The camera.** The simulator has none, so SimTool gives one to the apps it
launches — `app_launch`, `serve --app`, the viewer's Launch and Relaunch, test runs: it loads a small library of its own into the app
(`DYLD_INSERT_LIBRARIES`, built for the simulator on first use) that answers
AVFoundation's camera with a back and a front camera whose picture is an image,
a video played in a loop, or the Mac's webcam. Previews
(`AVCaptureVideoPreviewLayer`), video frames (`AVCaptureVideoDataOutput`, in
the pixel format the app asks for), photos (`AVCapturePhotoOutput`), QR and
barcode scanning (`AVCaptureMetadataOutput`, read with Vision) all see it.
`UIImagePickerController`'s camera is not live: its own camera screen runs a
capture pipeline SimTool does not reach (on the simulator its preview stays grey
and its shutter does nothing), so the picker answers its delegate with the
current picture, as if the photo were taken and Use Photo tapped — at once when
the app presents it, as soon as it shows when it comes inside a SwiftUI
`.sheet` or `.fullScreenCover`. An app that needs a live camera screen gets one
by building it on `AVCaptureSession`. A new picture reaches running
apps at once; an app launched while the camera was off gets it at its next
launch. The Device tab's Camera section takes an image or a video, or the
Mac's camera, and lists the apps that have it; the server runs the webcam
(macOS asks once, for the app that started simtool; the `camera` tool wants a server — `server_start` — for it). An app run from Xcode
gets the camera with the variables `camera {"source": "env"}` answers with, in its scheme's
environment.

**Network conditions.** Network Link Conditioner's profiles — 3G, DSL, Edge,
LTE, Very Bad Network, Wi-Fi, 100% Loss — or your own numbers (bandwidth and
delay each way, packet loss), for the apps SimTool launches on **this**
simulator and nothing else. A simulator's apps are processes of the Mac on the
Mac's own network stack, so nothing inside the device can slow them, and
anything on the Mac's side (Network Link Conditioner itself, `dnctl`/`pfctl`)
would slow the whole Mac — every other simulator and checkout with it — and needs
an administrator. So SimTool loads a small library into the app it launches (as
for the camera, `DYLD_INSERT_LIBRARIES`, built for the simulator on first use)
that routes the app's TCP connections through a relay of its own and releases
each chunk when the emulated link would deliver it: the delay of its direction,
its turn on one link all the app's connections share, a retransmission's wait
when a segment is lost, and a round trip more for a new connection's handshake.
At 100% loss nothing gets through: connections do not come up, open ones go
quiet, and after a minute either fails as TCP would. The app's own threads never
wait, so its other connections go on at their own pace; a change — Off included
— reaches connections already open. Loopback is never touched (SimTool's own
loggers keep reporting); QUIC is refused so HTTP/3 falls back to TCP, which is
held to the condition; other UDP, blocking sockets and the device's own system
services are left alone. An app launched while the conditions were off gets them
at its next launch through SimTool — `relaunch` (or **Relaunch the app to
apply** in the viewer) launches it again as it was last launched. The Device
tab's **Network conditions** section picks a profile or the numbers and lists
the apps held to it; while one applies, the Network tab's toolbar names it. A
server starts on the network as it is and turns the conditions off when it stops.

The **Accessibility** tab shows the served accessibility tree, with anonymous
containers folded away, and picks elements on the screen: the picked element is
drawn with its distances to the screen edges and to the element under the
pointer, in points. Its details offer it as a
YAML step (`- tap: { id: About }`) and as a tool call (`input_tap {"id": "About"}`).

**Measure** beside Pick (or `M`) turns the screen into a ruler, in points: drag
from one point to another, or click one and then the other. The line is labelled
with its length and, when it runs at a slant, with how far across and how far
down. With **Snap** on, an end snaps to the nearest edge or centre line of the
element it is on or near — each axis on its own, the smaller element first — and
to the screen's edges, so the gap between two elements is a drag from one's edge
to the other's; hold ⌥ to place an end freely, ⇧ to keep the line level or
plumb. Scales in points run along the screen while measuring. The status bar reads the measurement while it is drawn, a right-click
copies it, Esc clears it. Measuring and picking share the screen: one turns the
other off, and neither touches the device.

**Annotate** in the toolbar (or `A`) turns the screen into a place to leave
notes for an agent: no click, scroll or key reaches the device while it is on.
Click an element — or drag a rectangle around something without accessibility —
write what should change, mark it **Change** or **Question**, and **Add** (⌘↵);
from the keyboard, the arrows walk the screen's elements, Enter annotates one
and R marks a region. Each note leaves a numbered pin, shown while its element is
still where it was, and the Accessibility tab's **Annotations** view lists them
to edit or delete. They stay in the browser for that simulator until cleared,
and **Copy all** puts them on the clipboard as one prompt:

```
SimTool annotations — 2 items · com.example.app · iPhone 17 Pro (iOS 26.4)

1. [Change] Button "Transfer" (id: home.transfer, frame 16,540 361×52)
   Make it the secondary style.
2. [Question] StaticText "Bienvenido" (frame 24,180 200×20)
   Where does this text come from — a localization key?
```

## A slim simulator

A stock iOS 26 simulator runs some 280 processes — widgets and wallpaper
posters, Siri and on-device intelligence, Spotlight, iCloud, photo analysis,
News, Health… — and keeps about 4 GB in them. `device_slim` (extended set) turns off what an app under test does not need:

```
device_slim {}                                          // the configured or booted simulator
device_slim {"device": "Remote", "keep": ["widgets", "search"]}
device_slim {"all": true}                               // the whole catalog, what the default keeps included
device_slim {"status": true}                            // what is off, as the booted simulator reports it
device_slim {"off": true}                               // everything back
```

A shared Mac's simulator is slimmed at the server's start instead, with
`serve --slim` or `POST /api/v1/device/slim` — see [SimTool on a shared
Mac](remote.md#a-slim-simulator).

By default it keeps on what apps reach for — push notifications (`apsd`),
universal links (`swcd`), StoreKit testing (`storekitd`), the photo picker
(`assetsd`, `medialibraryd`), Contacts and Calendar (the `pim` category) — and
says what stops working with each category it turns off. The categories:
`widgets`, `siri`, `search`, `icloud`, `store`, `pim`, `web`, `family`,
`health`, `photos`, `apps`, `messaging`, `connectivity`, `telemetry`, `mdm`,
`other`; `keep` takes one of them or a single service, repeated or comma-separated. The services that wedge a simulator when turned off
(`nanoregistryd`, `sleepd`, `biomed`…) are never in the list.

Measured on 2026-11-12 (MacBook, Xcode 27.2, iPhone 17 Pro on iOS 26.4, three
simulators side by side, the memory summed over each one's processes):

| | Processes | Memory | CPU of a reboot, first 90 s |
|---|---|---|---|
| Stock | 220–290 | 3.2–4.6 GB | 124 s |
| `device_slim` | 86–97 | 0.8–1.4 GB | 39 s |
| `device_slim` with `all` | 77 | 0.7 GB | — |

Apps launch and take touches and keys, Safari loads pages, an app's own
keychain reads back what it wrote. What goes: wallpaper posters (the Home
Screen is black) and widgets, Spotlight and Settings search, Siri, iCloud.

Each simulator has its own list of launchd jobs turned off, which the host's
`launchd_sim` reads as it boots:
`/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist`.
SimTool writes its services there — and only those: CoreSimulator keeps
entries of its own in the same file — while the simulator is shut down, so a
booted one is shut down and booted again (a viewer watching it shows it off
for a moment), then asked what is off (`launchctl print-disabled system`);
a shut-down one boots slim next time — before its first boot is best, it then
skips most of what a first boot does. The list holds through reboots and
`simctl erase`; `simctl delete` leaves the folder behind. Runtimes before
iOS 18.5 forget it at reboot, so SimTool refuses them. The file is
CoreSimulator's own and undocumented: a runtime that stops reading it shows
up as a slim that does not read back, and the command fails saying so. The
catalog follows simslim's (MobAI-App/simslim, MIT), which measured what each
service costs and what wedges a simulator.
