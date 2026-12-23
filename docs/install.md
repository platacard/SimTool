# Installing SimTool

Releases ship one prebuilt binary, for **Apple silicon Macs (arm64)**; on an
Intel Mac, build from source (below). Install it with Homebrew, or with mise to
pin the version per project.

## Homebrew

```sh
brew tap platacard/simtool
brew trust platacard/simtool   # recent Homebrew requires trusting a third-party tap before install
brew install simtool
simtool --version
```

Upgrade or remove:

```sh
brew update
brew upgrade simtool
brew uninstall simtool
```

## mise

[mise](https://mise.jdx.dev) installs the same release binary straight from
GitHub Releases, and a project can pin the version in its repository, so every
developer and every checkout of it runs the same SimTool:

```sh
mise use github:platacard/SimTool@1.5.0
```

That writes the pin into the project's `mise.toml`:

```toml
[tools]
"github:platacard/SimTool" = "1.5.0"
```

Anyone working in the project then runs `mise install` (after `mise trust` the
first time they meet its config), and `simtool` is that version inside the
project — through mise's shims or activated shell, or explicitly as
`mise exec -- simtool …`. mise picks the `macos-arm64` asset, drops the tag's
`v` and finds `bin/simtool` in the archive on its own; no backend options are
needed.

## Manual download

Each [release](https://github.com/platacard/SimTool/releases) carries
`simtool-vX.Y.Z-macos-arm64.tar.gz` (the binary is `bin/simtool` inside) and its
`.sha256`. Check a download from the directory holding both:

```sh
shasum -a 256 -c simtool-vX.Y.Z-macos-arm64.tar.gz.sha256
```

Runtime prerequisites:

- macOS 15 or newer.
- Xcode or Command Line Tools with installed simulator runtimes.
- `xcode-select` pointing at the selected developer directory.

SimTool carries its own [AXe](https://github.com/cameroncooke/AXe) — AXe's
release with SimTool's patches ([`Vendor/AXe`](../Vendor/AXe/README.md)), in
`libexec/axe` beside `bin/simtool` — for the accessibility tree (`ax_tree`, targets
by `id`/`label`), `input_type` and `input_button`, and for every physical iPhone
or iPad ([physical devices](physical-devices.md)). Nothing to install for it:
the `doctor` tool names the AXe it runs (and, with `device`, checks a phone), and `libexec/axe/axe` runs it by hand. `SIMTOOL_AXE` names another AXe to run
instead. AXe is free software under the GNU GPL v3, a program of its own beside
SimTool; its licence is in `libexec/axe/LICENSE`.

A build from source (below) has no AXe of its own: it takes `axe` from PATH
(AXe 2 or later: `brew tap cameroncooke/axe && brew install axe`; a simulator
still works with 1.8, which the `doctor` tool reports as outdated), or the one
`Scripts/build-axe.sh` builds, through `SIMTOOL_AXE`.

Source fallback for development (needs Swift 6.2.3 or newer):

```sh
swift build --package-path Tool
swift run --package-path Tool simtool --version
swift run --package-path Tool simtool mcp --list-tools
```

## Connect your coding agent

SimTool's command line is `simtool mcp` and `simtool serve`: `mcp` is for a
coding agent, `serve` for the browser viewer. `simtool --version` checks the
install; then add the server to the agent — in Claude Code a `.mcp.json` at the
project's root:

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

Codex and the options are in [SimTool for coding agents](mcp.md). The agent's
first calls are `doctor`, which checks the tooling — simctl, AXe, the developer
frameworks, paired devices — and `project_init`, which writes the project's
`.simtool/config.yml` and this machine's `config.local.yml`.
