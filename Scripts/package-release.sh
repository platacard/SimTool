#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/release-config.sh"

usage() {
  echo "Usage: $0 v<major>.<minor>.<patch>" >&2
}

if [[ $# -ne 1 ]]; then
  usage
  exit 1
fi

VERSION="$1"
simtool_validate_version "$VERSION"

for tool in swift xcrun xcodebuild git curl shasum tar ditto dsymutil strip codesign dwarfdump nm atos; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Missing required tool for packaging: $tool" >&2
    exit 1
  fi
done

cd "$REPO_ROOT"

ARCH="$(simtool_architecture)"
RELEASE_DIR="$(simtool_release_dir "$VERSION")"
STAGE_DIR="${RELEASE_DIR}/stage"
UNPACK_DIR="${RELEASE_DIR}/smoke-test"
ARCHIVE_PATH="$(simtool_archive_path "$VERSION" "$ARCH")"
CHECKSUM_PATH="$(simtool_checksum_path "$VERSION" "$ARCH")"
NOTES_PATH="$(simtool_release_notes_path "$VERSION")"
DSYM_ZIP_PATH="$(simtool_dsym_path "$VERSION" "$ARCH")"

rm -rf "$RELEASE_DIR"
mkdir -p "$STAGE_DIR/bin" "$UNPACK_DIR"

# The simtool CLI lives in the Tool/ subdirectory package (the repo root vends only
# the embeddable logger libraries).
#
# SIMTOOL_RELEASE is what makes the binary report the bare version: a build from a
# working tree reports `<version>-dev`, so a session recorded against a local build
# is never mistaken for one recorded against the published release.
swift build --package-path Tool -c release --product simtool -Xswiftc -DSIMTOOL_RELEASE
BUILT="$(swift build --package-path Tool -c release --product simtool -Xswiftc -DSIMTOOL_RELEASE --show-bin-path)/simtool"

# The binary ships stripped of its local symbols; its debug symbols go beside
# the archive as a dSYM, made before the strip while the binary still points
# to its debug information. A crash report is symbolicated with it.
DSYM_PATH="${RELEASE_DIR}/simtool.dSYM"
dsymutil "$BUILT" -o "$DSYM_PATH"
cp "$BUILT" "$STAGE_DIR/bin/simtool"
strip -x "$STAGE_DIR/bin/simtool"
# strip rewrites the file: sign it again, as the linker did, and check it —
# arm64 runs no binary whose signature does not hold.
codesign --force --sign - "$STAGE_DIR/bin/simtool"
codesign --verify "$STAGE_DIR/bin/simtool"
chmod 755 "$STAGE_DIR/bin/simtool"

BINARY_UUID="$(dwarfdump --uuid "$STAGE_DIR/bin/simtool" | awk '{print $2}')"
DSYM_UUID="$(dwarfdump --uuid "$DSYM_PATH" | awk '{print $2}')"
if [[ -z "$BINARY_UUID" || "$BINARY_UUID" != "$DSYM_UUID" ]]; then
  echo "The dSYM ($DSYM_UUID) is not the stripped binary's ($BINARY_UUID)" >&2
  exit 1
fi
# A local function's address, from the binary before the strip, reads back as
# its name from the dSYM.
# awk reads to the end: an early exit would cut nm's pipe, and pipefail would fail the release.
PROBE="$(nm "$BUILT" | awk '$2 == "t" && $3 ~ /SimToolCLI/ && !found { print $1; found = 1 }')"
if [[ -z "$PROBE" ]] || [[ "$(atos -o "$DSYM_PATH/Contents/Resources/DWARF/simtool" -arch "$ARCH" -l 0x100000000 "0x$PROBE")" == 0x* ]]; then
  echo "The dSYM does not symbolicate the binary's functions" >&2
  exit 1
fi
if [[ "$(nm "$STAGE_DIR/bin/simtool" | awk '$2 == "t"' | wc -l | tr -d ' ')" != "0" ]]; then
  echo "The packaged binary still carries local symbols" >&2
  exit 1
fi
(cd "$RELEASE_DIR" && COPYFILE_DISABLE=1 ditto -c -k --keepParent simtool.dSYM "$(basename "$DSYM_ZIP_PATH")")
if [[ -f README.md ]]; then
  cp README.md "$STAGE_DIR/README.md"
fi
for license in LICENSE LICENSE.md LICENSE.txt; do
  if [[ -f "$license" ]]; then
    cp "$license" "$STAGE_DIR/$license"
    break
  fi
done

# SimTool's own AXe (Vendor/AXe): AXe's release with SimTool's patches, built for this
# architecture, with its licence and where its source is. SimTool runs it from libexec/axe.
AXE_DIR="$("$SCRIPT_DIR/build-axe.sh" --arch "$ARCH")"
mkdir -p "$STAGE_DIR/libexec"
ditto "$AXE_DIR" "$STAGE_DIR/libexec/axe"
rm -f "$STAGE_DIR/libexec/axe/source/.fingerprint"
BUNDLED_AXE="$("$STAGE_DIR/libexec/axe/axe" --version)"

COPYFILE_DISABLE=1 tar -czf "$ARCHIVE_PATH" -C "$STAGE_DIR" .
# The checksum file is published next to the archive, so it names the archive
# alone: `shasum -a 256 -c` then works in whatever directory both were downloaded to.
(cd "$RELEASE_DIR" && shasum -a 256 "$(basename "$ARCHIVE_PATH")") > "$CHECKSUM_PATH"
(cd "$RELEASE_DIR" && shasum -a 256 -c "$(basename "$CHECKSUM_PATH")" >/dev/null)

tar -xzf "$ARCHIVE_PATH" -C "$UNPACK_DIR"
"$UNPACK_DIR/bin/simtool" --help >/dev/null
# The unpacked simtool runs the AXe beside it.
if ! DOCTOR="$(env -u SIMTOOL_AXE "$SCRIPT_DIR/mcp-call.sh" "$UNPACK_DIR/bin/simtool" doctor '{}')"; then
  echo "The packaged simtool's doctor did not answer" >&2
  exit 1
fi
grep -q "SimTool's own" <<<"$DOCTOR" || {
  echo "The packaged simtool does not find its own AXe in libexec/axe" >&2
  exit 1
}
# The stripped binary starts a server and stops it: the network stack (NIO,
# BoringSSL) and the server run as built.
SMOKE_PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
# A simulator that is off, served asleep: nothing is booted, and no simulator
# someone else uses is taken on.
SMOKE_DEVICE="$(xcrun simctl list devices available -j | python3 -c 'import json, sys; d = json.load(sys.stdin)["devices"]; print(next((x["udid"] for r in d.values() for x in r if x.get("state") == "Shutdown"), ""))')"
if [[ -n "$SMOKE_DEVICE" ]]; then
  "$UNPACK_DIR/bin/simtool" serve --device "$SMOKE_DEVICE" --port "$SMOKE_PORT" --asleep --no-reclaim > "$RELEASE_DIR/smoke-serve.log" 2>&1 &
  SMOKE_PID=$!
  for _ in $(seq 1 60); do
    curl -fsS "http://127.0.0.1:${SMOKE_PORT}/health" >/dev/null 2>&1 && break
    sleep 0.5
  done
  if ! curl -fsS "http://127.0.0.1:${SMOKE_PORT}/health" >/dev/null 2>&1; then
    kill "$SMOKE_PID" 2>/dev/null || true
    echo "The packaged simtool did not serve (see $RELEASE_DIR/smoke-serve.log)" >&2
    exit 1
  fi
  kill -INT "$SMOKE_PID"
  wait "$SMOKE_PID" 2>/dev/null || true
else
  echo "No simulator to smoke-test serve with: skipped" >&2
fi

cat > "$NOTES_PATH" <<EOF
# SimTool ${VERSION}

Install with Homebrew after the tap formula is published:

\`\`\`sh
brew tap ${SIMTOOL_TAP_OWNER}/${SIMTOOL_TAP_REPO#homebrew-}
brew trust ${SIMTOOL_TAP_OWNER}/${SIMTOOL_TAP_REPO#homebrew-}   # recent Homebrew requires trusting a third-party tap before install
brew install ${SIMTOOL_FORMULA_NAME}
\`\`\`

Then add it to your coding agent as an MCP server (\`.mcp.json\`):

\`\`\`json
{"mcpServers": {"simtool": {"command": "simtool", "args": ["mcp"]}}}
\`\`\`

The viewer, for people: \`simtool serve --web\`.

Tested on macOS ${SIMTOOL_MIN_MACOS}+ with ${SIMTOOL_TESTED_XCODE}.

Runtime prerequisites:
- Xcode or Command Line Tools with simulator support.
- Installed iOS simulator runtimes for simulator tools.

SimTool carries its own AXe (\`libexec/axe\`): AXe ${BUNDLED_AXE%%-simtool*} with SimTool's patches
(${BUNDLED_AXE}), which drives the accessibility tree, typing and buttons, and physical iPhones and
iPads. AXe is free software under the GNU GPL v3, a program of its own beside SimTool; its licence and
where its source is are in \`libexec/axe\` and \`Vendor/AXe\` of this release's source.

Archive: $(basename "$ARCHIVE_PATH")
SHA-256: $(cut -d ' ' -f 1 "$CHECKSUM_PATH")

The binary is stripped; its debug symbols are \`$(basename "$DSYM_ZIP_PATH")\` (UUID ${BINARY_UUID}),
for symbolicating a crash report (docs/release-distribution.md).

Verify a manual download: \`shasum -a 256 -c $(basename "$CHECKSUM_PATH")\` next to the archive.
EOF

echo "Archive: $ARCHIVE_PATH"
echo "dSYM: $DSYM_ZIP_PATH"
echo "Checksum: $CHECKSUM_PATH"
echo "Release notes: $NOTES_PATH"
echo "SHA-256: $(cut -d ' ' -f 1 "$CHECKSUM_PATH")"
