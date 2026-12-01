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
- [`0003-touch-stream.patch`](patches/0003-touch-stream.patch) — `axe touch-stream`: a physical
  device's touches and keys as they happen, a line each on standard input (`down`/`move`/`up X Y
  [X2 Y2]`, `key`), each sent as it comes, where AXe's other commands send a gesture once it is
  whole. SimTool's server keeps one per device for the viewer's finger. The lease is held only
  while input comes; a finger held still is reported still (a point across and back every 15 ms —
  iOS keeps a scroll's speed through a pause without moves); lines that piled up behind a slow call
  (a lease opening) are played at the pace they came, a moment late. With it, the broker no longer
  reads the screen again for a move or a lift of a touch held on it, nor for a touch on a screen it
  read within the last second — one round trip to the device per move held a relayed finger behind.
- [`0004-device-sockets-without-nagle.patch`](patches/0004-device-sockets-without-nagle.patch) —
  `TCP_NODELAY` on AXe's connections to a device: each HID event is a small frame of its own.
- [`0005-device-metrics.patch`](patches/0005-device-metrics.patch) — `axe device-metrics`: what a
  physical device spends, a JSON line a second — the CPU load of the whole device, the GPU's
  utilization, the frames Core Animation put on the screen, the busiest processes (CPU, memory
  footprint, power score) and one app's share with Xcode's energy impact by cause — read through the
  device's Instruments hub (`com.apple.instruments.dtservicehub`) as Xcode's gauges read it: a DTX
  client of its own that opens channels, invokes selectors with arguments and reads replies and the
  hub's tap messages. The service directory keeps raw services that do not speak RemoteXPC — the hub
  is one. sysmontap is asked for five process attributes: asked for all of them, the hub and sysmond
  took a fifth and a sixth of a core on an iPhone Air; with five, under 3 % each. A device that sends
  nothing for six seconds (a phone on Wi-Fi that locked and dropped its tunnel) ends the command with
  `deviceSilent`. SimTool's server keeps one per device while its Performance tab is watched.

They are AXe's to take; once a release of AXe carries one, drop it here.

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
