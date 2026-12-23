extension AgentSkill {
    public static let simtoolTest = AgentSkill(name: "simtool-test", markdown: simtoolTestMarkdown)

    /// Mirrored by `skills/simtool-test/SKILL.md`, which is the copy to edit;
    /// regenerate this with `Scripts/sync-agent-skills.swift`.
    static let simtoolTestMarkdown = #"""
        ---
        name: simtool-test
        description: 'Write a declarative YAML UI test for an iOS app and drive the red→green loop with it — encode a reported bug or an unbuilt feature as a test that asserts the *expected* behaviour, run it with the simtool `test_run` tool (whose `verdict` is the answer: satisfied, unsatisfied, inconclusive, infra), change the product, and re-run the same file as the regression guard. Covers staging the scenario (launch arguments, accounts, state reset, in-test backend mocks), finding element ids, reading the evidence a run leaves behind, and handing a test to another developer or agent. Use when asked to reproduce a bug on the simulator, prove a bug exists before fixing it, write a repro test, write a test for acceptance criteria before the feature exists, verify a fix, or share a test — "напиши тест на баг", "напиши тест для экрана", "воспроизведи баг тестом", "докажи что баг есть", "тест на ожидаемое поведение фичи", "сделай по TDD", "проверь что починилось", "передай тест другому разработчику".'
        argument-hint: [a bug report, acceptance criteria, or a path to an existing test]
        allowed-tools: [mcp__simtool, Bash, Read, Write, Edit, AskUserQuestion]
        ---

        # Verifying tests for an iOS app (via simtool)

        A verifying test is one YAML file that stages a scenario on an iOS simulator and
        asserts a claim about it — what *should* happen. The `test_run` tool drives
        the app through the accessibility tree, decides whether the claim holds, and
        answers with the verdict: `satisfied`, `unsatisfied`, `inconclusive` or `infra`.
        Every run is recorded under `.simtool/test-sessions/<id>/` with a screen
        recording, a `report.md` written for a person, and the logs and network traffic
        that explain what happened.

        Everything here runs through the **`simtool` MCP server**'s tools (as
        `mcp__simtool__test_run`, …; named bare below). If they are not in your tool
        list, the project has not connected it: tell the user to add
        `{ "mcpServers": { "simtool": { "command": "simtool", "args": ["mcp"] } } }` to
        `.mcp.json` at the project's root (for Codex, `[mcp_servers.simtool]` in
        `~/.codex/config.toml`) and restart the agent; `simtool` itself comes from
        Homebrew (`brew tap platacard/simtool`, `brew trust platacard/simtool`,
        `brew install simtool`).

        **The `test_run` tool's description is the reference** for the file format —
        every key and step, the targets, the parameters and the verdict scale. They move
        between versions, so read them there. This document is how to use them: which
        claim to write, how to stage it, how to read the answer. `project_status` is the
        first call: the simulator, the app, the launch profiles and the tests already in
        `.simtool/tests`.

        ## The rule that governs both loops

        **Assert the expected behaviour, never the current broken one.**

        A repro written that way fails today, and that failure *is* the reproduction.
        When the defect is fixed, the same file starts passing — so it becomes the
        regression guard, and nobody has to write a second test.

        A test that asserts the broken state ("the badge is still there") has to be
        inverted the moment the product is fixed. Inverted tests get deleted, and the
        guard goes with them.

        ## A reported bug

        1. **Read the report, then ask about what it does not say.** Which account,
           which environment, which build, which screen. If any of that is unstated, ask
           with `AskUserQuestion` — do not guess. A scenario staged against the wrong
           account or environment reproduces nothing, and reads as "the bug is not
           there".
        2. **Drive the app by hand first.** Launch it with `app_launch`, walk the path
           the reporter walked with the `input_*` tools, and collect the element ids as
           you go (see [Finding the ids](#finding-the-ids)). Two things come out of this:
           the ids the test needs, and your own confirmation that the defect is visible.
        3. **Write the test.** `kind: bug`, and one `criterion:` on the assertion that
           states what *should* have happened. Every other step merely stages the
           scenario.
        4. **Run it:** `test_run {"test": ".simtool/tests/badge-not-cleared.yml"}`.
        5. **Expect `unsatisfied`.** That is the reproduction; report it as one.
           `satisfied` here is not good news — it means one of three things, and
           you have to work out which before telling anyone the bug is not real: the
           report is wrong, your scenario is not staged the way the report describes, or
           the build installed on the simulator is not the one the report is about.
           `inconclusive` and `infra` mean the test is broken, not the product —
           see [Verdicts](#verdicts).
        6. **Fix the product.** A different job, which your test now defines.
        7. **Re-run the same file, unchanged.** `satisfied` is the fix.
        8. **Keep the file.** It is now the regression guard for that defect, and the
           next person to break it finds out from a red run instead of a report.

        ```yaml
        # .simtool/tests/badge-not-cleared.yml
        name: opening the second tab clears its badge
        kind: bug
        reference: "PROJ-42"          # free-form; stored and displayed, never parsed
        description: >
          Reported: the badge on the second tab stays after the tab is opened. It
          should disappear as soon as the tab is shown.
        app: com.example.myapp.debug
        variables:
          ACCOUNT: "+34600000000"     # the account this test runs as
        launch:
          arguments: [-Environment, staging, -AutoLogin, "${ACCOUNT}"]
        reset:
          defaults: true
          permissions: { att: deny }
        steps:
          - waitFor: { id: MainScreenView, timeout: 45 }
          - waitFor: { id: tabbar_second_badge }   # staging: the badge has to be there first
          - tap: { id: tabbar_second }
          - assertHidden:
              id: tabbar_second_badge
              criterion: badge clears when the tab is opened
        ```

        ## A feature that does not exist yet

        The same loop, with `kind: feature` and one `criterion:` label per acceptance
        item. Write it before the code: the test is the acceptance criteria in a form
        that can be run, and it is red for the honest reason — the feature is not there.

        ```yaml
        kind: feature
        steps:
          - tap: { id: settingsButton }
          - waitFor: { text: "Preferences", criterion: AC-1 }
          - tap: { id: optionToggle }
          - waitFor: { label: "Saved", criterion: AC-2 }
          - assertHidden: { id: errorBanner, criterion: AC-3 }
        ```

        A `feature` run checks **every** criterion and reports all of them, so a
        half-built feature comes back as "AC-1 ✓, AC-2 ✓, AC-3 unmet" from one run
        instead of three. (A `bug` run stops at the first unmet criterion: the
        reproduction is complete there.)

        Labels are free-form. Use `AC-2` when the work arrived with numbered acceptance
        criteria, and a short sentence when it arrived as prose. `reference:` is where
        the origin goes — an issue key, a URL, "reported in chat"; simtool stores and
        displays it and never parses it, because it assumes no issue tracker.

        ## Before the first run

        - **The build you intend to judge.** SimTool does not build apps: build the
          app for the iOS simulator with the project's own build system first. The run
          installs that `.app` — `appPath`, or `appPath:` in `.simtool/config.yml` —
          when the simulator does not have that very build yet, before it records
          anything; `noInstall` judges whatever is installed. A verdict is only
          meaningful next to the build that produced it — a repro re-run against
          different code, or against a build made before the fix, and pronounced
          fixed is the classic mistake.
        - **`.simtool/config.yml`** — the project's, shared; `config.local.yml`
          beside it is this machine's and wins (`project_init` scaffolds both). Together
          they supply the simulator, the default bundle id and the launch profiles a
          test may name; a profile or a port only you need goes in `config.local.yml`,
          never into the shared file. Nothing else is needed first: the run boots the simulator and starts a server
          when there is none (and leaves it running for the viewer; `stopServer` is for
          CI). A server belonging to another checkout is never reused.

        ## Writing the file

        Tests live in `.simtool/tests/*.yml` — create the folder if it is not there.
        `test_run` takes any path, but the viewer's Tests tab lists only that folder.

        - **A `wait:` is almost always a `waitFor:` nobody wrote.** Every step with a
          target polls for it, so a test needs no sleeps.
        - **`fling` reaches the far end of a list; it never lands on a position.**
          `scroll` does: it rests before lifting, so the content stays where the finger
          left it. Dropping a dragged row onto the middle of another can mean "nest it"
          in apps that support that; aim for the row's edge to reorder.
        - **Device settings stay changed after the run.** `appearance`, `statusBar`,
          `location` and the rest are steps where the scenario needs them — and a test
          that sets one puts it back in its last steps (`appearance: light`,
          `statusBar: clear`, `location: clear`), or the next test starts in its state.
        - **The camera is a file.** Keep the images and videos next to the test
          (`fixtures/`), so the test carries them. The Mac's webcam is refused: no two
          runs would see the same picture.
        - **A claim nobody can report is worse than none.** `criterion:` goes only on an
          assertion; the parser also refuses `criterion:` without a `kind:`, and a
          `kind:` with no criterion anywhere.

        ## Staging the scenario

        Environment, account, country, feature toggles, the screen to open at launch —
        those are the **app's own** launch arguments. simtool knows nothing about them
        and must not; it forwards argv to the app and that is the whole contract. Where
        a project writes them down is its own business — its docs, or `profiles:` in
        `.simtool/config.yml` (an account of your own: `config.local.yml`).

        **Inline in `launch.arguments` is the simple option, and the right default.**
        argv reaches the app as separate elements, so a value with spaces needs no
        quoting beyond YAML's own.

        **Leave the app's UI-testing master switch out** (`-UITesting` and the like)
        unless the scenario needs something only it unlocks. SimTool adds no argument of
        its own and turns nothing off: a step waits for the accessibility tree, so a run
        needs no animations disabled. Such a switch usually disables them anyway —
        along with feature toggles and onboardings — and the run then watches an app
        nobody uses. If the project's profile carries one, give the test its own
        `launch.arguments` without it.

        **A named profile plus `variables:` is for the two cases inline cannot cover:** a
        recipe several tests share (it lives in `profiles:` and must not carry one
        test's account), and a value needed twice — a `setup:` launch and the run's own
        — without keeping two copies in sync.

        **A real credential stays in the shell.** Refer to it as `${VAR}` and define it
        nowhere in the file; whoever runs the test exports it. A reference nothing
        defines fails the run before the simulator is touched and names what to export.
        The file's `variables:` beat the environment on purpose: a stale `export` in
        someone's shell must not silently redirect the test to another account.

        **`reset:` replaces hand-written state-clearing shell** and travels with the
        test. `permissions:` pre-answers the system alerts that would otherwise block
        the drive: no tool can reach a system alert, and while one is up the
        accessibility tree is unreadable — which reads exactly like a broken app.
        `notifications` resprings the simulator, so it belongs in `reset:`, not mid-run.

        **`setup:` is the escape hatch for what `reset:` cannot express.** Its exits are
        recorded and never fail the test, because these commands mostly delete state
        that may not exist yet. The cost of that is on you: a command that fails for a
        reason you did not intend — a mistyped flag, a wrong bundle id — stages nothing,
        and the run carries on against state nobody set up. Read the `Setup n/n (ok)`
        lines in the run's timeline before trusting a verdict that used `setup:`. An
        absolute path or a personal account in there is what stops a test from
        travelling — keep to `{udid}`, `{app}` and `{server}`. Prefer to need neither:
        `mocks:` are installed **after** `setup:` and before the run's own launch, so a
        setup launch can warm state against the real backend and the mocked answer
        still belongs to the run under test.

        ## Finding the ids

        While driving the app by hand:

        ```
        ax_find {"needle": "Continue"}       # tree nodes containing the text: role, label, frame
        ax_tree {}                           # every node that carries an id, label, value or title
        input_tap {"id": "settingsButton"}
        ```

        Prefer `id` — it survives translation and copy changes. Then `label`. Use `text`
        last: it is a substring match, so it is the one that quietly matches the wrong
        node. If a screen has no identifiers worth matching, adding them to the app is
        the better fix.

        ## Mocks belong in the test

        A scenario that needs a particular backend answer should carry it. Rules
        declared in `mocks:` are installed before launch, the run waits until the app
        confirms it holds them (so the first call of the run cannot still reach the real
        backend) — in proxy mode SimTool's proxy answers and a rule holds from the
        moment it is posted — and the scenario then reproduces on someone else's
        machine. Rules set
        with `mock_set` live outside the test and reproduce nowhere: use `mock_set`
        while exploring — to find which answer produces the state you want — then move
        what worked into the file.

        - **`strict: true` on the rule that matters.** A rule that never fired makes the
          run `infra` instead of a quiet pass against the real backend. Without it, a
          wrong method path — or a `body:` the app cannot decode, which leaves the call
          to the real backend — is indistinguishable from a working mock.
        - **Find the method path** by triggering the call once and reading it in
          `network_events`. What it shows — from SimTool's proxy or the app's logger —
          is what can be mocked; a call the app answers itself (its own debug mocks, a
          cache) never reaches either, and only its OSLog shows it.
        - **Rules from earlier are cleared** before the test installs its own, so a
          leftover rule cannot answer a call this test never accounted for. They are
          *not* cleared at the end: against a server you started, the test's rules stay
          until the next test with `mocks:` or `mock_clear`.
        - The app must be linked against the SimTool network logger; the run arms it.
          An app that never picks up its rules makes the run `infra`.
        - **Proxy mode** — the project's `.simtool/config.yml` names its hosts in
          `network.intercept` (`doctor` says so): the server's proxy answers the rules,
          not the app. The app routes its connections through it
          (`SimToolProxy.routeConnections()` at its start); one that never connected
          through it makes the run `infra`. A gRPC `body:` that does not fit its
          method's response type fails the run before launch, naming the field. Rules
          also take `host`, `status`, `headers` (HTTP), `bodyBase64`, `passthrough`
          with `delay` or with `requestHeaders` / `removeRequestHeaders` (the real
          backend, asked with other headers or metadata), `reset`, `trailers`, and
          `stream:` steps for a gRPC stream.

        ## Verdicts

        The answer's `verdict` field is the verdict, so you can branch without parsing
        the rest. A verdict other than `satisfied` is an answer, not a failed call:

        | `verdict` | `kind: bug` | `kind: feature` |
        |---|---|---|
        | `satisfied` | not reproduced / fixed | feature confirmed |
        | `unsatisfied` | **bug reproduced** | feature not confirmed |
        | `inconclusive` | the run never reached a criterion | same |
        | `infra` | the run cannot be trusted | same |

        - **`inconclusive` and `infra` mean fix the test, not the product.** A failed
          staging step means the run never reached what it checks: it proves nothing in
          either direction, and reporting it as "the bug reproduces" sends someone to fix
          the wrong thing. A test that cannot run as written is `inconclusive` too, never
          `unsatisfied` — so `unsatisfied` always means a criterion did not hold.
        - **`repeat: N` for an intermittent claim.** The report says how many runs held
          it, and flags a split as intermittent. A defect that passes once looks fixed,
          which is the whole reason the flag exists.
        - A test with no `kind:` makes no claim and gets a plain pass / fail.

        ## What the run leaves behind

        `.simtool/test-sessions/<id>/`, one directory per run:

        | File | What it holds |
        |---|---|
        | `report.md` | the run written for a person: verdict, the claim, timeline, evidence, how to re-run it |
        | `video.mp4` | screen recording; the report's timeline is in video time |
        | `session.json` | the run itself — timeline, criteria, verdict, and provenance (test copy, bundle id and version, device, runtime, simtool version, commit) |
        | `logs.jsonl` | every log line the app emitted during the run |
        | `network.jsonl` | every call and stream event of the app, from SimTool's proxy or the app's network logger, with `mocked` and the rule id that answered a call |
        | `state.jsonl` | `@SimToolDebugState` snapshots, when the app links the state logger |
        | `mocks.json` | each declared rule and how many calls it answered, including `hits: 0` |
        | `failure-step-<n>.png`, `failure-step-<n>-ax.txt` | the screen and the visible elements at the step that failed |

        Each step in `session.json` carries its start and end timestamps and the
        log-cursor range covering it: that is how the logs, requests and state changes
        of **one** step get sliced out of those files instead of read whole.
        `evidence: "full"` adds a `step-<n>.png` after every step; `noSession` records
        nothing but the verdict.

        `test_list` answers the recorded sessions with their verdicts; it reads the
        server running **for this project**, never another checkout's history. A person
        reads a run in the viewer's Tests tab (the `session.url` of `server_start`):
        the recording with its steps marked on the scrubber, the timeline synced to it.

        ## Handing it on

        The point of a verifying test is that someone else re-runs it: the agent that
        fixes the bug, a reviewer, whoever tests the fix.

        **Send the YAML file.** Attach `report.md` and `video.mp4` from the session when
        they help — the report says what was claimed, what happened and what the receiver
        has to supply; the video makes a UI bug obvious without a re-run. `.simtool/` is
        gitignored, so a test is machine-local until you send it; the file is the
        artifact.

        The receiver needs `simtool` with its MCP server connected, **their own build**
        of the app, and any `${VAR}` the test does not define (the report names them);
        `var` (`NAME=value`) runs it as a different account without editing the file.
        Their run against their build is the one that matters to them — a verdict
        recorded on your machine says nothing about their code.

        **Do not send the evidence files outside the team.** `logs.jsonl`,
        `network.jsonl` and `state.jsonl` hold the real traffic and log output of the
        account the run used — identifiers, tokens, whatever the app printed. The test
        file carries none of it, unless you wrote a real credential into `variables:` —
        in which case move it to the environment first.

        ## Anti-patterns

        | Instead of | Do this |
        |---|---|
        | `wait: 5` to let a screen settle | `waitFor:` the element that means it settled; every step already polls |
        | a `criterion:` on a `tap:` or a `type:` | put it on the assertion that checks the claim — the parser rejects it anywhere else, and a staging failure is `inconclusive` on purpose |
        | asserting the state the bug produces | assert the behaviour that *should* hold, so the same file becomes the regression guard |
        | `mock_set` before running the test | declare the rules in `mocks:`, with `strict: true` on the one that matters |
        | no `kind:`, so the run is a bare pass/fail | `kind: bug` or `kind: feature` plus one `criterion:`; that is what turns a run into a verdict |
        | an absolute path or your own account in `setup:` | `{udid}` / `{app}` substitutions, `reset:` where it can express the same thing, and the account in `variables:` or `${VAR}` |
        | a `satisfied` repro reported as "not a bug" | check the three causes first: wrong scenario, wrong account/environment, or a build that is not the one reported |

        """#
}
