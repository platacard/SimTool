# Changelog

What changes between releases, newest first. A release copies its section into
the GitHub Release notes ([release distribution](docs/release-distribution.md)).

## Unreleased

- **Breaking:** SimTool needs macOS 15 (was 14). The logger packages an app links
  are not affected: they support what they supported.
- The YAML of configs and tests is read with Yams 6.4 (was 5.4).
- `simtool mcp` serves its skill, `simtool-test`, over MCP: an agent that takes
  skills from MCP servers has it without installing a file — Claude Code as
  `simtool:simtool-test` (version 2.1.332 and later, interactive sessions; on
  Team and Enterprise plans off until January 21, 2027, unless an administrator
  allows it). Any client can read it as the resource
  `skill://simtool-test/SKILL.md`. `project_init` with `skill` still writes the
  file, for agents that need one, and says when it is not needed; an installed
  file is never deleted ([the skill](docs/mcp.md#the-skill)).
- `simtool mcp` also speaks MCP 2026-07-28, the version without a handshake,
  which Claude Code asks for skills in. For clients that open with `initialize`
  the tools and their answers are unchanged; `initialize` itself now also
  declares `resources` and the skills extension.
- `simtool mcp` is built on the official MCP Swift SDK 1.0 instead of a server of
  its own. For a client that shows as: version 2025-11-25 is spoken too, and is
  what an unknown version is answered with (was 2025-06-18); a second
  `initialize` on one connection is an error; a batch is answered with one array;
  protocol errors are worded differently and carry `data`; and nothing is
  answered once standard input is closed — `initialize` used to be. Building
  SimTool from source needs Swift 6.2.3.
- The skill's frontmatter is valid YAML now; a strict parser refused the file.
- A test's own screenshots no longer show on its recording. iOS hides the
  Dynamic Island for a plain screenshot, so what the app has under it flashed on
  `video.mp4` for some 0.15 s: at the failed step, and after every step with
  `evidence: "full"`. The run now takes them through the device's glass (black
  corners, the island in its place). `GET /api/v1/screenshot` does the same with
  `masked=1`.

## 1.5.0

This release is breaking: SimTool no longer builds the app.

### Breaking: SimTool no longer builds the app

The app is built by your build system; SimTool installs the `.app` it makes,
launches it, streams it and runs tests on it
([installing and launching](docs/app-launch.md)).

- Where the app comes from: `appPath` on `app_launch` and `test_run` (`path`
  on `app_install`), else the new `appPath:` key of the project config — in
  `.simtool/config.yml` when the build lands in the same place for everyone,
  in `config.local.yml` when it is this machine's; relative to the project
  root. SimTool does not look for an app in DerivedData.
- No app — no path anywhere, nothing at the path, not an `.app`, a device
  build — fails `app_launch` before a simulator is booted, and `test_run` with
  an `infra` verdict before a server is started. The message says where SimTool
  looked (the path, and the call or the config file that named it), the apps
  that folder does hold, and what to do. `noInstall` launches, or tests, what the
  simulator already has.
- The app is installed only when the simulator does not have this very build:
  the installed bundle is compared with the `.app` file by file (size and
  modification time). Nothing is cached between calls.
- `build:` in `.simtool/config.yml` or `config.local.yml` is no longer read,
  and not an error: SimTool says once — in its log, `project_status` and
  `doctor` — which file still has it and to set `appPath:`. SimTool 1.4 and
  older require the block, so a shared config can keep it while someone runs
  them. The config format stays `version: 1`.
- Removed tools: `app_build`, `app_test` (XCTest schemes run in your build
  system) and `app_cache_prune`; a call to one says what to do instead.
  Removed parameters: `workspace`, `project`, `scheme`, `configuration`,
  `derivedDataPath`, `buildSetting`, `builder`, `buildTimeout` and `force` of
  `app_launch`; `noBuild` of `test_run` (now `noInstall`). `app_install`'s `path`
  is optional and defaults to the config's `appPath:` (a physical device still
  needs `path`: that default is a simulator build). `project_init` no longer
  detects a workspace and scheme; its starter config has `appPath:` to fill in.
- Gone with the build: the build cache and its checksum of the sources, the
  build logs and locks, building in Xcode over MCP. What an older SimTool left
  is not used and can be deleted by hand: `~/Library/Caches/SimTool/app-builds`
  (often gigabytes) and each project's `.simtool/build/`.

### The proxy: a `passthrough` rule changes the request's headers on the way

- A `passthrough` rule takes `requestHeaders` — headers (HTTP) or metadata
  (gRPC) to set or replace before the request goes to the backend, an object
  or `KEY=VALUE` entries — and `removeRequestHeaders`, names to drop. The
  backend gets the changed request and the app its real answer: what the
  backend serves another device model, locale or flag, with nothing to change
  in the app. `mock_set`, `POST /api/v1/mocks` and a test's `mocks:` (with
  `strict:`) take them.
- The rule matches the request as the app sent it; `delay`, `skip` and
  `times` work as for any rule. gRPC unary calls and streams (a stream takes
  the rule when it opens), HTTP over HTTP/2 and HTTP/1.1. Names compare
  case-insensitively and go lowercase on HTTP/2. Removing the rule restores
  the app's headers from the next request on.
- `network_events` shows the request as it went to the backend, with
  `rawMetadata.rewrittenHeaders` naming each change —
  `{"x-device-model": {"from": "iPhone Duo", "to": "iPhone 17 Pro"}}` — and
  `rewritten: true` in the brief list; secrets stay hidden in both.
- Refused as it is posted, with the path to the bad field: pseudo-headers
  (`:authority`, `:path`, …), `host`, `content-length`, `te`,
  `transfer-encoding`, the connection's own headers, an empty or malformed
  name, and a rewrite without `passthrough` or beside `body`, `error`,
  `bodyBase64`, `reset` or `stream`.
- Removing a `passthrough` rule no longer cuts the live gRPC streams it let
  through to the backend with `unavailable`: a stream is ended with its rule
  only when the rule answers it itself.
- A rule for `method: "*"` without a protocol is no longer warned about as one
  that never fires: the warning says it matches every gRPC call and no HTTP
  one.

### The proxy: hosts with IPv6 addresses work on a Mac whose VPN holds IPv6

- On a Mac where a VPN, or another network filter, holds IPv6 connections, the
  kernel calls the proxy's IPv6 connect done on a socket that never connects.
  The proxy took that for a connection to the backend, so a host with an IPv6
  address never answered the app: one it decrypts hung for 30 seconds with
  nothing in the log, one it tunnels closed at once and showed in the log as
  a `200` tunnel that received nothing. Now such an address counts as one that
  did not answer, and the host's IPv4 addresses are tried at once.

### The proxy: a connection it cannot set up is in the log, never a silent close

- A connection the proxy decrypts no longer waits on a backend that took the
  connection and never finishes TLS — its answers lost on the way: after 10
  seconds the app's connection is closed and the Network tab has the failed
  attempt, with the address the proxy reached
  (`TLS from host:443 at [2001:db8::1]:443 did not finish in 10 s…`). Until now
  the proxy closed such a connection after half a minute and logged nothing.
- A host none of whose addresses answers is a `504 Gateway Timeout` for the app
  (`502 Bad Gateway` when they refuse), and the attempt names every address
  tried and what each said, IPv6 and IPv4 — not the first one only.
- An app that gives up on a connection while the proxy is still reaching the
  backend leaves a failed attempt that says what the proxy was waiting for,
  and so does a connection not set up in 30 seconds.
- Every call, stream and tunnel through the proxy carries the backend's address
  the proxy reached (`rawMetadata.address`): whether it went over IPv6 or IPv4.
- The proxy tries every address a host has, IPv6 and IPv4 raced as Happy
  Eyeballs does, as it did before; tests now hold it to that with a first
  address that never answers.

## 1.4.2

### The camera: a scanner closes without a crash, and the device has a format

- An app that reads codes or frames from the simulator's camera no longer
  crashes when its scanner closes. The connection the camera hands an output was
  taken apart by AVFoundation's own teardown, which reads state the camera's
  objects never had (`EXC_BAD_ACCESS` in `-[AVCaptureConnection dealloc]` once
  the output was released). The camera's objects are now taken apart as the
  plain objects they are.
- The camera's device has a format: `activeFormat` and `formats` are 1920×1080
  at 30 frames a second in sRGB, with its frame rate range. Setting
  `activeColorSpace` — to one of `activeFormat.supportedColorSpaces` or any
  other — and the frame durations no longer throws. Frames still come in the
  picture's own size.
- An app already running keeps the camera it was launched with; SimTool's next
  launch of it brings the new one.

## 1.4.1

### The project config in two files: shared `config.yml`, personal `config.local.yml`

- `.simtool/config.yml` is the project's config and can be committed;
  `.simtool/config.local.yml` beside it is each person's own, never committed,
  and read over it. Mappings merge key by key, lists are replaced whole, `null`
  in the personal file removes a shared key; `build.workspace`/`build.project`
  are one choice, and `network.redact.keys`/`sensitiveOptions` add up. Either
  file may be missing: a single `config.yml` works as before.
- `--config <path>` reads the file's `.local` pair beside it too
  (`foo.yml` → `foo.local.yml`).
- `version:` names the config format (1; absent is 1). A newer format than this
  SimTool reads is a config error that says to update SimTool; the two files must
  not disagree.
- A new `.simtool/.gitignore` keeps everything but `config.yml` (and itself) out
  of git. An existing one is not rewritten — an older SimTool's `*` ignores
  `config.yml` too: replace it to commit the config.
- `project_init` writes both files, whichever is missing: the shared one with
  `version: 1`, the app and its build; the personal one with the simulator. In a
  project that commits `config.yml`, it writes only this checkout's
  `config.local.yml`.
- `project_status` and `doctor` say which files were read, their format, what
  the personal file overrides, removes or adds, and which of its lines repeat
  the shared file. Config errors name the file the value is in.
- A committed `.simtool/` no longer counts in the app's build fingerprint:
  editing the shared config or a YAML test does not rebuild the app.

**Moving a project to a shared `config.yml`.** Where everybody has a personal,
git-ignored `.simtool/config.yml`, the pull that brings a committed one replaces
it without a word. Before pulling it, rename yours:
`mv .simtool/config.yml .simtool/config.local.yml`. This SimTool also copies an
untracked `config.yml` into `config.local.yml` the first time it reads it in a
git work tree (only when there is no `config.local.yml`), and says so — but only
in a checkout where it runs before the pull. See [project
config](docs/project-config.md#moving-to-a-shared-configyml).

### Sound and video in the Network tab

- A body that is sound or video (MP4, QuickTime, WebM, MP3, M4A, AAC, WAV,
  Ogg, FLAC — told by its bytes), and a link in a body straight to such a file,
  get the eye a picture has: it plays in the same dialog, with its format,
  length and size. `GET /api/v1/network/media?url=` passes the player's ranges
  on to the link from the Mac, so a long video starts at once and seeks.
- What the log holds too little of — a picture, sound or video in a GET's
  response — is fetched again from the call's own link.
- A binary body shows two lines of its base64, not three.

### Log lines the capture does not keep

- **Don't capture** in a log line's menu — its category, its subsystem or the
  selected text: the server leaves such lines out as they come and lets go of
  the ones it holds, so a stream's every message no longer pushes the rest out
  of the buffer. Unlike **Hide**, which only filters the list.
- `logs.mute` in the project config keeps the same rules for good; it adds up
  across `config.yml` and `config.local.yml`, and an edit applies while the
  server runs. The Logs status line counts the lines left out, lists the rules,
  captures a rule's lines again and copies them as config.
- `GET`/`POST /api/v1/logs/mutes`, `DELETE /api/v1/logs/mutes/<id>`;
  `mutedCount` in the capture's poll, the `logs` topic and `logs_tail`.
