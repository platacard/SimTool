# Release Distribution

This document describes how to publish SimTool for macOS through GitHub Releases and a Homebrew tap.

## Canonical Repositories

Defaults used by release scripts:

- Main repository: `platacard/SimTool`
- Homebrew tap: `platacard/homebrew-simtool`
- User tap command: `brew tap platacard/simtool`

Override these defaults with environment variables when needed, for example to
release a fork:

```sh
export SIMTOOL_GITHUB_OWNER=your-org
export SIMTOOL_GITHUB_REPO=SimTool
export SIMTOOL_TAP_OWNER=your-org          # defaults to SIMTOOL_GITHUB_OWNER
export SIMTOOL_TAP_REPO=homebrew-simtool
```

## Runtime Prerequisites

Users need:

- macOS 14 or newer.
- Xcode or Command Line Tools with simulator support.
- Installed iOS simulator runtimes for simulator commands.
- `xcode-select` pointing at the selected developer directory.

The release archive carries SimTool's own AXe, which drives the accessibility tree, typing and buttons, and physical devices — nothing to install for it. Homebrew does not install simulator runtimes. Use the `doctor` tool of `simtool mcp` after installation to inspect local dependencies: it names the AXe SimTool runs and the physical devices it sees.

## SimTool's AXe

`Scripts/package-release.sh` builds AXe from source with `Scripts/build-axe.sh` and puts it in the archive's `libexec/axe` (the formula installs it into the keg's `libexec`): AXe's release that [`Vendor/AXe/axe.env`](../Vendor/AXe/axe.env) pins, with the patches in [`Vendor/AXe/patches`](../Vendor/AXe/README.md), for the release's architecture, signed ad hoc. A first build takes several minutes — AXe's IDB frameworks are built with `xcodebuild` — and needs the network: AXe's source from GitHub, XcodeGen (checked against its pinned SHA-256) and AXe's Swift packages. It is kept in `.build/axe` and reused while the pin, the patches, the architecture and Xcode stay the same.

AXe is free software under the GNU GPL v3, distributed beside SimTool as a program of its own (an aggregate: SimTool stays under Apache 2.0). Its `LICENSE`, `THIRD_PARTY_LICENSES` and `source/` — where its source is, the patches and the build script — go into `libexec/axe` with it; keep them there. To move to a new AXe release, bump `AXE_TAG`/`AXE_COMMIT`, check that each patch still applies (or drop the ones upstream took), and reset `AXE_SIMTOOL_REVISION`.

## First-Time GitHub Setup

If the main GitHub repository does not exist yet:

```sh
gh auth login
gh repo create platacard/SimTool --public --source=. --remote=origin --push
```

If the Homebrew tap does not exist yet:

```sh
gh repo create platacard/homebrew-simtool --public
gh repo clone platacard/homebrew-simtool ../homebrew-simtool
```

If the tap already exists:

```sh
gh repo clone platacard/homebrew-simtool ../homebrew-simtool
```

## Release Flow

Choose a SemVer tag such as `v0.1.0`. One tag releases both the `simtool` binary
and the logger libraries apps link, so bump the one release number first and
commit it: `SimToolNetworkLogger.version` in
`NetworkLogger/Sources/SimToolNetworkLogger/SimToolNetworkLoggerVersion.swift`
(the binary reports the same number, `SimToolVersion.base`) and `version` / `url`
in `Formula/simtool.rb`. A test fails while the formula disagrees.

1. Check prerequisites:

```sh
export SIMTOOL_INTERNAL_DENYLIST=~/.config/simtool/internal-denylist
Scripts/check-release-prerequisites.sh
```

Besides the tools and GitHub access, this runs `Scripts/check-no-internal-refs.sh`:
a release publishes the tree as is, so it must not name anything internal to the
organization that publishes it — its apps, hosts, internal tools, issue keys,
people. Issue keys, home directories and email addresses are checked always. The
organization's own terms come from the file `SIMTOOL_INTERNAL_DENYLIST` points at
(one case-insensitive `grep -E` pattern per line); that list names the
organization, so it lives in private config, never in this repository. Set the
variable to `/dev/null` to release without one. The repository's own coordinates
(`$SIMTOOL_GITHUB_OWNER/$SIMTOOL_GITHUB_REPO` and the tap) are always allowed.

2. Package and smoke-test the binary:

```sh
Scripts/package-release.sh v0.1.0
```

This creates files under `.build/release-distribution/v0.1.0/`:

- `simtool-v0.1.0-macos-<arch>.tar.gz`
- `simtool-v0.1.0-macos-<arch>.tar.gz.sha256` — the archive's bare name, so
  `shasum -a 256 -c` works wherever both are downloaded
- `simtool-v0.1.0-macos-<arch>.dSYM.zip` — the debug symbols of the binary
- `release-notes.md`

The binary in the archive is stripped of its local symbols (`strip -x`, about
half its size) and signed again; its dSYM is made before the strip. The script
fails unless the two carry the same UUID, the dSYM turns a local function's
address back into its name, and the packaged binary answers `--help` and
the `doctor` tool (through `Scripts/mcp-call.sh`) and starts and stops `serve`
(asleep, on a simulator that is off).

A crash report of a release (`~/Library/Logs/DiagnosticReports/simtool-*.ips`)
names no SimTool function until it is symbolicated with that release's dSYM:
unzip it, check `dwarfdump --uuid simtool.dSYM` against the report's `simtool`
image UUID, then `atos -o simtool.dSYM/Contents/Resources/DWARF/simtool -arch
arm64 -l <load address> <address> …` with the image's load address and the
frame addresses from the report (or open the report in Console with the dSYM
beside it).

Before publishing, add what changed to `release-notes.md`: the `Unreleased`
section of [`CHANGELOG.md`](../CHANGELOG.md), under «What's new since vX». In
the release commit, rename that section to the version.

3. Publish the GitHub Release:

```sh
Scripts/publish-release.sh v0.1.0
```

Use `--dry-run` to inspect actions without publishing. Use `--update-existing` only when intentionally replacing release assets.

The tag's tagger is the GitHub account that publishes, at its noreply address
(`<id>+<login>@users.noreply.github.com`), whatever the local git identity is:
a work address in `git config` would otherwise go public with the tag. Set
`SIMTOOL_RELEASE_NAME` and `SIMTOOL_RELEASE_EMAIL` to tag as someone else; the
dry run says who it will be.

4. Generate and publish the Homebrew formula:

```sh
Scripts/update-homebrew-formula.sh v0.1.0 --tap-path ../homebrew-simtool --commit --push
```

The generated formula downloads the exact GitHub Release archive and verifies its SHA-256 checksum.

## User Installation

Homebrew, or mise straight from the GitHub Release (`mise use
github:platacard/SimTool@<version>`; see [install.md](install.md)):

```sh
brew tap platacard/simtool
brew trust platacard/simtool   # recent Homebrew requires trusting a third-party tap before install
brew install simtool
simtool --version
```

Upgrade:

```sh
brew update
brew upgrade simtool
```

Uninstall:

```sh
brew uninstall simtool
```

Source fallback:

```sh
swift build --package-path Tool
swift run --package-path Tool simtool --version
```

## Validation

Before publishing a real release, run:

```sh
Scripts/check-no-internal-refs.sh
swift test
swift test --package-path Tool
swift build --package-path Tool -c release --product simtool
Scripts/package-release.sh v0.0.0
```

`package-release.sh` unpacks the archive and smoke-tests the binary in it: it calls the `doctor` tool
through `Scripts/mcp-call.sh` (`Scripts/mcp-call.sh "$UNPACK_DIR/bin/simtool" doctor '{}'`) and looks for SimTool's own AXe
in the answer. The same call checks a download by hand:
`Scripts/mcp-call.sh "./bin/simtool" doctor '{}'`.

If a tap clone is available, validate the generated formula:

```sh
Scripts/update-homebrew-formula.sh v0.0.0 --tap-path ../homebrew-simtool
brew install --formula ../homebrew-simtool/Formula/simtool.rb
brew test simtool
```

Use a real published version for public formula validation because Homebrew formula URLs must point at reachable release assets.

## Rollback

If a release is invalid:

1. Delete or mark the GitHub Release as superseded:

```sh
gh release delete v0.1.0 --repo platacard/SimTool --cleanup-tag
```

2. Revert the Homebrew tap formula commit:

```sh
git -C ../homebrew-simtool revert HEAD
(cd ../homebrew-simtool && git push)
```

3. Publish a fixed version with a new tag.
