# Installing and launching apps

SimTool does not build apps. Your build system builds the app for the iOS
simulator; SimTool installs that `.app`, launches it, streams it and runs
tests on it. An agent launches it with the `app_launch` tool of
[`simtool mcp`](mcp.md):

```
app_launch {}                                          // the config's appPath
app_launch {"appPath": "DerivedData/Build/Products/Debug-iphonesimulator/MyApp.app"}
app_launch {"noInstall": true}                         // what the simulator already has
```

## Where the app comes from

`app_launch`, `app_install` and `test_run` install the same `.app`:

1. the call's `appPath` (`path` for `app_install`), absolute or relative to
   the project;
2. otherwise `appPath:` in the project config — in `.simtool/config.yml` when
   the path is the same for everyone, in `config.local.yml` when it is this
   machine's ([project config](project-config.md)). A relative path there is
   relative to the project root, the folder that holds `.simtool`.

```yaml
# .simtool/config.yml
bundleId: com.example.MyApp
appPath: DerivedData/Build/Products/Debug-iphonesimulator/MyApp.app
```

Point it at the `.app` your build writes for the iOS simulator: the products
folder of the configuration you build (`Debug-iphonesimulator`), the app's own
bundle — not a test runner (`…-Runner.app`) and not a device build
(`Debug-iphoneos`). If your build system writes its products somewhere of its
own, tell it where to put them (for xcodebuild, `-derivedDataPath`) or name
that folder in `config.local.yml`.

SimTool does not search DerivedData for an app. One DerivedData holds the
apps of several configurations, test runners and builds for devices, and
where products land depends on the build system and on Xcode's location
settings; a guessed bundle may be an old one, and a test run would judge it.
The path says which build is meant.

## No app

With nothing to install, `app_launch` fails before it boots a simulator, and
says where it looked and what to do:

- no `appPath` on the call and none in the config: build the app with your
  build system and set `appPath:` (or pass `appPath`); with `build:` still in
  the config, it says that block is no longer read;
- nothing at the path: the path, who named it (the call, or `appPath` in which
  file), and the `.app` bundles the folder does hold — often a configuration
  or a product name is all that is off;
- a path that is not an `.app` bundle, or an app built for a device.

`noInstall` skips all of it and launches the config's `bundleId` as the
simulator has it. `test_run` gives the same message as an `infra` verdict
before it starts a server; there `noInstall` runs the test on what the
simulator has ([tests](tests.md)). Without a project config and without
`appPath`, `test_run` installs nothing.

## Installing only a new build

The app is installed when the simulator does not have this very build. SimTool
compares the `.app` with the bundle the simulator has installed, file by file
(path, size and modification time). `simctl install` copies files with their
modification times, so an app installed from this `.app` matches it; a rebuild
rewrites files in the bundle and no longer does. Nothing is recorded between
calls: an app the simulator lost, or one installed from another build, is
installed again. A launch that still finds the app missing installs it once
more and retries.

`app_install` always installs: a `.app`, an `.ipa` or a tar of a `.app`, by
default the config's `appPath:`. That default is a simulator build, so a
physical device needs `path` — its own build ([physical devices](physical-devices.md)).

## Launch arguments and environment

Pass runtime flags to the launched app with `env` (a list of `KEY=VALUE`).
With the project's server running (`server_start`), `app_launch` arms the
app-side SimTool network and state loggers to report to it — the same
variables `serve --app` and `test_run` set (`SIMTOOL_NETWORK_LOGGER`,
`SIMTOOL_STATE_LOGGER`, `SIMTOOL_SERVER_URL`) — without being told; `server`
names another server, and `server: ""` launches without the loggers. The
config's `networkLogger:` / `stateLogger:` turn one off, and an `env` entry of
the same name wins:

```
server_start {}                                   // the answer's session.url is the server
app_launch {"device": "<udid-or-name>"}
network_events {}                                 // one line of facts a call
network_events {"method": "GetProfile", "brief": false}   // those calls, whole
network_events {"protocol": "websocket", "session": "<id>"}
```

Pass launch **arguments** (argv) to the app — as opposed to environment
variables — in `launchArguments`. They are forwarded verbatim after the bundle
id and reach the app through `CommandLine.arguments` (and the `NSArgumentDomain`
of `UserDefaults`), which is how most debug/test launch flags are wired:

```
app_launch {"device": "<udid-or-name>",
            "launchArguments": ["-DebugFlag", "1234", "-SomeDebugFlag", "YES"]}
```

`app_launch` always cold-launches with `--terminate-running-process`, so launch
arguments and `SIMCTL_CHILD_*` environment take effect even when the app is
already running.

## Unit and UI test schemes

XCTest and UI test schemes build the app, so they run in your build system,
not in SimTool. SimTool's own [YAML tests](tests.md) (`test_run`) run on the
built app.

## Upgrading from SimTool 1.4

SimTool 1.4 and older built the app from the config's `build:` block, with the
`app_build`, `app_test` and `app_cache_prune` tools. Since 1.5.0:

- `build:` is not read. A config that still has it loads, and SimTool says once
  — in its log, in `project_status` and in `doctor` — that the block is
  ignored. Keep it while someone on the team still runs 1.4 or older, which
  requires it; add `appPath:` next to it.
- `app_build`, `app_test` and `app_cache_prune` are gone; a call to one answers
  what to do instead. `app_launch` lost `workspace`, `project`, `scheme`,
  `configuration`, `derivedDataPath`, `buildSetting`, `builder`, `buildTimeout`
  and `force`, and `test_run` lost `noBuild` (`noInstall` takes its place).
- What older versions left on disk is no longer used and can be deleted by
  hand: `~/Library/Caches/SimTool/app-builds` (the DerivedData SimTool built
  into — often gigabytes) and each project's `.simtool/build/`.
