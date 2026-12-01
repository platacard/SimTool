#!/usr/bin/env bash
# Builds the AXe SimTool ships: upstream AXe at the release Vendor/AXe/axe.env pins, with the patches in
# Vendor/AXe/patches applied, for one architecture, signed ad hoc. Prints the directory that holds it:
# axe, Frameworks/, AXe_AXe.bundle, AXe's licences and source/ — where its source is and how it was built.
#
#   Scripts/build-axe.sh [--arch arm64|x86_64] [--output <dir>]
#
# A build is kept under .build/axe (SIMTOOL_AXE_CACHE) and reused while the pin, the patches, the
# architecture and Xcode stay the same. A first build takes several minutes: AXe's IDB frameworks are
# built with xcodebuild. It needs git, Xcode and the network (AXe's source, XcodeGen, Swift packages).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VENDOR_DIR="$REPO_ROOT/Vendor/AXe"
# shellcheck source=../Vendor/AXe/axe.env
source "$VENDOR_DIR/axe.env"

ARCH="$(uname -m)"
OUTPUT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) ARCH="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    *) echo "Usage: $0 [--arch arm64|x86_64] [--output <dir>]" >&2; exit 1 ;;
  esac
done

log() { echo "build-axe: $*" >&2; }
fail() { log "$*"; exit 1; }

CACHE="${SIMTOOL_AXE_CACHE:-$REPO_ROOT/.build/axe}"
VERSION="${AXE_TAG#v}-simtool.${AXE_SIMTOOL_REVISION}"
OUTPUT="${OUTPUT:-$CACHE/$VERSION-$ARCH}"
mkdir -p "$CACHE"
CACHE="$(cd "$CACHE" && pwd)"

patches=("$VENDOR_DIR"/patches/*.patch)
fingerprint="$({ cat "$VENDOR_DIR/axe.env" "${patches[@]}" "$0"; echo "$ARCH"; xcodebuild -version; } | shasum -a 256 | cut -d' ' -f1)"
if [[ -x "$OUTPUT/axe" && -f "$OUTPUT/source/.fingerprint" && "$(cat "$OUTPUT/source/.fingerprint")" == "$fingerprint" ]]; then
  log "AXe $VERSION for $ARCH is built: $OUTPUT"
  echo "$OUTPUT"
  exit 0
fi

# XcodeGen, which AXe's build uses to generate its IDB frameworks' project.
XCODEGEN_DIR="$CACHE/xcodegen-$XCODEGEN_VERSION"
if [[ ! -x "$XCODEGEN_DIR/xcodegen/bin/xcodegen" ]]; then
  log "fetching XcodeGen $XCODEGEN_VERSION"
  rm -rf "$XCODEGEN_DIR" && mkdir -p "$XCODEGEN_DIR"
  curl -fsSL -o "$XCODEGEN_DIR/xcodegen.zip" \
    "https://github.com/yonaskolb/XcodeGen/releases/download/$XCODEGEN_VERSION/xcodegen.zip"
  echo "$XCODEGEN_SHA256  $XCODEGEN_DIR/xcodegen.zip" | shasum -a 256 -c - >&2 || fail "XcodeGen's checksum does not match"
  unzip -q "$XCODEGEN_DIR/xcodegen.zip" -d "$XCODEGEN_DIR"
fi
export PATH="$XCODEGEN_DIR/xcodegen/bin:$PATH"

# AXe's source at the pinned commit: what a build needs, without its demos, apps and videos.
SRC="$CACHE/src-$AXE_TAG"
if [[ ! -d "$SRC/.git" ]]; then
  log "fetching AXe $AXE_TAG"
  git clone -q --filter=blob:none --no-checkout --depth 1 --branch "$AXE_TAG" "$AXE_REPOSITORY" "$SRC" >&2
  git -C "$SRC" sparse-checkout set Sources Packages Plugins scripts Tests
fi
git -C "$SRC" ls-files -z | xargs -0 git -C "$SRC" update-index --no-assume-unchanged
git -C "$SRC" reset -q --hard "$AXE_COMMIT" || fail "AXe $AXE_TAG is not at $AXE_COMMIT"
[[ "$(git -C "$SRC" rev-parse HEAD)" == "$AXE_COMMIT" ]] || fail "AXe $AXE_TAG is not at $AXE_COMMIT"
# A clean tree but the build products, so an earlier build's frameworks are reused when current.
git -C "$SRC" clean -fdq -e build_products -e build_derived_data -e .build
for patch in "${patches[@]}"; do
  log "applying $(basename "$patch")"
  git -C "$SRC" apply "$patch" || fail "$(basename "$patch") does not apply to AXe $AXE_TAG"
done
# AXe names its version with `git describe --tags --dirty` (its build drops AXE_VERSION on the way):
# in this clone alone, the patched tree is tagged for what it is, and its patched files read as clean.
for tag in $(git -C "$SRC" tag -l); do git -C "$SRC" tag -d "$tag" >/dev/null; done
git -C "$SRC" tag "v$VERSION" "$AXE_COMMIT"
git -C "$SRC" diff --name-only -z | xargs -0 git -C "$SRC" update-index --assume-unchanged

# AXe's own build: its IDB frameworks, then the executable, for this architecture only.
log "building AXe $VERSION for $ARCH"
(
  cd "$SRC"
  export AXE_BUILD_ARCHS="$ARCH" AXE_VERSION="$VERSION"
  export BUILD_OUTPUT_DIR="$SRC/build_products" DERIVED_DATA_PATH="$SRC/build_derived_data"
  scripts/build.sh frameworks-if-needed
  scripts/build.sh executable
) >&2

STAGE="$OUTPUT.partial"
rm -rf "$STAGE" && mkdir -p "$STAGE/source/patches"
cp "$SRC/build_products/axe" "$STAGE/axe"
cp -R "$SRC/build_products/Frameworks" "$SRC/build_products/AXe_AXe.bundle" "$STAGE/"
cp "$SRC/LICENSE" "$STAGE/LICENSE"
cp "$SRC/THIRD_PARTY_LICENSES" "$STAGE/THIRD_PARTY_LICENSES"
cp "${patches[@]}" "$STAGE/source/patches/"
cp "$VENDOR_DIR/axe.env" "$0" "$STAGE/source/"
cat > "$STAGE/source/README.md" <<EOF
# AXe $VERSION

This is AXe ($AXE_REPOSITORY) at its release $AXE_TAG, commit $AXE_COMMIT, with the patches
in \`patches/\` applied, built for $ARCH by \`build-axe.sh\` with the settings in \`axe.env\`.
AXe is free software under the GNU General Public License, version 3 (\`../LICENSE\`); the libraries it includes are listed in \`../THIRD_PARTY_LICENSES\`.

Its source is AXe's at that commit, from the repository above, and the patches here. SimTool runs
it as a program of its own.
EOF
echo "$fingerprint" > "$STAGE/source/.fingerprint"

# Signed ad hoc, innermost first: every Mach-O on Apple silicon needs a signature.
for framework in "$STAGE"/Frameworks/*.framework; do
  codesign --force --sign - "$framework" >&2
done
codesign --force --sign - "$STAGE/AXe_AXe.bundle" >&2
codesign --force --sign - "$STAGE/axe" >&2

said="$("$STAGE/axe" --version 2>&1)" || fail "the built AXe does not run: $said"
log "built AXe $said"
rm -rf "$OUTPUT" && mv "$STAGE" "$OUTPUT"
echo "$OUTPUT"
