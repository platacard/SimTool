# HTTP API

Local endpoints:

```text
GET /health
GET /config
GET /api/v1/status
GET /api/v1/devices
GET /api/v1/metrics
GET /api/v1/events (Server-Sent Events)
POST /api/v1/presence
GET /stream.avcc
GET /stream.avcc?sid=<stream id>
GET /stream.avcc?view=3d&theme=dark&bg=1b1d20&aspect=0.8
POST /api/v1/input
GET /api/v1/input/stream (WebSocket)
GET /api/v1/device
POST /api/v1/device
POST /api/v1/device/wake
GET /api/v1/device/slim
POST /api/v1/device/slim
GET /api/v1/app?bundleId=<id>
POST /api/v1/app/reveal
POST /api/v1/app/install
GET /api/v1/app/install
POST /api/v1/app/launch
POST /api/v1/app/launched
GET /api/v1/apps
GET /api/v1/network/condition
POST /api/v1/network/condition
DELETE /api/v1/network/condition
POST /api/v1/input/paste-image
POST /api/v1/photos
GET /api/v1/camera
POST /api/v1/camera
POST /api/v1/camera/webcam
DELETE /api/v1/camera
GET /api/v1/ax/tree?raw=1&format=flat&labeled=1
GET /api/v1/ax/raw
GET /api/v1/ax/find?q=<text>&raw=1
GET /api/v1/launches
GET /api/v1/logs?lines=200&seconds=2
POST /api/v1/logs/capture
GET /api/v1/logs/capture?since=<cursor>&limit=500
POST /api/v1/logs/capture/stop
DELETE /api/v1/logs/launches/<launch id>
GET /api/v1/logs/simtool?since=<cursor>&limit=500
GET /api/v1/logs/mutes
POST /api/v1/logs/mutes
DELETE /api/v1/logs/mutes/<id>
GET /api/v1/network?seconds=2&limit=200
POST /api/v1/network/events
GET /api/v1/network/events?protocol=<name>&session=<id>&since=<iso8601>&limit=200
GET /api/v1/network/events/<id>/image?side=response|request
GET /api/v1/network/image?url=<link>
GET /api/v1/network/media?url=<link>&type=<audio or video type>
DELETE /api/v1/network/launches/<launch id>
POST /api/v1/state/events
GET /api/v1/state/events?since=<cursor>&limit=500
POST /api/v1/mocks
GET /api/v1/mocks?since=<generation>
DELETE /api/v1/mocks
DELETE /api/v1/mocks/<id>
GET /api/v1/mocks/ack
GET /api/v1/proxy
POST /api/v1/proxy/reset
POST /api/v1/proxy/launch
POST /api/v1/proxy/protobuf/refresh
GET /api/v1/network/streams
POST /api/v1/network/streams/<session>/inject
POST /api/v1/network/streams/<session>/end
POST /api/v1/network/streams/<session>/reset
POST /api/v1/network/streams/<session>/send
POST /api/v1/network/streams/<session>/close
POST /api/v1/network/streams/<session>/drop
POST /api/v1/network/streams/<session>/centrifugo/publish
POST /api/v1/network/streams/<session>/centrifugo/disconnect
GET /api/v1/activity?since=<revision>&limit=200
POST /api/v1/activity
GET /api/v1/tests/definitions
POST /api/v1/tests/run
GET /api/v1/tests/run
POST /api/v1/tests/run/stop
GET /api/v1/tests
POST /api/v1/tests/start
POST /api/v1/tests/entries
POST /api/v1/tests/stop
DELETE /api/v1/tests/<session-id>
GET /api/v1/tests/<session-id>/video
GET /api/v1/tests/<session-id>/evidence/<file>
GET /api/v1/screenshot?maxDim=800&display=<screen>&bezel=1&masked=1
GET /api/v1/recording
POST /api/v1/recording
POST /api/v1/recording/stop
GET /api/v1/recording/<id>/video
GET /api/v1/performance?after=<seq>
POST /api/v1/performance/marks
DELETE /api/v1/performance/marks/<id>
POST /api/v1/performance/sampling
POST /api/v1/performance/recording
POST /api/v1/performance/recording/stop
GET /api/v1/performance/recordings
GET /api/v1/performance/recordings/<id>
DELETE /api/v1/performance/recordings/<id>
DELETE /api/v1/performance
GET /api/v1/processes
POST /api/v1/processes/<pid>/kill
POST /api/v1/processes/kill-orphans
GET /api/v1/network/qr.png
GET /simtool-ca.cer
```

The API answers the viewer's own page and clients that are not browsers —
`simtool mcp`, `curl`, the app-side loggers posting from the simulator. A page on any
other origin is refused with 403 on every route: it reads no answer (there are
no CORS headers), cannot tap, mock or delete through a plain form-style POST,
cannot open the input socket, and cannot frame the viewer — a link elsewhere
opens it in a tab, nothing more. A `Host` other than an IP address, localhost
or `server.host` is refused too, so a DNS-rebinding page whose name resolves to
127.0.0.1 is not this server either. The viewer runs under a Content Security
Policy that allows only its own files from `/assets/`; nothing under `web/` may
be inline script or `<style>`.

A server on a physical iPhone or iPad ([physical devices](physical-devices.md))
says so in `/config` — `"physical": true` and the device's `model`. It does not
stream the device's screen: `/stream.avcc` answers `409` with `{"error": "…",
"picture": false}`, and `GET /api/v1/screenshot` takes one picture. It answers
`501` with `{"error": "… works on a simulator only: <device> is a physical
device. …"}` to what only a simulator does: `POST /api/v1/input/paste-image`,
`/api/v1/photos`, `GET`/`POST /api/v1/device`, `GET`/`POST /api/v1/device/slim`, `GET /api/v1/app`, `POST
/api/v1/app/reveal`, `POST`/`DELETE /api/v1/camera`, `POST
/api/v1/camera/webcam`, `/logs/capture`, `/tests/start`, `/tests/run`,
`/recording`, and `POST`/`DELETE /api/v1/network/condition`. `POST
/api/v1/app/install` and `/app/launch` go through `devicectl` (a build signed
for the device); a launch on the device carries the loggers' variables with
the server's network address and `SIMTOOL_PROXY_URL` when the server is open
to the network, and `OS_ACTIVITY_DT_MODE`, so its console — OSLog mirrored
onto it — goes to the Logs (`GET /api/v1/logs/capture`). `POST /api/v1/input`
takes taps, long presses, swipes, drags, scrolls, flings, `type`, `rotate`,
`launch`, `relaunch`, `terminate` (of the app this server launched) and the
`home`, `lock` and `siri` buttons; `shake`, `pose`, `paste`, the keyboard
switches and `app-switcher` answer `400` with the same sentence. Opened to the
network, such a server's door also answers `CONNECT host:port` — an HTTP proxy
for the app it launched, with `Proxy-Authorization: Basic` carrying the token
from `SIMTOOL_PROXY_URL` (`407` without it, `403` for this Mac's loopback,
`502` when the Mac cannot reach the host, `504` when none of its addresses
answers in time; any other server answers `405`). The input socket replays a finger once it lifts; the stream,
the accessibility tree and `GET /api/v1/screenshot` (without a bezel) work as
on a simulator.

`/api/v1/status` names the device and its screen, the stream's metrics, whether
the simulator is on (`power`) and `mac`: the Mac the server runs on, its local
host name without `.local` (`my-mac`), left out when the Mac has none.
`installFrom` lists where a build may be installed from over the network
(`serve --install-from`), left out when only the Mac itself installs builds
from a URL.

A server started with `serve --allow-origin <origin>` (repeatable) lets pages
on those origins frame the viewer and, from their own origin, `GET
/api/v1/status` and `POST /api/v1/device/wake` — answered with
`Access-Control-Allow-Origin: <origin>` and `Vary: Origin`; nothing else. The
page then carries `frame-ancestors <origins>` instead of `'none'` and no
`X-Frame-Options`. Started with `serve --install-from <prefix>` too, those
pages may also install a build from under one of the prefixes — `POST
/api/v1/app/install` with JSON, as below — and follow it with `GET
/api/v1/app/install`; an upload in the body stays the viewer's. A preflight
(`OPTIONS` with `Access-Control-Request-Method`) for any of these routes is
answered `204` with `Access-Control-Allow-Methods` (the methods of that route),
`Access-Control-Allow-Headers: Content-Type`, `Access-Control-Max-Age: 600`
and, when the browser asks with `Access-Control-Request-Private-Network: true`,
`Access-Control-Allow-Private-Network: true`.

Every address the viewer uses — its files, the API, the stream, the input
socket — is relative to the page, so a reverse proxy may serve it under a path
of its own (`https://site/sim/` in front of the server's `/`; the page has to be
opened with the trailing slash). Such a proxy is a client that is not a
browser: it sends the server's own `Host` and none of the browser's page
headers (`Origin`, `Sec-Fetch-*`), and so it — not this server — decides which
pages may reach the device. It also has to pass the socket's upgrade and to
stream `/stream.avcc` and `/api/v1/events` without buffering them.

A server open to the network (`serve --network`, see
[The viewer on other devices](usage.md#the-viewer-on-other-devices)) answers
the same routes on the same port in two ways: from this Mac's loopback, plain
HTTP as above; from any address, HTTPS — the network door, with no password
of its own (the network decides who reaches it). Behind that door the pages'
origin is `https://`, the socket `wss://`, and the Mac's Bonjour name and its
certificate's names count as this server's hosts. Plain HTTP from the
network gets a page pointing to HTTPS, SimTool's certificate at
`/simtool-ca.cer`, and `403` for everything else. `/config` carries `network`
— the HTTPS addresses, the certificate's path and SHA-256 fingerprint — and
`/api/v1/network/qr.png` is the first address as a QR code.

Behind the door the routes that act on the Mac rather than the simulator
answer `403`: `processes/<pid>/kill` and `processes/kill-orphans` (stopping
SimTool's processes — the list is read), `camera/webcam`, `app/reveal` and
`app/install` with a URL (an upload in the body stays open) — unless the
server names where builds may come from (`serve --install-from`), and then
only a build from there (see below). The door keeps a browser's connection across requests
(idle for 15 s, it is closed) and refuses, before the server reads it, a
request body over 512 MB (`413`), one sent without a length (`411`) and a head
over 64 KB (`431`).

`processes` lists every SimTool process on the Mac, as the `ps` tool
does, and adds what the Mac spends: `usage` on each process (`memory`, its
physical footprint in bytes; `cpu`, in cores — 1 is one core busy — since the
previous request, `null` without one) and `machine` — its `name`, `cores`,
`cpu` (the share of all cores busy, 0–1), `load`, `memory`, `memoryUsed`,
`swapUsed`, `pressure` (`normal`, `warning`, `critical`), `simulators` (each
booted one: `udid`, `name`, `runtime`, `pid` of its `launchd_sim`, `bootedAt`,
`processes`, `usage`) and `simulatorServices` (CoreSimulator's processes on the
Mac, shared by all the simulators: `processes`, `usage`). CPU is a rate: the
first request in ten seconds reads twice, 0.25 s apart, and one right after
another waits until 0.25 s have passed since it. The Mac's `cpu` is measured
over a second or more once a client polls — the kernel moves its counters in
batches — and is `null` while they have not moved.
`processes/<pid>/kill` stops one as the `kill` tool does — 403 for a
PID that is not SimTool's, and 409 for the server's own PID unless the body is
`{"confirm": true}`, when it answers first and then stops. That is how a server
is stopped over HTTP — from the Mac itself or through an SSH tunnel, since the
network door refuses it: `POST /api/v1/processes/<its pid>/kill` with
`{"confirm": true}`, its pid being in the `processes` list.

`performance` is a physical device's work, a sample a second, read through
SimTool's AXe (`axe device-metrics`) from the device's Instruments hub — once
sampling is started (`performance/sampling`, below) and until it is paused, or
while a recording runs; asking reads nothing. It answers `supported` (false for a simulator, with
the reason in `message`), `state` (`idle`, `starting`, `running`, `retrying`
after the device locked or dropped off — it is read again shortly — or
`unavailable`), `device` (`name`, `transport`: `wired` or `localNetwork`), `app`
(`bundleId`, `pid` — the app launched on the device, or the served one),
`sources`, `intervalSeconds`, `capacity` (the samples kept: 30 minutes), `seq`
(the newest sample's number), `samples` after `after` (all kept without it) and
`marks`. A sample has `seq`, `time` (Unix seconds) and what reported in time:
`cpu` (`load`, percent of one core summed over the device's `cores`), `gpu`
(`device`, `renderer`, `tiler`, percent), `fps` (frames Core Animation put on the
screen), `processes` (the busiest others: `pid`, `name`, `cpu`, `memory` in
bytes, `power` — the device's power score) and `app` (the same, with `energy`:
Xcode's energy impact `total`, `cpu`, `gpu`, `display`, `networking`,
`location`, `overhead` in the device's relative units, and `thermalState`).
`performance/marks` sets a mark — `{"label": "…", "time": <Unix seconds>}`, now
without a `time` — answered as `{"mark": {"id", "time", "label"}}`, and
`DELETE /api/v1/performance/marks/<id>` takes one away (404 for an unknown id);
every answer of `performance` lists them all. `performance/sampling` with `{"on":
true}` starts reading the device, watched or not, until `{"on": false}` or the
server stops — a server starts with it paused; it answers `{"on"}`, and every
answer of `performance` carries `sampling`. `performance/recording` starts a
recording — `{"name": "…"}`, or none for *Recording N* — and answers `{"recording":
{"id", "name", "startedAt"}}`, which every answer of `performance` carries while
it runs (409 when one runs already, or for a simulator); the server reads the
device until `performance/recording/stop`, watched or not, which keeps it in the
project's `.simtool/performance/<id>.json` and answers it. `performance/recordings`
lists the project's recordings, newest first, on any server — each `id`, `name`,
`startedAt`, `endedAt`, `device` (`name`, `model`, `osVersion`, `transport`),
`app`, `intervalSeconds`, `summary`, `segments`
(one from the start and one from each mark: `label`, `start`, `end`, `summary`)
and `marks`; `performance/recordings/<id>` is one with its `samples`, and DELETE
removes it (404 for an unknown id). A `summary` has `seconds`, `samples` and, for
what was read, `fps`, `gpu` (percent), `cpu` and `appCPU` (percent of all the
device's cores), `appEnergy` and `appMemoryMB` — each `count`, `avg`, `min`, `p5`,
`p50`, `p95`, `max`; `DELETE /api/v1/performance` forgets the
samples and marks (the numbering goes on).

`tests/definitions` lists the YAML tests under the project's `.simtool/tests`,
as the Tests tab shows them: `tests`, each `file`, `name`, `description`,
`kind`, `reference`, `stepCount`, `steps`, `criteria` and, for one that does
not parse, `parseError`. `POST tests/run` (`{"file": "login.yml"}`, a file name
in that folder rather than a path; `"video": false` records no screen video)
runs one on this server on the app the simulator has, installing nothing ([tests](tests.md)),
and answers `409` with the reason when it cannot start — a run already going,
this server's or a `test_run` recording here, or a test that is not there.
`GET tests/run` is the run in progress or the last one: `active`, `file`,
`name`, `sessionId`, `completedSteps`, `totalSteps`, `status` (`running`,
`passed`, `failed`, `stopped`), `verdict`, `error` and `stoppable` — false for
a run this server did not start, which `tests/run/stop` cannot end.
`GET tests` lists the recorded sessions (`sessions`); `DELETE
tests/<session-id>` removes one, `tests/<session-id>/video` serves its mp4
(byte ranges included) and `tests/<session-id>/evidence/<file>` its evidence —
only the files its session lists (`network.jsonl`, `logs.jsonl`,
`state.jsonl`, failure screenshots…). Step times in a session carry
milliseconds. `tests/start`, `tests/entries` and `tests/stop` drive a session
by hand — what `test_run` sends to the server it records on; one session is
active at a time.

`activity` is what was done to the device and by whom — `agent` (`simtool mcp`'s tools, the
HTTP API), `test` (a YAML run) or `viewer` (a person at a SimTool page, shown
as **User**): every input with the path its finger took in screen points, mocks
armed and removed, test runs and their steps — and what a person does by hand
over the input stream below: each gesture once its finger lifts (`tap`,
`long-press`, `swipe`, `drag`, `pinch`) and a burst of typing as one `type`
entry that grows while the keys keep coming. Each entry carries a `revision` that moves whenever
it changes (a tap opens, learns where it lands, finishes), so `since` the last
`revision` returns what changed, once per change — the same entries the event
stream's `activity` topic pushes; `run` is the test run driving
the device, while one is. The `input_*` tools, `app_launch` and `deeplink_open` act on the
simulator in the process of `simtool mcp` and report themselves to every live server
streaming that device with `POST /api/v1/activity` — `{"kind", "title",
"detail", "gesture"}` opens an entry, `{"id", "status"}` finishes it — best
effort, never failing the call. A request that sends `X-SimTool-Source:
viewer` is the viewer's own; one from the page of an `--allow-origin` site,
which cannot send that header, is a person on that site — `viewer`, with the
site's origin as `via` — never an agent driving the device. An input that
names a `target` (a test step's element) is called by it in the feed, never
aimed by it.

`POST network/events` takes the batches an app's network logger sends and reads
them event by event: an event the server cannot read — from a newer logger —
is skipped and counted as `rejectedCount`, and the rest are kept. The server
keeps the newest 1,000 calls and, apart from them, the newest 3,000 stream
events. `GET network/events` returns both in the order they happened;
`protocol=` takes any protocol name, `session=` keeps one stream session.

`POST state/events` takes the batches an app's state logger sends ([model
state inspector](state-inspector.md)) and answers `acceptedCount`. The server
keeps the newest 200 events of each model, for the 50 models updated most
recently. `GET state/events` returns them oldest first after `since`, at most
`limit` (500 by default), with `nextCursor` to pass back as `since`; with
`limit=0` and no `since` it answers only the cursor from which new events are
read.

`launches` are the app's process lives the server has seen — a new one
whenever the pid in its log or in its loggers' batches changes: `launches`,
each `launchId` (stable for the server's life, even when a pid comes back),
`pid`, `app`, `startedAt` and, once a later launch supersedes it, `endedAt`.
Log lines, network events and state events carry the `launchId` they belong
to. `DELETE logs/launches/<launch id>` and `DELETE network/launches/<launch id>`
forget one launch's log lines or network events — the viewer's clear of one
launch — answered with `{"ok": true, "removed": <count>}`, and the event
stream's `logs` or `network` topic sends `removedLaunch`.

`mocks` are the rules an app's network logger answers from instead of the
backend ([the network logger](network-logger.md)). `POST mocks` adds one:

```json
{"match": {"method": "/example.v1.FooService/GetBar", "skip": 0, "times": 1},
 "response": {"kind": "success", "bodyJSON": "{\"bar\": {\"id\": \"1\"}}"},
 "delayMs": 0}
```

`method` is a gRPC full method or an HTTP path, `*` matching any run of
characters; `headerMatch` (every pair equal) and `bodyMatch` (a subset of the
request's JSON) narrow it, `skip` passes over the first matches and `times`
caps how often it fires (unlimited without it). A response of `kind` `error`
takes `grpcStatus` (`unavailable`, `deadlineExceeded`, …) and `message`;
`trailers` go with either. It answers the rule's `id` and the rules' new
`generation`. `GET mocks` lists `generation` and `rules`; the app's poller
passes the generation it has as `since` (and its release as `loggerVersion`)
and gets `unchanged: true` and no rules while nothing changed. `DELETE
mocks/<id>` removes one and `DELETE mocks` all of them, each answered with
`{"ok": true, "removed": <count>}`. Arming and removing a rule are activity
entries; the `mock_*` tools go through these routes.

`mocks/ack` reports the server's mock-rule generation and the newest one an app
has confirmed applying (learned from its poll). A run that declares `mocks:`
waits for the two to meet before its first step — otherwise the app can still be
answering from the real backend while the test believes it is mocked. Its
`logger` is the release the app's network logger reported with its last poll or
event batch (`version`, null for a logger before 1.0), and a `warning` when that
release is not the server's.

`/stream.avcc` is the screen as H.264 in envelopes — a 4-byte big-endian
length, a tag, the payload: 1 the decoder's configuration (avcC), 2 a
keyframe, 3 a delta frame. A still screen is refreshed five times a second;
each refresh comes after an empty envelope tagged 5, so a reader can tell the
frames that change the screen from the ones that repeat it (one that does not
know the tag skips it). Every viewer has a queue of its own: one that reads
slower than the screen changes skips frames up to the next keyframe — which the
server sends as soon as it has caught up — instead of holding the others back,
and one that stops reading for 10 s is disconnected. `GET /api/v1/metrics`
counts those skips in `skippedForSlowClients`.

`/stream.avcc?sid=<id>` — 8 to 64 letters, digits and dashes the reader makes
up — is the reader's own stream, as the viewer opens it: an encoder of its own
at the server's stream settings (`serve --stream-fps`, `--stream-bitrate`,
`--stream-max-size`; 60 fps, 6 Mbit/s and 1280 px unless set — `/config` has
them in `stream.defaults`), or at the reader's own when it adds `fps` (1–60),
`kbps` and `px` (the picture's longest side), each optional and each brought
into range. The settings hold for the stream's life: neither the link nor what
the screen shows changes them. The reader says on its `/api/v1/input/stream`
socket how many bytes of that stream it has received, `{"t": "got", "s":
"<id>", "b": 123456}`, every few tens of milliseconds while bytes come (never
holding the last count back). With that the server sees what is really on its
way — a slow link's frames otherwise wait unseen in socket buffers, an SSH
tunnel's, a VPN's — and paces the frames, not the settings: it encodes the
screen as it is whenever the link has room for a frame (what the link carries
in its own delay, and a little more). A link that carries the stream gets
every frame the screen makes, up to the frame rate; a slower one gets fewer,
each of them fresh, never a backlog. What the link carries is learnt from the
link alone, while it is what holds frames back: it drops to what the link
delivered when frames waited on the way and the link delivered less than
allowed, and rises otherwise; a far viewer starts at a 2 Mbit/s window, and
every 8 s a stream the window holds back drains once so its next frame
measures the link's own delay. The socket answers the first count, and again
whenever the link turns full or clears, with `{"t": "pace", "s": "<id>",
"fps": 60, "kbps": 6000, "px": 1280, "held": false}` — the settings, and
whether frames were held back lately for a link slower than the stream. A
reader that stops saying what it got for 2 s gets a frame a second.
`pacedViewers` in the metrics lists each such stream: `fps`, `bitrate`,
`maxDimension` (its settings), `linkBitrate` (the most its link delivered
lately), `delayMs` (the quickest a frame went and the word came back),
`inFlightBytes`, `encodedFrames`, `skippedFrames` (screens not encoded because
the link still carried earlier frames), `sentBytes`; the other counts are the
shared stream's, which the `--stream-…` settings set too.

`/stream.avcc?view=3d` is a foldable's 3D preview in the screen stream's
envelopes, `theme` choosing the shell's finish, `bg` the backdrop's colour and
`aspect` the frame's shape (width per unit of height — the viewer's stage; the
long side is 1280 px), the device framed to fill it in every pose; before each frame whose map moved it sends an envelope tagged 4 with JSON
`{"pieces", "panel", "hinge", "width", "height"}` — per leaf of the lit panel
the frame corners it lands on and the part of the panel's framebuffer it shows.
It answers 503 with the reason when there is no 3D to show; `/config` says so
ahead in `view3d` (`available`, `reason`).

`screenshot` returns the full-resolution PNG by default; `maxDim` scales it so
the longest edge fits the given pixel size — agents reading the screen pay for
image pixels, and an 800px screenshot is still perfectly legible.
`bezel=1` draws the device around the screen (`simctl … --mask=black` for the
glass, the device type's DeviceKit chrome for the body and buttons). `masked=1`
is the screen alone through that glass: black corners, the Dynamic Island in its
place. Take it so while the screen is recorded: for a plain screenshot iOS hides
the island, and what the app has under it flashes on the recording.

`recording` records the screen the stream shows, one recording at a time:
`POST` (`{"bezel": true}` for the device around it) starts `simctl io
recordVideo`, `recording/stop` finalizes it and answers once it is saved —
`state` `ready` with `durationSeconds` and `byteCount`, or `failed` with the
`error` — and `recording/<id>/video` serves the mp4 (byte ranges included).
`GET` answers `{"current", "last"}`, which the event stream's `recording` topic
pushes whenever it changes. Only the newest video is kept, in a temporary
folder the server removes when it stops.

A device with more than one screen — the iPhone Duo, a cover panel and an inner
one that opens like a book — streams, screenshots and records the screen that is
lit, and follows it as the device folds. `/config` lists the screens under
`displays` (`id` as simctl names it — `primary`, `primary-1` —, `role` `cover` or
`inner`, the framebuffer `width`/`height`, the picture's `rotation` and its size
in `points`, `active`) and names the lit one in `activeDisplay`; the event
stream's `device` topic sends them again whenever they change. `screenshot`
takes `display=` (an `id`, a `role` or the screen number) for the screen that is
not lit — which reads black. The inner panel's framebuffer is portrait while it
shows a landscape picture: `rotation` 90, `points` 951 × 669.

The `logs/capture` routes drive a continuous capture (OSLog plus optional
stdout/`print`) into a bounded buffer that clients poll incrementally by cursor;
`GET /api/v1/logs` remains the one-shot bounded snapshot. `logs/simtool` is
SimTool's own log in the same shape (`source` `simtool`, `level` `Debug`,
`Info` or `Error`, the area in `subsystem`) — the server's newest 2,000 lines,
numbered apart from the app's.

`logs/mutes` are the lines the capture does not keep: the project config's
`logs.mute` (`source` `config`) and rules set on the running server (`source`
`server`), each with its `id` and `mutedCount`, the lines it kept out. `POST`
takes `{"subsystem", "category", "contains"}` — one of them at least —, answers
the rule (the same rule twice is the one already there) and lets go of the
held lines it covers; `DELETE` removes a server rule and refuses a config one,
which goes when the config drops it. The capture's poll and the stream's `logs`
topic carry `mutedCount`; the topic also sends `mutes` when they change, and a
viewer drops the lines they cover.

`/api/v1/events` pushes what the viewer's inspector shows as it changes — one
Server-Sent Events stream per page, with the topics `network`, `logs`,
`simtoolLogs` (SimTool's own lines, as `logs`), `state`,
`tests`, `launches`, `activity` (an entry of `/api/v1/activity` each time it
changes, with the log's `revision`), `device` (the device's screens, as
`/config` lists them) and `app` (`{"app": "<bundle id>"}`, the app the server
serves — `/config`'s `logApp` — when a build installed from a URL and launched
takes its place). It opens with a `snapshot` event holding all of them,
then sends each change once, with `id: <server instance>:<sequence>`. A client
that reconnects with `Last-Event-ID` (or `?lastEventId=`) gets the events it
missed; one whose id is too old, or from a previous run of the server, gets a
fresh snapshot instead. It is same-origin only: the stream sends no CORS headers.
The JSON routes above stay, and the viewer falls back to polling them while the
stream is down.

`POST /api/v1/presence` says a person is at the viewer: its page sends it, at
most twice a minute, while a pointer moves, presses or scrolls over it or a key
goes down, and only while the page is shown. It counts as use of the simulator
for the idle timeout ([usage](usage.md)), which the page's own streams and
polls do not; it answers `{"ok": true}`.

`POST /api/v1/input` takes an `action` — `tap`, `longPress`, `type`, `paste`,
`swipe`, `scroll`, `fling`, `drag`, `button`, `shake`, `terminate`, `launch`,
`software-keyboard`, `hardware-keyboard`, `pose`, `rotate` — plus that action's fields: `x`/`y` or
`id`/`label` for `tap` and `longPress` (`duration` for the press),
`startX`/`startY`/`endX`/`endY` with `velocity`, `duration`, `hold` (and `press`
for `drag`), `direction` with `distance` or `velocity` and an optional start
`x`/`y` for `scroll` and `fling`, `text` for `type` and `paste`, `enabled` for
`hardware-keyboard` (connect or disconnect it), `visible` for
`software-keyboard` (show or hide it and confirm it on screen; without it, a
toggle), `name` (`closed`, `book`, `open`) or `angle` (0–180) for `pose`,
`name` (`portrait`, `landscape-left`, `landscape-right`, `upside-down`, or
`left` / `right` for a quarter turn) for `rotate`.
Coordinates are screen points. Images go as the raw request body instead:
`POST /api/v1/input/paste-image` pastes one into the focused field, and
`POST /api/v1/photos` adds an image or a video to Photos. Both read the type from
`Content-Type` and an optional percent-encoded `X-SimTool-Filename` header.

`GET /api/v1/device/slim` says which of the simulator's background services are
turned off, and `POST /api/v1/device/slim` — `{"keep": [...]}`, `{"all": true}`,
`{"off": true}` or `{"status": true}`, as the `device_slim` tool and `serve
--slim`/`--slim-keep`/`--slim-all` take them — writes the list the simulator
holds from its next boot: a running simulator is not rebooted. It answers
`400` for a physical device. See [SimTool on a shared Mac](remote.md#a-slim-simulator).

`POST /api/v1/device` changes a setting of the device or acts on it, as one
activity entry, and answers with what the device reports afterwards in
`stdout`: `{"action": "appearance", "value": "light"|"dark"}`, `content-size`
(`value`: a size, `increment`, `decrement`), `increase-contrast` (`enabled`),
`debug` (`option`, `enabled`), `memory-warning`, `biometrics` (`value`:
`enroll`, `unenroll`, `match`, `nomatch`), `push` (`payload` with `aps`,
`bundleId` — the server's app by default), `status-bar` (`statusBar` with
`time`, `dataNetwork`, `wifiMode`, `wifiBars`, `cellularMode`, `cellularBars`,
`operatorName`, `batteryState`, `batteryLevel`; or `value: "clear"`) and
`location` (`location` with `waypoints` of `latitude`/`longitude` and, for a
route, `speed`, `interval` or `distance`; or `value: "clear"`). `GET
/api/v1/device` reads them all back — `appearance`, `contentSize`,
`increaseContrast`, `debug`, `biometrics` (`kind` face or touch, `enrolled`),
`statusBar` (the overrides in force), `location` (the one SimTool last set),
`accessibility` (`reduceMotion`, `reduceTransparency`, `buttonShapes`,
`voiceOver`, `colorFilter`, `liquidGlass`), `orientation` — and names in
`unavailable` whatever the device would not say, and why. More actions:
`accessibility` (`option`: `reduce-motion`, `reduce-transparency`,
`button-shapes`, `voiceover` with `enabled`, or `color-filter`, `liquid-glass`
with `value`), `permission` (`option`: a permission, `value`: `grant`, `deny`,
`reset`, `always` for location, `bundleId` — the server's app by default) and
`keychain` (`value`: `reset`, `add-cert`; `certificate`: the
file's bytes in base64). `GET /api/v1/app` is the app's card — `installed`,
`name`, `version`, `build`, `minimumOS`, `pid`, `bundlePath`, `dataContainer`,
`permissions` — for `bundleId` or the server's app; `POST /api/v1/app/reveal`
(`{"bundleId", "what": "bundle"|"data"}`) shows one in the Finder of the Mac the
server runs on; `POST /api/v1/app/install` installs the build in the body — an
`.ipa`, or a tar of an `.app` — and answers its `bundleId` and `name`.

With a JSON body it names a build at a URL instead, fetched by the Mac the
server runs on — a CI archive in a bucket never passes through whoever asked:

```json
{"url": "https://storage.example/builds/main/app-build.zip",
 "headers": {"Authorization": "Bearer …"},
 "app": "MyApp Debug.app", "clean": false,
 "launch": {"arguments": ["-Environment", "staging"], "environment": {}},
 "label": "main · 1a2b3c4 · who asked"}
```

`headers` go to that URL's origin alone — a redirect to another host gets none
of them, one from https to http is refused — and are never logged or answered
back.

Asked for on the Mac itself — its viewer, `simtool mcp`, `curl` on loopback — any
http(s) URL is fetched. Asked for from the network or by an `--allow-origin`
site's page, it is fetched only with `serve --install-from <prefix>` and only
from under one of the prefixes (`https://builds.example/simulator/`, repeatable;
`installFrom` in the status lists them): the same scheme, host and port, no
credentials in the URL, and a path inside the prefix's folder — at a segment
boundary (`/simulator/` does not cover `/simulator-old/`), with no `.` or `..`
segment, plain or percent-encoded, no encoded `/` or `\`, no `;` and no
encoded `%`. The query may be anything (a signed URL). Such a request may not
carry `headers`, and a redirect to anywhere the prefixes do not cover stops the
download. Anything else answers `403` with the reason, before anything is
fetched. A build installed this way is code the Mac runs in its simulator: name
only places that the people who may write to them should decide what runs
there. A build over 8 GB, or larger than the disk has room for (twice its size
and 2 GB more: the archive and the app from it), is not downloaded. An archive
naming a place outside itself (`..`, an absolute path), or whose app holds a
link out of the app, is refused. `app`
picks the bundle when the archive (zip or tar) holds several — a build and its
UI-test runner — wherever it is nested; only that bundle is unpacked. `clean`
removes the app and its data first; `launch` launches it once installed, and
remembers the launch as `app/launched` does. Launched, it becomes the server's
app, in place of `--app` or none: `/config`'s `logApp` and the event stream's
`app` name it, so the viewer attaches to it and its Logs capture it, routes
that name no app act on it, and the server arms its network and state loggers
to report here (`SIMTOOL_NETWORK_LOGGER`, `SIMTOOL_STATE_LOGGER` and
`SIMTOOL_SERVER_URL` — unless the server was started with `--no-network` /
`--no-state`) in every launch it makes of it: this one, `app/launch`, the
viewer's Relaunch and stdout capture, and when it comes back with the
simulator — as `serve --app` does for its app. The request only starts a job and
answers `202` with it (`409` with the running one: one install at a time);
`GET /api/v1/app/install` follows it — `{"state": "idle"}` before any — with
`state` (`downloading`, `unpacking`, `installing`, `launching`, `done`,
`failed`), `source` (the URL without its query), `app`, `label`,
`receivedBytes`, `totalBytes`, `cached`, `bundleId`, `name`, `version`,
`build`, `pid`, `error`, `startedAt` and `finishedAt`. The job starts the
simulator if it is off — the request is answered at once all the same, a
site's page's too — and counts as use while it runs, so the server does not
put the device to sleep under it. A build fetched before (the same URL without
its query, the same `app`) installs again without a download while its host
says it is the same — the same `ETag`, or the same `Last-Modified` where there
is none, asked with a one-byte range request; a host that says neither gets
downloaded again. Each server keeps its two newest in
`~/Library/Caches/SimTool/builds/<simulator>/`. The activity feed shows the job
as one `install` entry whose detail follows its progress.

`POST /api/v1/app/launch` (`{"bundleId", "profile", "arguments", "environment"}`)
launches an installed app — terminating it first if it runs — with the
server's loggers, camera and network conditions, and answers its `pid`; the app
comes back that way when the simulator does. `profile` names a launch profile
of the project config: its arguments and environment come first, `${VAR}`
filled from the server's environment — and `${SIMTOOL_PROXY_URL}` from the
server's own proxy, so a profile with `SIMTOOL_PROXY_URL: "${SIMTOOL_PROXY_URL}"`
asks for it and is refused by a server that has none (a physical device served
without `--network`, a simulator); a profile that does not exist, or a variable
nothing defines, is refused (400) before anything launches — then the
request's own, and its `deeplink` is opened once the app runs. Each launch is
kept in the project's `.simtool/launch-history/<device>.json` with who made it —
`agent` without `X-SimTool-Source: viewer`, `viewer` with it, `test` during a
test session: the profile by name and what the request added, never the
profile's own values. `app_launch` adds its launches there too, as the
agent's, whether a server runs or not.
`GET /api/v1/apps` lists the device's apps for the viewer's apps menu — a
simulator's user apps, a physical device's installed ones — as `apps`, launched
through SimTool most recently first, then those that run, then by name: each
`bundleId`, `name`, `version`, `running`, `lastLaunchedAt`, `agentLaunches`
(the agent's last ways of launching it, newest first, each once: `profile`,
`arguments`, `environment`, `launchedAt`) and `recent` (the same for everyone
else's — the viewer's, a test run's); with `servedApp` and the project's
`profiles`.
`POST /api/v1/app/launched` (`{"bundleId", "arguments", "environment", "pid"}`)
tells the server about a launch made outside it — `app_launch` and
test runs send it — so that, if the simulator goes off and on again, the server
launches the app the same way (see *A server with its simulator off* in
[usage](usage.md)).

`GET /api/v1/camera` is the simulator's camera: `source` (`none`, `image`,
`video`, `webcam`), `name` (the file's, or the Mac camera's), `apps` (each with
`bundleId`, `pid`, `capturing` — whether a capture session of it runs now) and `macCameras` (`id`,
`name`). `POST /api/v1/camera` takes an image or a video as the raw body, typed
by `Content-Type` or `X-SimTool-Filename`; `POST /api/v1/camera/webcam`
(`{"camera": id or a part of the name}`, optional) captures the Mac's camera
until another source or `DELETE /api/v1/camera`, which turns it off. Each
answers the new state.

`GET /api/v1/network/condition` is the network the apps SimTool launches on
this simulator are held to: `condition` (null when off; else `profile`,
`title`, `downKbps`, `upKbps`, `downDelayMs`, `upDelayMs`, `downLoss`,
`upLoss` in percent, and `summary`), `apps` (`bundleId`, `pid`, `connections`
relayed) and `presets`. `POST /api/v1/network/condition` takes a preset
(`{"profile": "3g"}` — `3g`, `dsl`, `edge`, `lte`, `very-bad`, `wifi`,
`loss-100`, `off`), its numbers overridden by any given, or a custom link
(`{"downKbps", "upKbps", "delayMs" or "downDelayMs"/"upDelayMs", "loss" or
"downLoss"/"upLoss"}`); `"relaunch": true` launches the server's app again — as
it was last launched — when it does not have the conditions yet.
`DELETE /api/v1/network/condition` turns them off. Each change is an activity
(`network-condition`) and answers the new state.

`/api/v1/input/stream` is the viewer's live finger and keyboard: a WebSocket
taking one JSON frame per touch event, `{"t": "down"|"move"|"up", "x": 0.5,
"y": 0.7}` with coordinates as fractions of the screen, plus `x2`/`y2` for a
second finger and, on a foldable, `"d"` — the screen shown (`primary-1`) — and
one per key, `{"t": "keydown"|"keyup", "code": "KeyA"}` with
the browser's `KeyboardEvent.code` — a keydown may add `"k": "a"`, the
character the viewer's keyboard typed, which only the activity feed reads (the
device's own layout decides what lands). Moves are coalesced, downs, ups and
keys never dropped, and when the socket closes a finger still down is lifted
where it was and held keys are released. Input frames are not answered; two
messages come back: `{"t": "pong", "id": 7}` for `{"t": "ping", "id": 7}` — a
viewer times its round trip with it — and `{"t": "busy"}` for a gesture that
did not reach the device because another viewer's finger was down (one finger
at a time across every open viewer; a finger silent for 5 s lets go). The
socket also carries a reader's own stream's `got` and `pace`
(`/stream.avcc?sid=` above).

`SimToolClient` exposes these routes as typed async Swift calls.

## SimTool's proxy

`GET /api/v1/proxy` answers what the server's proxy does ([SimTool's
proxy](proxy.md)): `active`, `intercepting` (proxy mode: it decrypts the
project's hosts), its loopback `port`, the `intercept` list, the interception
`authority` (`certificate` path, `fingerprint`, name `constraints`), every
`hosts` entry it saw with its `mode` (`mitm`, `blind`, `degraded` with a
`reason` and `since`) and `connections`, the last `launches` it was given
(`bundleId`, `pid`, `connections`), and `warnings` — an app that never went
through it since its launch, a host it gave up decrypting. The `network`
topic of `GET /api/v1/events` carries the same as `proxy` when it changes.

`POST /api/v1/proxy/reset` with `{"host": "api.example.com"}` puts a host the
proxy gave up on back on decryption; without `host`, every one. It answers the
hosts reset.

`POST /api/v1/proxy/launch` with `{"bundleId": "…", "udid": "…"}` answers the
variables a launch of that app made outside the server (a test run, a script)
adds in proxy mode — `{"intercepting": true, "environment": {"SIMTOOL_PROXY_URL": …,
"SIMTOOL_NETWORK_LOGGER": "0"}}` — after giving the server's simulator the
interception authority; `intercepting: false` and no variables otherwise, with
a `reason` when proxy mode is on but this launch cannot go through it (a
`udid` of another device, a simulator that could not take the authority).
Without `udid` the launch is taken to be on the server's simulator.
Telling the server of the launch afterwards (`POST /api/v1/app/launched`, with
those variables and the pid) lets it attribute the app's calls to its launch.

`POST /api/v1/proxy/protobuf/refresh` builds the project's protobuf schemas
again with `network.protobuf.generate`, whatever the cache key says, and
answers their state: `{state, key, reason, messages, methods, warnings}` —
`ready`, `stale` (an earlier set in use, the last build failed), `building`,
`failed` (none: messages show as numbered fields). `GET /api/v1/proxy` carries
the same as `schemas`.

In proxy mode `POST /api/v1/mocks` checks a rule as it arrives: a gRPC rule
with a JSON `body` (or `matchBody`) needs the schemas, and the body is written
into the response type of every method its `method` glob matches — 400 with
the method and the path to the bad field when it does not fit. The answer
carries `warnings` (a `host` the proxy does not decrypt). `GET /api/v1/mocks`
carries `hits`, how many times each rule answered; an app's own poller (a
request with `since` or `loggerVersion`) is not given the rules only the proxy
can give (`passthrough`, `reset`, `bodyBase64`, an HTTP status or headers, a
request rewrite). The rule model's proxy-only fields: `match.host`,
`match.protocol`, `match.httpMethod`, `response.bodyBase64`,
`response.httpStatus`, `response.headers`, `response.passthrough`,
`response.reset`, `response.requestHeaders` (an object of name: value) and
`response.removeRequestHeaders` (a list of names) — with `passthrough`, the
headers (gRPC: metadata) set or dropped before the request goes to the
backend ([SimTool's proxy](proxy.md#changing-the-request-on-its-way-to-the-backend)).
A rewrite is checked in any mode: a pseudo-header, `host`, a framing or
connection header, an empty name, or a rewrite without `passthrough` or beside
an answer of the rule's own is 400 with the path to the bad field
(`requestHeaders.:authority: …`).

A picture a call carried — told by its bytes, whatever its `Content-Type`:
PNG, JPEG, GIF, WebP, AVIF, HEIC, BMP, ICO or SVG — is kept whole beside the
log, which holds only its start; `rawMetadata.images` names the sides it was
kept for. `GET /api/v1/network/events/<id>/image?side=response` (or
`request`) answers it as itself, while it is among the pictures of the latest
calls (64 MB of them), else `404`. `GET /api/v1/network/image?url=<link>`
fetches the picture an http or https link points to from the Mac — at most
10 MB, without the Mac's cookies, and only when the bytes are a picture
(`415` otherwise, `502` when the link answers an error); it is open on the Mac
itself only, never over the network. Both answer as an attachment that runs
nothing, so a picture opened on its own is never a page.

`GET /api/v1/network/media?url=<link>` plays the sound or video an http or
https link points to through the Mac: the request's `Range` goes to the link
and its bytes come back as they arrive, with the link's status (`200`, `206`),
length and `Content-Range`, so a player seeks. The answer's type is the link's
own when it says `audio/*` or `video/*`; when the link says nothing in
particular (`application/octet-stream`, `binary/octet-stream`, none), it is
`type` — what the viewer read in the call's bytes — when that is sound or video,
else the link's extension (mp4, m4v, mov, webm, mp3, m4a, aac, wav, ogg, oga,
opus, flac). Anything else is `415`, as is a link that says it is a page,
JSON or a picture; `502` when the link answers an error, `504` when it does not
answer in 20 s. No cookies; open on the Mac itself only, never over the
network; an attachment that runs nothing, like a picture.

`GET /api/v1/network/streams` lists the gRPC streams open through the proxy:
`session` (the `stream.sessionId` of their events), `path`, `host`,
`mockRuleId` when a rule answers it, `since`. On one of them:

- `POST …/streams/<session>/inject` with `{"message": {…}}` (or the JSON as a
  string) or `{"bodyBase64": "…"}` puts a message into the app's side, between
  the backend's messages;
- `POST …/end` with `{"status": "unavailable", "message": "…", "trailers":
  {…}}` ends the app's side with that status and cancels the backend's;
- `POST …/reset` cuts the stream off.

A session that has ended answers an error saying so. A rule's `stream` steps:
`[{message | bodyBase64, delayMs, end: {grpcStatus, message, trailers}, hold}]`.

A WebSocket session (`kind: websocket`, with its `subprotocol`) takes instead:

- `POST …/send` with `{"direction": "in"|"out", "text": "…"}` or
  `"bodyBase64"` — a message to the app (`in`) or to the backend (`out`);
- `POST …/close` (or `…/centrifugo/disconnect`) with `{"code": 3005,
  "reason": "…"}` — a close frame to the app, the backend's side closed;
- `POST …/drop` — both connections dropped without a close frame;
- `POST …/centrifugo/publish` with `{"channel": "…", "data": {…} | "text",
  "tags": {…}}` — a publication into a Centrifugo channel, to the app, without
  an offset.
