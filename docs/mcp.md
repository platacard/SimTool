# SimTool for coding agents: `simtool mcp`

`simtool mcp` serves SimTool to a coding agent over the Model Context Protocol:
the agent starts it, talks to it on stdin and stdout (newline-delimited
JSON-RPC 2.0), and gets SimTool as tools and [a skill](#the-skill) — set up the project, install and launch
the app your build system made, tap, type, read the accessibility tree, take a screenshot, mock the
backend, read logs, run a YAML test. Nobody runs it by hand, and there is no
other command line: this is how an agent controls SimTool and the simulator on
the Mac it runs on. To reach a simulator on another Mac, or to watch one, there
is [`simtool serve`](usage.md) and its [HTTP API](http-api.md).

It serves the project it is started in: the `.simtool/config.yml` found from
its working directory upward, with the personal `config.local.yml` beside it
over it (or the file `--config` names, with its `.local` pair). Every tool runs
in that project's directory with that config. The config is only read, except
by `project_init`, which writes it — and the one-time copy of a personal,
untracked `config.yml` into `config.local.yml` ([project
config](project-config.md#moving-to-a-shared-configyml)).

## Connecting

### Claude Code

A `.mcp.json` at the project's root, next to `.simtool/`:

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

Claude Code starts the server in the folder it runs in, so each checkout or
worktree gets the server of its own config — its simulator, its port, its app.
The same from the command line, for yourself only: `claude mcp add simtool --
simtool mcp`. A one-off run with a config of its own:
`claude -p "…" --mcp-config simtool.mcp.json`.

### Codex

In `~/.codex/config.toml`:

```toml
[mcp_servers.simtool]
command = "simtool"
args = ["mcp"]
tool_timeout_sec = 60
```

Codex gives a tool call 60 seconds by default; `simtool mcp` answers within
its `--wait` (45 seconds) and hands longer work back as a job (see
[long calls](#long-calls)). To serve one project wherever Codex runs, name its
config: `args = ["mcp", "--config", "/path/to/project/.simtool/config.yml"]`.

### First steps

In a project without a `.simtool/config.yml`, ask the agent to "set up simtool
for this project": it calls `project_init`, fills in the config's `# TODO`
fields — the app's bundle id above all — and launches the app with
`app_launch`. `project_status` is the first call of every session: it says what
the project has and which simulator it will use. `doctor` checks the tooling.

### The skill

Besides its tools the server serves one [agent skill](https://agentskills.io),
[`simtool-test`](../skills/simtool-test/SKILL.md): how to write a YAML test that
proves a bug or a feature, and the red-to-green loop with it. An agent that
takes skills from MCP servers has it as soon as the server is connected, with no
file to install, and always in the version of the SimTool that runs.

Claude Code lists it as `simtool:simtool-test` — the server's name in
`.mcp.json`, then the skill's — in the `/` menu, and loads it when a task calls
for it ([its documentation](https://code.claude.com/docs/en/mcp)). As of
December 2026 it does so from version 2.1.332, in interactive sessions only
(not in `claude -p`). On Team and Enterprise plans it is off until January 21,
2027, unless an administrator sets `disableDirectMcpSkills` to `false` in the
managed settings.

Elsewhere there are two ways to the same text:

- **As a resource**: `skill://simtool-test/SKILL.md`, which any client that reads
  MCP resources can read. The server's instructions name it.
- **As a file**: `project_init` with `skill` writes it into the agent's own
  skills directory, Claude's or Codex's ([project
  config](project-config.md#setting-it-up)).

With both the file and the server's skill, Claude Code may list two:
`simtool-test` and `simtool:simtool-test` (its documentation names no rule for
the same skill from both places). Only the served one follows SimTool's updates,
so delete the file (`.claude/skills/simtool-test/`) once Claude Code lists the
other. SimTool never deletes it. Keep it while someone on the project works with
an agent that needs the file.

### Options

| Option | |
| --- | --- |
| `--config <path>` | The project config, with its `.local` pair beside it (`foo.yml` → `foo.local.yml`) over it; by default `.simtool/config.yml` and `config.local.yml` found from the working directory upward. |
| `--wait <seconds>` | How long a call waits for its answer before it answers with a job (default 45). Keep it under the client's tool timeout. |
| `--all-tools` | Offer every tool, not only the most used ones. |
| `--list-tools` | Print the tools as `tools/list` would answer, then exit — to see what an agent gets. From a checkout: `swift run --package-path Tool simtool mcp --list-tools`. |
| `--verbose` | Log what the server does to stderr. |

## Tools

Every tool's description is written for the agent that reads it; this page is
the map. Parameters are camelCase (`startX`, `waitSeconds`); the answer is the
tool's JSON as `structuredContent`, with notes the call raised alongside. A
failure is an error the agent reads with its message; a test that ran and found
the bug is not a failure (see [`test_run`](tests.md#verdicts)). How the gestures
move and what the device settings change: [what the tools do](tools.md).

### The default set

| | |
| --- | --- |
| `project_status` | The project at a glance: config (simulator, app, launch profiles, deeplinks, server port; which files, their format version, what `config.local.yml` overrides), YAML tests, the project's running server, the simulator's state, this session's jobs. The first call to make. |
| `project_init` | Write a starter `.simtool/config.yml` (shared) and `config.local.yml` (this machine's), whichever is missing; `skill` (`local`, `global`) installs the `simtool-test` skill as a file, for an agent that does not take [the served one](#the-skill), `skillAgent` picks Claude's or Codex's layout, `force` overwrites. Never asks. |
| `doctor` | Tooling checks: simctl, AXe, the developer frameworks, foldable simulators, paired devices, the project's config files, the app's network logger, and in proxy mode the proxy and its protobuf schemas. `device` adds AXe's readiness check of a physical device. |
| `devices`, `sessions` | Simulators and physical devices; running SimTool servers. |
| `app_launch` | Install the `.app` your build system made when the simulator does not have that build yet (`appPath`, else the config's `appPath:`; `noInstall` installs nothing), and launch it ([installing and launching](app-launch.md)); `profile` picks a launch profile, `vars` fills its `${VAR}`s, `launchArguments` and `env` add to it. With the project's server running, the app's network and state loggers are armed to report to it (`server: ""` launches without them). |
| `deeplink_open` | Open one of the config's `deeplinks:` by name. |
| `screenshot` | The screen as an MCP image, scaled to `maxDimension` (1000 px by default) — not a path to a file. A simulator's; a physical device's screen is not shown. |
| `ax_tree`, `ax_find`, `ax_wait` | The accessibility tree (flat and labeled by default), nodes containing text, and a wait until an element is there — or, with `gone`, is not — instead of sleeping. |
| `input_tap`, `input_long_press`, `input_swipe`, `input_scroll`, `input_type`, `input_paste`, `input_button`, `input_keyboard` | Drive the screen — by accessibility `id` or `label` where the tool takes one, else by point in screen points. |
| `tap_and_wait` | A tap and the wait for what it should bring, in one call; what matched before the tap does not count. |
| `logs_tail`, `logs_follow` | A few seconds of the simulator's log, scoped to the app; and log lines the project's server captures, read on from a cursor. |
| `network_events` | The app's calls, from the project's server — its proxy's or the app's logger's — or the app's own container: one line of facts a call (`brief`) unless `brief: false`; `method` picks the calls of one gRPC method or HTTP path. |
| `mock_set`, `mock_list`, `mock_remove`, `mock_clear` | Mock rules on the project's server; in proxy mode HTTP answers, bytes, an error's trailers, the backend's own answer held back and a cut-off request too ([SimTool's proxy](proxy.md#mocks)). |
| `network_stream` | The gRPC streams and WebSockets open through SimTool's proxy, and a message put into one, an end with a status, a cut-off; a close, a drop or a Centrifugo publication on a socket ([SimTool's proxy](proxy.md#grpc-streams)). |
| `test_run`, `test_list` | Run a YAML test and read its `verdict`; list the recorded sessions ([tests](tests.md)). |
| `server_start`, `server_stop` | The project's SimTool server — viewer, mocks, loggers, log capture — started in the background on the first free port from the configured one, or the one already running; it outlives the session. `server_stop` stops it. |
| `job_wait`, `job_cancel` | The answer of a call that outlived its wait; stopping it. |

### The extended set

`simtool mcp --all-tools` adds the rest — device settings, the finer gestures
and what is for housekeeping — which most sessions never need and which cost
the agent tokens in every tool list:

| | |
| --- | --- |
| `input_fling`, `input_drag`, `input_rotate`, `input_pose` | A flick lifted in motion, a long-press-and-drag, the device's orientation, an iPhone Duo's fold. |
| `app_install`, `app_info` | Install a `.app`, `.ipa` or `.tar` (the config's `appPath:` by default); an installed app's card. |
| `network_snapshot`, `network_condition` | Network lines of the system log; a bad network (3G, Edge, 100% loss, …) for the apps SimTool launches. |
| `proxy` | What SimTool's proxy decrypts, the hosts it saw and gave up on, its protobuf schemas; a host decrypted again, the schemas rebuilt, its interception authorities ([SimTool's proxy](proxy.md)). |
| `ui`, `debug`, `biometrics`, `push`, `status_bar`, `location`, `settings`, `permissions`, `keychain`, `camera` | The simulator's settings and switches ([device settings](tools.md#device-settings)), the camera ([camera](tools.md#the-camera-and-the-network)). |
| `device_slim` | Turn off the background services an app under test does not need ([a slim simulator](tools.md#a-slim-simulator)). |
| `ps`, `kill`, `reap` | SimTool's processes and the orphans among them, stopping one, and a sweep of the simulators it holds ([processes](usage.md#simtool-processes)). |

### On a physical device

The tools that take `device` also take a paired iPhone or iPad, by UDID or name
from `devices`; the ones a device cannot do say so. See [a physical iPhone or
iPad](physical-devices.md).

## The project's data

From `.simtool/config.yml` and `config.local.yml` over it ([project
config](project-config.md)), read on every `tools/list` and every call
(`project_status` says which files, their format, and what the personal one
overrides):

- `simulator` is every tool's default `device`, `bundleId` the default app of
  `logs_tail`, `logs_follow` and `network_events`;
- `profiles:` are `app_launch`'s `profile` enum, each described with its
  arguments, environment keys and deeplink; `vars` fills its `${VAR}`
  references, the server's environment the rest;
- `deeplinks:` are `deeplink_open`'s `name` enum;
- the tests under `.simtool/tests` are listed in `test_run`'s description;
- the project's running server (`server.port`) is where `mock_*` and
  `network_events` go, and what `app_launch` arms the app's loggers to report
  to, without being told — in proxy mode, whose proxy the app goes through.

## Long calls

A call waits for its answer up to `--wait` seconds. A tool that runs for
minutes — `test_run`, `app_launch`, `app_install`, `server_start`,
`device_slim` — and is still running then goes on as a job, and
the call answers with its id:

```json
{"job": "job-1", "status": "running", "tool": "app_launch", "elapsedSeconds": 45,
 "next": "Still running. Call job_wait with {\"job\": \"job-1\"} for its answer, or job_cancel to stop it."}
```

These tools also take `waitSeconds`, to wait longer or shorter than `--wait` for
one call. `job_wait` waits up to `--wait` again and answers with the tool's
result, or the same note. Meanwhile progress goes out as
`notifications/progress` when the client asked for it, with a line every ten
seconds for a call that says nothing.

Cancelling stops the work, not just the wait. A cancelled request
(`notifications/cancelled`) or `job_cancel` stops the job and the processes it
started — the test's recorder, an install — and with `stopServer` the server a
test run started; a client that goes away stops every job.

This is a choice: holding a call open for the length of a test run runs into the
client's tool timeout (60 seconds in Codex). A server started by `server_start`
is for what lives on past a call — mocks, captured logs, the network, the
viewer — and it outlives the session, as `simtool serve --detach` does.

## From a script

A shell script, a CI job or a Makefile calls one tool with
`Scripts/mcp-call.sh`, which starts `simtool mcp`, sends `initialize` and the
`tools/call`, prints the result's `structuredContent` and stops —
`Scripts/mcp-call.sh <simtool> <tool> '<json arguments>'`:

```sh
Scripts/mcp-call.sh "$(command -v simtool)" doctor '{}'
Scripts/mcp-call.sh "$(command -v simtool)" test_run '{"test": ".simtool/tests/login.yml", "stopServer": true}'
```

It is a script of this repository, not shipped in the release archive; copy it
where a pipeline can reach it. Any MCP client does the same. One thing to know
when writing your own: `simtool mcp` stops what is running when its stdin
closes, so keep stdin open until the answer has come.

Over a network the surface is the [HTTP API](http-api.md) instead, which a
`simtool serve` exposes — see [SimTool on a shared Mac](remote.md).

## What is not offered

- Nothing that serves until stopped or asks a person: the viewer is
  `simtool serve`, and `server_start` starts one for the agent.
- AXe's own command line is not passed through; `doctor` says whether it is
  ready, and `libexec/axe/axe` in an install is there to run by hand.
- A physical device's screen is not shown (`screenshot` takes a simulator's).
- No MCP prompts, and no resources but [the skill](#the-skill)'s file.

## Protocol versions

The server speaks two kinds of MCP and answers each client in its own: the
versions that open with `initialize` (2024-11-05, 2025-03-26, 2025-06-18,
2025-11-25), and 2026-07-28, which has no handshake — a client asks
`server/discover`, and every request names its version in `_meta`. The tools are
the same in both. The skill is served through the [Skills
extension](https://github.com/modelcontextprotocol/ext-skills)
(`io.modelcontextprotocol/skills`): `skills/list`, `skills/get`,
`resources/read` and `resources/directory/read`. Lists are not to be cached
(`ttlMs: 0`): the tools follow the project's config.

The protocol is the [MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk)'s;
SimTool gives it the tools and the skill. Requests still unanswered when the
client closes the server's standard input are cancelled, so keep it open until
the answer arrives (`Scripts/mcp-call.sh` does).
