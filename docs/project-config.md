# Project config

For a checked-out project you can record the simulator, app, build selection, and
deeplinks once in `.simtool/config.yml` at the project root, and the tools of
[`simtool mcp`](mcp.md) then need no arguments: they build, launch and drive the
project's own app on its own simulator. SimTool discovers the config by searching
the working directory and walking up to parent directories. The `.simtool` folder
is automatically git-ignored via its own auto-created `.gitignore`. Pass
`--config <path>` to `simtool mcp` or `simtool serve` to point at a specific file;
its directory then plays the `.simtool` role, so relative paths in the config
resolve against that directory's parent.

The agent's `project_init` tool scaffolds a starter `.simtool/config.yml` in the
project root: it detects the `.xcworkspace`/`.xcodeproj` and scheme where it can,
defaults `simulator` to `booted`, creates the self-ignoring `.gitignore`, and
leaves `# TODO` fields (such as `bundleId`) for you to fill in — the answer's
notes say which. It never asks anything, and refuses to clobber an existing
config unless you pass `force`.

It also installs the bundled **agent skill**, `simtool-test` — a Markdown brief
that teaches a coding agent to write a verifying YAML test and drive it red to
green. Which tool does what needs no skill: the tools' descriptions and the
server's instructions say it, with this project's config filled in. What a
person would be asked is a parameter: `skill` chooses the tree (`local`,
`global` or `none`, the default) and `skillAgent` the layout (`claude`, `codex`
or `both`: `.claude/skills` or `.codex/skills`):

| `skill` | Destination | Applies to |
|---|---|---|
| `local` | `<project>/.claude/skills/` (or `.codex/skills/`) | this checkout (commit it to share with the team) |
| `global` | `~/.claude/skills/` (or `~/.codex/skills/`) | every project on this machine |
| `none` | — | nothing installed |

The default is `none`, so a call that does not ask never writes outside the
project, and `global` only ever happens when the call says so. Calling it again
leaves an installed skill alone once you have edited it; `force` replaces it
with the bundled version. A `simtool` skill an older SimTool installed —
written for its command line, or for the MCP tools before their descriptions
carried what it said — is not removed or updated by `project_init`: delete its
folder (`.claude/skills/simtool/`, `.codex/skills/simtool/`).

```
project_init {"skill": "local"}                                // config + the skill for this project
project_init {"skill": "global", "skillAgent": "both"}         // …the skill for both agents, everywhere
project_init {"skill": "local", "force": true}                 // refresh config and skill from the bundled versions
```

```yaml
# .simtool/config.yml
simulator: "iPhone 16 Pro"          # UDID, name, or `booted` for the first booted simulator
bundleId: com.example.MyApp
build:
  workspace: MyApp.xcworkspace      # or `project: MyApp.xcodeproj`
  scheme: MyApp
  configuration: Debug              # optional, defaults to Debug
  # derivedDataPath: ./DerivedData  # optional
  # settings:                       # optional xcodebuild build settings for every build
  #   MACOSX_DEPLOYMENT_TARGET: "15.0"
  # builder: xcode-mcp              # optional: build in Xcode over MCP, not xcodebuild
  # timeout: 90m                    # optional: stop a build running longer (default: no limit)
server:                             # optional viewer settings
  host: 127.0.0.1                   # 127.0.0.1 keeps it on this Mac; any other address opens it to the network on every interface, as network: true
  port: 3200
  # network: true                   # open to the local network over HTTPS for other devices (docs/usage.md)
  # tls:                            # optional: your own certificate for the network instead of SimTool's local one
  #   certificate: certs/simtool.pem  # PEM, the chain after it; paths relative to the project
  #   key: certs/simtool-key.pem
# idleTimeout: 30m                  # optional: shut the simulator down after this long unused (default 15m; off)
# network:                          # optional: SimTool's proxy decrypts and logs these hosts (docs/proxy.md)
#   intercept: [api.example.com, "*.example.net"]
#   protobuf:                       # the project's schemas, to read and mock gRPC bodies
#     generate: "buf build --as-file-descriptor-set -o {output}"   # writes a FileDescriptorSet
#     cacheKey: "git rev-parse HEAD"  # same output, same set: no rebuild
#     descriptorSets: [build/contract.binpb]                          # or ready-made sets
#   redact:
#     keys: [x-session]             # more header/body keys to hide
#     bodies: true                  # hide secret-looking members of bodies too
#     sensitiveOptions: [pkg.sensitive.field]  # option marks on fields, messages, methods
#     requireSchema: false          # true: no gRPC bodies at all without schemas
#   previewBytes: 16384             # how much of a rendered body a call keeps
#   websocket:                      # sockets read with a protocol's decoder (Centrifugo's protobuf one is found by itself)
#     - { path: "*/connection/websocket", decoder: centrifugo }
deeplinks:
  - name: Details
    url: myapp://items/42
  - name: Settings
    url: myapp://settings?section=general
profiles:                           # optional named launch recipes for tests
  staging-account1:
    arguments: [-Environment, staging, -AutoLogin, "${ACCOUNT1}"]
    env: { SOME_FLAG: "1" }         # exported to the app as SIMCTL_CHILD_*
    # deeplink: myapp://home        # opened once the app is running
```

A test refers to a profile by name (`launch: { profile: staging-account1 }`), so
the app-specific arguments — environment switches, the shape of the login
arguments — stay in the project config and out of every test file. SimTool adds
no argument of its own and turns nothing off in the app: a test waits on the
accessibility tree, so it runs with the app's animations on. An app's own
UI-testing master switch (`-UITesting` and the like) usually turns them off, so
keep it out of a profile tests share unless they need what only it unlocks.

A test that carries its own arguments can simply write the account into them
(`arguments: [-Environment, stable, -FastLoginPhone, "+52 971 624 9725"]`) — argv
reaches `simctl` as separate elements, so spaces need no escaping, and that is
the simplest form. `variables:` covers what inline argv cannot: parameterising a
*shared* profile, and stating a value once when both a `setup:` command and the
run's own launch need it.

```yaml
variables: { ACCOUNT: "+52 971 624 9725" }
launch: { profile: staging-account1 }     # whose argv refers to ${ACCOUNT}
```

`${VAR}` is resolved from `variables:` first, then from the process environment,
and `var` (`NAME=value`) overrides both. The file beats the environment on purpose:
a stale `export` must not silently redirect a test to a different account. Keep a
value out of `variables:` when it must stay in the shell — a real credential,
anything for a production account. Either way an unresolved `${VAR}` fails the
run rather than expanding to nothing, because an empty account argument logs in
as nobody and the test then tests nothing.

`simulator:` is also the default `device` of **every** tool, and of `serve`. With
several simulators booted and neither `device` nor a config to go by, tools fail
instead of picking one: on a machine running
parallel checkouts, guessing means driving another one's simulator, where taps
land elsewhere and the accessibility tree merely looks stale.

Relative `workspace`/`project`/`derivedDataPath` paths resolve against the config
file's directory.

`app_launch` reads the config, boots the configured simulator if needed, builds
for that simulator only (reusing the checksum cache), installs, and launches the
app. `server_start` starts the viewer server for an agent, and `simtool serve`
does for a person: it prints the viewer's URL (`Open http://…`, or the `url`
field with `--detach --json`) — handy for scripts that open the page themselves.
Pass `--web` to also open the browser viewer.

```sh
simtool serve --web                      # the configured simulator, and its viewer
simtool serve --app com.example.MyApp    # …with the app's logs and loggers
simtool serve --device booted            # the first booted simulator
simtool serve --device "iPhone 16"       # …or a specific UDID/name, overriding the config
simtool serve --config path/to/.simtool/config.yml
```

With the project's server running, `app_launch` enables the app-side SimTool
network and state loggers by default so the viewer's Network and State panels
work out of the box — it exports `SIMTOOL_NETWORK_LOGGER`, `SIMTOOL_STATE_LOGGER`,
and `SIMTOOL_SERVER_URL` to the app (via the `SIMCTL_CHILD_` prefix, so they
also survive the server's stdout-capture relaunch). Both are inert for apps that
do not link the corresponding logger package and are compiled out of Release
builds. Turn them off with `networkLogger: false` / `stateLogger: false` in the
config, or per launch with `server: ""`.

`serve --app <bundle-id>` arms the same loggers, pointed at itself, for the app
it launches — its stdout-capture relaunch and the viewer's Launch / Relaunch —
with `--no-network` / `--no-state` and the same config switches. An installed
build served this way fills the Network and State panels without `app_launch`.

The source fingerprint hashes only git-tracked (and untracked-but-not-ignored)
files when the project is in a git work tree, falling back to a filesystem walk
otherwise. This keeps gitignored, generated artifacts — Tuist's `Derived/`,
SPM checkouts — out of the checksum, so they don't spuriously invalidate the
cache. Untracked build directories stay out even when `.gitignore` misses them:
anything git does not track under a directory named `DerivedData`, `build`,
`Build`, `.build`, `.swiftpm`, `.simtool` or `xcuserdata`, and the configured
`derivedDataPath` under any name. A tracked file counts wherever it sits — an
xcconfig committed under `Build/` is a source. So does configuration kept out of
git on purpose — an ignored `.env`, `.xcconfig`, `.plist`, `.json`,
`.entitlements` or `.xcprivacy` file such as a secrets xcconfig or
`GoogleService-Info.plist` — unless it lies inside an ignored directory, which is
never read.

What it hashes is what a build compiles, links or copies into the app: code,
headers and build configuration (`.xcconfig`, `.xcfilelist`, `.entitlements`,
`.xcprivacy`, schemes, package manifests and pins), resources — images, video,
audio, animations (`.lottie`, `.riv`), fonts, interface files (`.storyboard`,
`.xib`, `.nib`), strings and String Catalogs (`.xcstrings`), data (`.json`,
`.plist`, `.bin`, `.txt`, `.proto`…), models, certificates — every file inside
asset catalogs, `.lproj`, `.bundle`, `.framework`/`.xcframework` and other
package directories, and shell scripts, as what run-script phases run.
Documentation (`.md`) and scripts in other languages are left out: their edits
would only cost rebuilds.

The workspace or project being built — and every project the workspace
references in its `contents.xcworkspacedata` — is hashed even when git ignores
it, as a generated one usually is: it is what xcodebuild builds, and the same
tracked inputs can generate another one (generator flags, a binary cache, a
generator update). Hashing is by content, so regenerating an identical project
does not invalidate the cache.

Content hashes are remembered between runs in `.simtool/build/input-hashes.tsv`,
keyed by each file's size, modification and change times and inode: a file is
read again only when one of those changed, so checking a large project's
sources costs a `stat` per file rather than reading all of them. The change
time cannot be set back, so content rewritten behind restored timestamps is
still seen; a file changed within two seconds of its hashing is read again
next time.

`app_launch` with `force` (and `app_build`) skips the checksum cache: it always builds (xcodebuild, or Xcode
with `xcode-mcp`) and reinstalls the app. Use it when a dependency the fingerprint cannot see
changed — e.g. a local package outside the project root, or a Tuist binary
cache that went stale (then regenerate with `tuist generate` first).

## Deeplinks

`deeplink_open` opens a configured deeplink on the configured simulator via
`xcrun simctl openurl`; its `name` is one of the config's `deeplinks:`, listed in
the tool's schema:

```
deeplink_open {"name": "Details"}
```
