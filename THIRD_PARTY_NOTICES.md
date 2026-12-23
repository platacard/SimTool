# Third-Party Notices

## serve-sim

This project includes code adapted from `EvanBacon/serve-sim`:

https://github.com/EvanBacon/serve-sim

The adapted code is used in SimTool's simulator streaming pipeline, including
direct SimulatorKit framebuffer capture, VideoToolbox H.264 encoding, AVCC
chunk framing, MJPEG fallback encoding, and browser-side AVCC demux/decoding
logic.

SimTool's iPhone Duo support adapts serve-sim's foldable work (at commit
`a30d70a`): choosing the framebuffer to stream from the device type's own
screen sizes (`Tool/Sources/SimToolStream/FramebufferSurfaceSelector.swift`),
each panel's own Indigo touch target (`0x40000000 | screen number`), and the
guest helper that folds the device through a virtual HID hinge
(`Tool/Sources/SimToolCore/SimulatorFold.swift`, from `SimDuoHID/main.m`), and
the 3D preview — loading the device model, scrubbing its fold clip, texturing
its screens and projecting them (`Tool/Sources/SimToolStream/Duo3DRenderer.swift`,
from `DuoRenderer.swift` and `DuoScreenProjection.swift`) and mapping a click
back onto the panel (`pointOnDuoScreen` in `web/js/logic.js`, from
`client/utils/duo-projection.ts`). The 3D preview renders Xcode's own device
model from the user's Xcode at run time; no Apple asset, material table or
private lighting is copied or used.
Facts learned from serve-sim — the panels' sizes and names — are used as facts.

The simulator's debug and accessibility controls (`SimulatorSettings.swift`,
`SimulatorAccessibility.swift`, `SimulatorPermissions.swift`, and the `cadebug`,
`memwarn` and `orient` commands of the HID helper) are SimTool's own code. Facts
pointed to by serve-sim and checked on the iOS 26.4 runtime are used as facts:
the libAccessibility setter names, UIKit's Liquid Glass
preference and its notification, BiometricKit's simulator notifications, and
where SpringBoard keeps notification permission. The layout of the
device-orientation GraphicsServices event is the one facebook/idb (MIT)
documents.

The simulated camera (`SimulatorCamera.swift`, the library it builds and loads
into an app, and `MacCameraFeed.swift`) is SimTool's own code. The approach —
a library inserted at launch that answers AVFoundation's camera with a picture
the host provides — is the one serve-sim takes; no serve-sim code is used.

`serve-sim` is licensed under the Apache License, Version 2.0. Copyright
belongs to the original contributors. Modified portions are used under the
terms of Apache-2.0.

## simslim

The `device_slim` tool (`Tool/Sources/SimToolCore/SimulatorSlimming.swift`) is
SimTool's own code. Its catalog of simulator services — the launchd labels by
category, what each category's absence breaks, the services kept on because
turning them off wedges a simulator — and the place CoreSimulator keeps a
simulator's list of disabled jobs follow `MobAI-App/simslim`, licensed under
the MIT License:

https://github.com/MobAI-App/simslim

## SwiftNIO

SimTool's proxy (`Tool/Sources/SimToolProxy`) is built on SwiftNIO, provided
by Apple and licensed under the Apache License, Version 2.0:

- swift-nio — https://github.com/apple/swift-nio
- swift-nio-ssl — https://github.com/apple/swift-nio-ssl
- swift-nio-http2 — https://github.com/apple/swift-nio-http2

swift-nio-ssl includes BoringSSL, by Google, licensed under the OpenSSL and
ISC licenses (see its `LICENSE` file). SwiftNIO depends on swift-atomics,
swift-collections and swift-system (Apple, Apache License 2.0) and swift-log
(Apple, Apache License 2.0).

## MCP Swift SDK

`simtool mcp` is built on the Model Context Protocol's Swift SDK, Copyright (c)
2024-2025 Model Context Protocol a Series of LF Projects, LLC. It is moving from
the MIT License to the Apache License, Version 2.0, and is under both meanwhile
(see its `LICENSE` file):

https://github.com/modelcontextprotocol/swift-sdk

It brings swift-crypto and swift-asn1 (Apple, Apache License 2.0), and uses
swift-log, swift-system and SwiftNIO, above, and Yams, below.

## Yams

SimTool reads YAML with Yams, Copyright (c) 2016 JP Simard, licensed under the
MIT License. It includes LibYAML, under the MIT License too:

https://github.com/jpsim/Yams

## Centrifugo protocol

SimTool's proxy reads and writes Centrifugo's client protocol with the
descriptor of `client.proto` from https://github.com/centrifugal/protocol
(tag v0.23.1), Copyright (c) 2023 Centrifugal Labs LTD, licensed under the MIT
License. The file and its licence are in `Vendor/Centrifugo`; the descriptor
built from it is embedded in `Tool/Sources/SimToolProxy/Centrifugo`.

## Swifter

Swifter is provided by HTTPSwift and licensed under the MIT License:

https://github.com/httpswift/swifter

## Swift Argument Parser

Swift Argument Parser is provided by Apple and licensed under the Apache
License, Version 2.0:

https://github.com/apple/swift-argument-parser

## AXe

A release of SimTool carries [AXe](https://github.com/cameroncooke/AXe) by Cameron
Cooke, in `libexec/axe`, which SimTool runs as a program of its own for the
accessibility tree, typing and buttons, and physical iPhones and iPads. AXe is
licensed under the GNU General Public License, version 3; it is distributed
beside SimTool, not combined with it, and SimTool's own code stays under the
Apache License 2.0.

SimTool's AXe is AXe's release pinned in `Vendor/AXe/axe.env` with the patches
in `Vendor/AXe/patches` applied (they are under AXe's licence), built by
`Scripts/build-axe.sh`. The archive carries AXe's `LICENSE`,
`THIRD_PARTY_LICENSES` and, in `libexec/axe/source`, where its source is, the
patches and the build script. See `Vendor/AXe/README.md`.
