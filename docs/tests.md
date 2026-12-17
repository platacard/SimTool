# Tests and sessions

Declarative YAML tests in `<project>/.simtool/tests/` drive the simulator
through the served accessibility tree: every step polls until its target
appears, so tests need no sleeps. Each run is recorded as a reviewable test
session — timestamped steps, a screen recording and the run's evidence — shown
in the web viewer's **Tests** tab, which also lists the tests with Run buttons,
live progress and each test's last outcome in words (*Bug reproduced*,
*Confirmed*, …), and keeps the recorded runs under **History**. Both lists'
columns are sized and moved like Network's and Logs' (drag a name or the
edge after it; the header's menu shows, hides or resets them), and a name
too long for its column takes a second line. A finished run's
recording plays in the screen's place — Replay is a mode of the whole viewer,
so the inspector stays usable — with each step marked on its scrubber, and
clicking a step seeks the video to that moment. While it plays, **Network**,
**Logs** and **State** show that run — its own `network.jsonl`, `logs.jsonl`
and `state.jsonl`, so a run reads the same long after its server is gone — cut
to the step under the playhead: from the moment the step began acting to the
moment the next one did, so a tap's window holds the requests and lines it
caused while the next step waited for them; State shows the models as they
stood at the end of that window and what changed inside it. A bar over each
list names the step and its span and switches to the whole run. In the
timeline every step says what it caused — *1 request · 277 log lines · 1 state
update* — and each count opens that list, held at that step.

An agent runs a test with the `test_run` tool and reads the recorded runs with
`test_list` ([the tools](tools.md), [`simtool mcp`](mcp.md)):

```
test_run {"test": ".simtool/tests/my-test.yml"}
test_run {"test": ".simtool/tests/my-test.yml", "repeat": 5}
test_list {}
```

A person runs one with the Tests tab's Run button; a script over HTTP with
`POST /api/v1/tests/run` ([HTTP API](http-api.md)), which takes a file under
`.simtool/tests` and runs it on the app the simulator has, installing nothing;
a script or a CI job that needs the configured build installed, `var` or
`repeat` calls the tool, for example through
`Scripts/mcp-call.sh` ([scripting](mcp.md#from-a-script)).

A running server is not a prerequisite: when none is running, `test_run` starts
one on a free port and leaves it running — it is what serves the viewer, and the
run just recorded is what the viewer is opened to read; once nothing uses it for
the idle timeout it shuts the simulator down and stays up to start it again (see
[Simulators SimTool holds](usage.md#simulators-simtool-holds)). The answer carries its address; `stopServer` stops it when the run
ends, which is what a CI job wants. One already running for this project is reused and left alone; one
belonging to another checkout is not — the run says so and starts its own instead.
`test_list` applies the same rule without the autostart: it reads a server started
for this project, or the one `server` names, and never another checkout's
history.

A run started by an agent is visible in the viewer while it happens:
its session carries the test file, so the Tests tab follows the run, streams its
steps, and offers no Run button for a test that is already running.

`setup:` commands are told where the run's server is — `{server}` in the command,
`SIMTOOL_SERVER` and `SIMTOOL_SERVER_URL` in their environment — so a scenario
that needs a second launch does not have to write a port into the test file.

A test carries everything needed to stage its scenario, so it reproduces on
another machine: `launch:` (a named profile from `.simtool/config.yml` plus
inline argv/env), `reset:` (UserDefaults, data container, permission alerts,
locale) and `mocks:` (backend answers, applied before launch). The full
file format is in the description of the `test_run` tool.

The app is launched with exactly those arguments: SimTool adds none of its own
(only `-AppleLanguages` / `-AppleLocale` for `reset:`, and the loggers' variables)
and turns nothing off, so a run sees the app's animations as a person does — a
step waits for the accessibility tree, not for the screen to stop moving. An
app's own UI-testing switch (`-UITesting` and the like) usually turns animations
off along with much else; leave it out of tests and shared profiles unless the
scenario needs what only it unlocks.

A run judges the app your build system made — `appPath`, else `appPath:` in
the project config — and installs it on the run's simulator first when the
simulator does not have that very build yet ([installing and
launching](app-launch.md)). SimTool does not build it: build the app before the
run. The install happens before the recorder starts, together with `reset:` and
`setup:`, so the video holds the run itself, while the staging still appears in
the timeline and its logs are still captured. A project config without
`appPath:`, or a path with no app at it, ends the run as `infra` before a
server is started, with what to set. `noInstall` judges whatever is already
installed; so does a run without a project config and without `appPath`.

## Verdicts

A test that declares `kind: bug` or `kind: feature` and marks the assertions
that check its claim with `criterion:` gets a verdict instead of a bare
pass/fail — the `verdict` field of the answer, so an agent can branch without
parsing the rest:

| `verdict` | `kind: bug` | `kind: feature` |
|---|---|---|
| `satisfied` | not reproduced / fixed | feature confirmed |
| `unsatisfied` | bug reproduced | feature not confirmed |
| `inconclusive` | the run never reached a criterion | same |
| `infra` | the run cannot be trusted | same |

Only `satisfied` is a pass. A verdict other than `satisfied` is not a failed
call: the tool answers normally, and the verdict says what the run found.

The point of the split is that a run which fell over while staging the scenario
proves nothing: reporting it as "the bug reproduces" sends someone to fix the
wrong thing. `infra` covers a run whose staging silently did not happen — a
`strict:` mock that never intercepted a call, an app that never picked up its
mock rules (or, in proxy mode, never connected through SimTool's proxy), a
`reset:` that failed — and is never reported as a pass.

A run that never started uses the same scale rather than a bare failure: a test
that cannot run as written (unreadable file, parse error, unknown profile, a
`${VAR}` nothing defines) is `inconclusive`, and an environment with nowhere to
run it is `infra`, the reason in `infraReason`. So `unsatisfied` always means a
criterion did not hold.

A `bug` run stops at the first unmet criterion; a `feature` run reports every
criterion from one run. Tests with no `kind:` get a plain pass or fail.
`repeat: N` runs the test N times and reports how many runs held the claim,
because an intermittent defect that passes once looks fixed.

## Evidence

Sessions persist under `<project>/.simtool/test-sessions/<session-id>/`
alongside the project the server was started for, and survive server restarts.
Besides `session.json` and `video.mp4`, a run writes what explains it — the
runner arms the log capture itself and scopes it to its own launches:
`logs.jsonl`, `network.jsonl` (with `mocked` and the rule id per event),
`state.jsonl`, `mocks.json` (what each declared rule actually did) and a
screenshot plus visible-element dump at the point of failure. `evidence`
(`none`, `failure` or `full`) controls how much; `full` also captures every step.
`session.json` additionally records provenance: an inline copy of the test, the
app's bundle id and version, the device and runtime, the simtool version, and
the commit.

Every recorded run also writes `report.md` — the same run rendered for a person —
regardless of `evidence`, which controls captures rather than that.

One session is active at a time; sessions can also be driven directly over HTTP
via `POST /api/v1/tests/start|entries|stop`.

## Sharing a test

The test is the artifact. It carries everything needed to stage its scenario, so
sending the `.yml` file is the whole handoff — to the agent that will fix the
bug, to a reviewer, to whoever tests the fix:

Attach the two files next to the run when they help: `report.md` — the run
written for a person, with the claim, the verdict, the timeline and what the
receiver has to supply — and `video.mp4`.

What the receiver needs: `simtool` with the `simtool mcp` server added to their
agent ([install](install.md)), a booted simulator, their own build of the
app (which is the point when verifying a fix), and any `${VAR}` the test refers
to without defining. A test that defines its `variables:` travels ready-to-run;
anything it leaves to the shell is checked before the simulator is touched, so a
missing account fails in a second rather than mid-run. `var: ["NAME=value"]`
overrides a value the test does define.

Do not forward the evidence files outside the team: `logs.jsonl`,
`network.jsonl` and `state.jsonl` hold the real traffic and log output of the
account the run used. `report.md` says so too.

## Mocks in proxy mode

When the project names its hosts in `network.intercept`, SimTool's proxy
answers the test's `mocks:` ([SimTool's proxy](proxy.md#mocks)): the run does
not wait for the app to pick its rules up — they hold from the moment they are
posted — and a rule whose `body` does not fit its method's response type
fails the run as `infra` before the app is launched, naming the bad field. The
proxy understands more keys:

```yaml
mocks:
  - method: "*/GetSettings"          # as before: a JSON body through the schemas
    body: { items: [] }
    strict: true
  - method: "/v1/profile"             # HTTP: by host and path, with a status
    host: "api.example.com"
    status: 503
    headers: { Retry-After: "5" }
    body: { error: maintenance }
  - method: "*/GetFeed"               # the real answer, 3 s later
    passthrough: true
    delay: 3000
  - method: "*/GetFeatures"           # the real answer to another device model
    passthrough: true
    requestHeaders: { x-device-model: "iPhone 17 Pro" }
    removeRequestHeaders: [x-debug-flags]
    strict: true
  - method: "*/GetBalance"            # cut off: does the app retry?
    reset: true
    times: 1
  - method: "*/GetAvatar"             # without schemas: the message's bytes
    bodyBase64: "CgVoZWxsbw=="
```

`requestHeaders:` and `removeRequestHeaders:` go with `passthrough` only: the
request reaches the backend with those headers (gRPC: metadata) set or
dropped, matched as the app sent it ([SimTool's proxy](proxy.md#changing-the-request-on-its-way-to-the-backend));
a pseudo-header, `host` or a framing header is refused before launch, naming
the field. `protocol: grpc|http` and `httpMethod:` narrow a rule further — a rule of
`passthrough` or `reset` alone is a gRPC one unless it says `protocol: http`
(or gives a `status`, `headers`, `httpMethod`); `trailers:` adds gRPC trailers; `stream:` answers a gRPC stream step by step — `message`
or `bodyBase64`, `delay`, `end: { status, message, trailers }` or `hold: true`
([SimTool's proxy](proxy.md#grpc-streams)). A rule's `skip`/`times` count for as long as the rule
lives — posting another one does not start them over. A `strict:` rule that
never answered makes the run `infra`; so does an app that never connected
through the proxy at all.
