# Project config

For a checked-out project you can record the app — its bundle id and the
`.app` your build system makes — the simulator and deeplinks once, and the
tools of [`simtool mcp`](mcp.md) then need no arguments: they install, launch
and drive the project's own app on its own simulator. SimTool does not build
the app ([installing and launching](app-launch.md)). The config lives in two files in `.simtool/` at the project root:

| File | Whose | In git |
|---|---|---|
| `.simtool/config.yml` | the project's: the app and where its build lands, launch profiles, what the proxy decrypts | committed, shared by everyone |
| `.simtool/config.local.yml` | yours: this machine's simulator, a server port, anything you change for yourself | never committed |

SimTool reads `config.yml` and then `config.local.yml` over it — the personal
file wins, as `CLAUDE.local.md` does over `CLAUDE.md`. Either file may be
missing: a project that shares nothing keeps everything in one of them, and a
`config.yml` from before there were two files works as it always did. SimTool
finds them by searching the working directory and walking up to parent
directories, to the nearest `.simtool` that holds either. Pass `--config <path>`
to `simtool mcp` or `simtool serve` to point at a specific file: its `.local`
pair beside it (`foo.yml` → `foo.local.yml`) is read over it too, and its
directory plays the `.simtool` role.

Relative paths (`appPath`, TLS files, descriptor sets) resolve against the
project root — the parent of the `.simtool` folder —
in both files alike.

## What goes where

| `config.yml` (shared) | `config.local.yml` (personal) |
|---|---|
| `version`, `bundleId` | `simulator` |
| `appPath` when every checkout's build lands in the same place | `server.port` — one per checkout when several run side by side |
| `profiles` and `deeplinks` the team uses | `idleTimeout` |
| `network`: `intercept`, `protobuf`, `redact`, `websocket` | `appPath` when your build lands elsewhere (another configuration, a folder outside the project) |
| `networkLogger`, `stateLogger` | profiles and deeplinks of your own; paths to your own clones |
| `logs.mute`: log noise everyone gets | `logs.mute`: noise only you mind |

Nothing enforces the split: any key may be in either file.

## How the two files merge

- A key in `config.local.yml` replaces the same key of `config.yml`.
- Mappings merge key by key, at any depth: `server`, `profiles` (and each profile's `env`), `network`, `network.redact`…
  A personal `server: { port: 3301 }` keeps the shared `server.host`; a personal
  profile is added next to the team's, and a team profile named again gets only
  the keys you write.
- Lists are replaced whole: `network.intercept`, `deeplinks`, a profile's
  `arguments`, `network.websocket`, `network.protobuf.descriptorSets`.
- `null` (or `~`, or nothing after the colon) in `config.local.yml` removes the
  key from `config.yml`: `idleTimeout: null`, `profiles: { team: null }`.

These keys depart from that on purpose:

- `network.redact.keys` and `network.redact.sensitiveOptions` add up instead of
  replacing: a key of your own does not unhide what the project hides, and a key
  the project adds later still reaches you. `null` drops the project's list.
- `logs.mute` adds up the same way: the noise the team mutes stays muted beside
  rules of your own. `null` drops the team's.

```yaml
# .simtool/config.yml                    # .simtool/config.local.yml
version: 1                               simulator: "iPhone 16 Pro"
bundleId: com.example.MyApp              server:
appPath: build/Debug/MyApp.app             port: 3301
server:                                  appPath: build/Beta/MyApp.app
  port: 3200                             profiles:
                                           mine:
                                             arguments: [-AutoLogin, "${MY_ACCOUNT}"]

# reads as: simulator "iPhone 16 Pro", port 3301 on the shared host, the Beta
# build of the app, the team's profiles and `mine`.
```

`project_status` shows which files were read, their format, and which keys
`config.local.yml` overrides, removes or adds; `doctor` says the same in a line.
Both point out lines of `config.local.yml` that only repeat `config.yml` — they
change nothing and can go. An error in either file names the file the value is
in.

## The format version

`version:` at the top says which config format a file is written in. The
current one is `1`; a file without it is format 1. A file in a newer format
than this SimTool reads is refused with a config error that names the file and
the formats it does read — update SimTool — rather than half-read. Either
file may carry `version:`; when both do, they must agree. `project_init` writes
`version: 1` into `config.yml`. A later format will come with a way to move a
config to it.

## A `build:` block from SimTool 1.4

SimTool 1.4 and older built the app from a `build:` block (workspace or
project, scheme, settings…), and require it. SimTool 1.5 builds nothing and
does not read it: a config that has one loads as before, and SimTool says once
which file still has it — in the log of `simtool mcp` or `serve` (stderr), and
in `project_status` and `doctor`. Nothing in the block is checked, so it
cannot fail a config either. Set `appPath:` to the `.app` your build system
makes; keep the block while someone still reads the config with SimTool 1.4 or
older, then delete it. The format stays `version: 1`: both versions read the
same file.

## What to commit

A `.simtool` folder SimTool creates gets a `.gitignore` that keeps everything in
it out of git but the shared config:

```gitignore
*
!/.gitignore
!/config.yml
```

So `config.yml` and `.gitignore` can be committed, while `config.local.yml`,
test sessions, launch history and the rest of SimTool's state
stay on each machine. An existing `.gitignore` is never rewritten. An older
SimTool wrote one that holds just `*`, which ignores `config.yml` too: replace
it with the lines above to commit `config.yml` (`project_init` says so when it
finds one). To share the project's YAML tests as well, add `!/tests/`.

## Moving to a shared config.yml

In a project where everybody has had a personal `.simtool/config.yml`, git
ignored, the day the project commits a shared `config.yml`, **`git pull` (or a
checkout) silently replaces each person's own `config.yml` with it**: git takes
an ignored, untracked file for something it may throw away, and says nothing.
Everything in it that was yours is gone.

So, before pulling the commit that adds the shared config — in every checkout
and every worktree:

```sh
mv .simtool/config.yml .simtool/config.local.yml
```

`config.local.yml` is read over the shared file, so your settings stay
yours. Then, after the pull, trim it: keep what is yours (simulator, port…) and
delete the rest, or the project's later changes to those keys will never reach
you. `project_status` and `doctor` list what it overrides and which lines merely
repeat `config.yml`; a line that differs may just be an old copy of the
project's value.

SimTool does the safe half itself. The first time it reads a `.simtool/config.yml`
that git does not track — in a git work tree, a worktree included — and there is
no `config.local.yml` beside it, it copies `config.yml` into `config.local.yml`
(under a comment saying so), and says so in one line: in the log of `simtool
mcp` or `serve` (stderr), and in `project_status` and `doctor`. It is a copy:
`config.yml` stays and nothing changes until the pull replaces it. It does
nothing when `config.local.yml` exists (it never overwrites one), when git tracks
`config.yml` (it is already the shared one), outside a git work tree or without
git, and for a `--config` file other than a `.simtool/config.yml`. The rename by
hand is still the safer way: the copy only happens if a SimTool that makes it
runs in that checkout before the pull.

For whoever commits the shared config: move the personal keys (`simulator`, a
port…) from your `config.yml` to `config.local.yml`, replace an old `*`
`.gitignore` as above, commit `.simtool/config.yml` and `.simtool/.gitignore`,
and ask everyone to rename their file before pulling.

## Setting it up

The agent's `project_init` tool scaffolds both files in the project root:
`config.yml` with `version: 1` and `# TODO` fields for you to fill in —
`bundleId`, and `appPath` (commented out) once you know where your build puts
the app — nothing in
it is one machine's, so it can be committed as it is — and `config.local.yml`
with `simulator: booted`. It writes only what is missing: in a project that
commits its `config.yml`, it writes this checkout's `config.local.yml` and
leaves the shared one alone (a `simulator` the shared file names stays
commented out in the personal one). It never asks anything, creates the
`.gitignore`, and refuses to clobber existing files unless you pass `force`,
which rewrites both.

It can also install the bundled **agent skill**, `simtool-test` — a Markdown brief
that teaches a coding agent to write a verifying YAML test and drive it red to
green — as a file. The server serves the same skill over MCP, so an agent that
takes skills from MCP servers needs no file, and with one may list the skill twice
([the skill](mcp.md#the-skill)); the file is for the others. Which tool does
what needs no skill: the tools' descriptions and the server's instructions say
it, with this project's config filled in. What a person would be asked is a
parameter: `skill` chooses the tree (`local`, `global` or `none`, the default)
and `skillAgent` the layout (`claude`, `codex` or `both`: `.claude/skills` or
`.codex/skills`):

| `skill` | Destination | Applies to |
|---|---|---|
| `local` | `<project>/.claude/skills/` (or `.codex/skills/`) | this checkout (commit it to share with the team) |
| `global` | `~/.claude/skills/` (or `~/.codex/skills/`) | every project on this machine |
| `none` | — | nothing installed |

The default is `none`, so a call that does not ask never writes outside the
project, and `global` only ever happens when the call says so. Calling it again
leaves an installed skill that differs from the bundled one alone — you edited
it, or an older SimTool wrote it; `force` replaces it with the bundled version. A `simtool` skill an older SimTool installed —
written for its command line, or for the MCP tools before their descriptions
carried what it said — is not removed or updated by `project_init`: delete its
folder (`.claude/skills/simtool/`, `.codex/skills/simtool/`).

```
project_init {"skill": "local"}                                // config + the skill for this project
project_init {"skill": "global", "skillAgent": "both"}         // …the skill for both agents, everywhere
project_init {"skill": "local", "force": true}                 // refresh config and skill from the bundled versions
```

## Every key

All of them can go in either file; the comments say where they usually live.

```yaml
# .simtool/config.yml — the project's
version: 1                          # the config format (1 when absent)
bundleId: com.example.MyApp
appPath: DerivedData/Build/Products/Debug-iphonesimulator/MyApp.app   # the .app your build system makes for the simulator
server:                             # optional viewer settings
  host: 127.0.0.1                   # 127.0.0.1 keeps it on this Mac; any other address opens it to the network on every interface, as network: true
  # network: true                   # open to the local network over HTTPS for other devices (docs/usage.md)
  # tls:                            # optional: your own certificate for the network instead of SimTool's local one
  #   certificate: certs/simtool.pem  # PEM, the chain after it; paths relative to the project
  #   key: certs/simtool-key.pem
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
# logs:
#   mute:                           # optional: log lines the capture does not keep (below)
#     - { category: Network, contains: "Stream received message:" }
#     - subsystem: com.example.analytics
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

```yaml
# .simtool/config.local.yml — yours
simulator: "iPhone 16 Pro"          # UDID, name, or `booted` for the first booted simulator
server:
  port: 3200                        # this checkout's viewer port
# appPath: /path/to/MyApp.app       # optional: your build, when it lands elsewhere
# idleTimeout: 30m                  # optional: shut the simulator down after this long unused (default 15m; off)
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

`app_launch` reads the config, boots the configured simulator if needed,
installs the `.app` that `appPath` names when the simulator does not have that
build yet, and launches the app ([installing and launching](app-launch.md)).
`server_start` starts the viewer server for an agent, and `simtool serve`
does for a person: it prints the viewer's URL (`Open http://…`, or the `url`
field with `--detach --json`) — handy for scripts that open the page themselves.
Pass `--web` to also open the browser viewer.

```sh
simtool serve --web                      # the configured simulator, and its viewer
simtool serve --app com.example.MyApp    # …with the app's logs and loggers
simtool serve --device booted            # the first booted simulator
simtool serve --device "iPhone 16"       # …or a specific UDID/name, overriding the config
simtool serve --config path/to/.simtool/config.yml   # …and config.local.yml beside it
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

## Log lines not captured

`logs.mute` lists log lines the server's capture does not keep — noise such as
a stream's every message, which would otherwise push the rest out of its buffer
(the newest 5,000 lines). A rule names a `subsystem`, a `category`, text the
message `contains`, or several of them, and a line is left out when everything
the rule names matches it: the subsystem and the category whole, the text
anywhere in the message, all without regard to case. A rule that names nothing
is an error: it would leave out every line.

```yaml
logs:
  mute:
    - category: Network
      contains: "Stream received message:"   # this category's stream messages only
    - subsystem: com.example.analytics      # everything an SDK logs
```

The server reads the config again while it runs — every few seconds as lines
come, and whenever a viewer lists the rules — so an edit applies without a
restart, and the lines a new rule covers leave the capture. `logs_tail` with
`stdout` leaves them out too and says how many in `mutedCount`. The viewer's
Logs tab sets rules of its own from a line's menu (**Don't capture …**); they
last as long as the server, and **Copy as config** in the status line's list
writes them out as this key ([the Logs tab](usage.md#the-network-and-logs-tabs)).

## Deeplinks

`deeplink_open` opens a configured deeplink on the configured simulator via
`xcrun simctl openurl`; its `name` is one of the config's `deeplinks:`, listed in
the tool's schema:

```
deeplink_open {"name": "Details"}
```
