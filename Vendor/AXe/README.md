# SimTool's AXe

SimTool drives the accessibility tree, typing and buttons, and every physical iPhone or iPad
through [AXe](https://github.com/cameroncooke/AXe). A release of SimTool carries its own: AXe's
release that [`axe.env`](axe.env) pins, with the patches here applied, built by
[`Scripts/build-axe.sh`](../../Scripts/build-axe.sh) and packaged in the archive's `libexec/axe`.
SimTool runs it ahead of any `axe` in PATH; `SIMTOOL_AXE` names another, and `simtool doctor`
says which one runs.

## The patches

- [`0001-device-tunnel-interface.patch`](patches/0001-device-tunnel-interface.patch) — a device
  on Wi-Fi. CoreDevice names the tunnel to a device by its address alone. Over a cable the
  tunnel's `utun` also has a plain route; over Wi-Fi it has only one bound to the interface, so
  AXe's connection fails with `No route to host` while `devicectl` works. The patch dials an
  unscoped unique-local tunnel address through the `utun` holding the Mac's end of the tunnel
  (the same /64), with tests.
- [`0002-framework-products-in-derived-data.patch`](patches/0002-framework-products-in-derived-data.patch) —
  AXe's build of its IDB frameworks puts its products where its install step looks for them
  (`SYMROOT`/`OBJROOT` under its derived data), whatever Xcode's own build-location settings
  are on the Mac that builds it.

Both are AXe's to take; once a release of AXe carries one, drop it here.

## Building it

```sh
Scripts/build-axe.sh                 # for this Mac's architecture; prints where the build is
SIMTOOL_AXE="$(Scripts/build-axe.sh)/axe" swift run --package-path Tool simtool doctor
```

The build is kept in `.build/axe` and reused while the pin, the patches, the architecture and
Xcode stay the same. A first build takes several minutes and needs the network: AXe's source,
XcodeGen (checked against `XCODEGEN_SHA256`) and AXe's Swift packages. It reports its version as
`<AXe's release>-simtool.<AXE_SIMTOOL_REVISION>`, signed ad hoc.

To move to a new AXe release: set `AXE_TAG` and `AXE_COMMIT`, check that each patch still applies,
drop the ones upstream took, and reset `AXE_SIMTOOL_REVISION` to 1. Bump the revision whenever a
patch changes.

## Licence

AXe is free software under the GNU General Public License, version 3. The patches here modify
AXe and are under the same licence. SimTool — under the Apache License 2.0 — runs AXe as a
separate program and is distributed beside it, not combined with it. A release carries AXe's
`LICENSE` and `THIRD_PARTY_LICENSES` in `libexec/axe`, and in `libexec/axe/source` where its
source is: AXe's repository at the pinned commit, these patches, and the build script.
