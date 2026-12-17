# The network logger SDK

`SimToolNetworkLogger` is the library an app embeds — in its Debug build, or
behind whatever keeps it out of a release — to show its traffic in the
**Network** tab. It needs iOS 17 (macOS 14), as `SimToolStateLogger` does. It reports any network, in two shapes:

- a **call**: one request, one answer — an HTTP request, a unary gRPC call, a
  GraphQL operation, a request over the app's own socket protocol;
- a **stream session**: one long-lived connection and what happens on it — a
  WebSocket, server-sent events, a streaming gRPC call, MQTT, a raw socket.

A protocol is a name. `http`, `grpc` and `websocket` are SimTool's own; any
other — `sse`, `mqtt`, `graphql` — is listed, filtered and searched as the app
named it.

```swift
import SimToolNetworkLogger

// Once, at startup: nil unless SimTool armed the app (see How SimTool arms it).
let logger = SimToolNetworkLogger.resolved()

// URLSession: every call made through the configuration is captured.
logger?.instrument(configuration)

// A call of any protocol, from the app's own network layer.
let call = logger?.startCall("graphql", method: "query Feed", url: endpoint, body: .data(requestBody))
call?.finish(status: "OK", body: .data(responseBody))         // or finish(error: error)

// An HTTP layer of the app's own.
let http = logger?.startHTTPCall(request)
http?.finish(response: response, body: data, error: error)

// gRPC, from a client interceptor.
let grpc = logger?.startGRPCCall(service: "pkg.Service", method: "Get", requestMessagePreview: requestText)
await grpc?.finish(statusCode: "0", responseMessagePreview: responseText)

// One stream session per connection object, kept across its reconnects.
let chat = logger?.startStream(.websocket, url: socketURL, subprotocol: "chat-v2", headers: handshakeHeaders)
chat?.connecting()
chat?.connected()
chat?.subscribed("chat:123")
chat?.received(.text(json), channel: "chat:123", kind: "publication")
chat?.sent(.text(json), channel: "chat:123")
chat?.disconnected(code: 1000, reason: "bye")                 // or failed(error)
```

- **`URLSessionWebSocketTask`**: `startStream(webSocket: task)` takes the task's
  URL, subprotocol and headers; `sent(webSocket:)`, `received(webSocket:)` and
  `disconnected(closeCode:reason:)` take what the task and its delegate hand
  back.
- **A streaming gRPC call**: `startGRPCStream(service:method:authority:)`, each
  message with `sent` or `received`, the end with `disconnected(code:reason:)`
  and its status code, or `failed`.
- **Anything else on a stream** — a ping, a protocol's own lifecycle — goes
  through `record(_:direction:channel:payload:code:reason:metadata:error:)`.
  An event with a `direction` is a message; one without belongs to the
  connection's or a channel's lifecycle.
- **A payload** is `.data(bytes)` — read as text when it is UTF-8, kept as
  base64 when not — `.text(string)`, or `.rendered(text, byteCount:)`: a
  readable rendering of a binary message, such as protobuf's text format, with
  its size on the wire.

Every call returns at once and never throws, so it is safe from any thread and
from synchronous delegate callbacks. Events reach SimTool in the order they
happened, on the logger's own task, and never affect the app's networking;
`await logger.flush()` waits for them. Headers, metadata and URL query
parameters whose names look secret (`authorization`, `cookie`, `…token…`,
`…secret…`, `api-key`, `password`) are redacted on the device. Bodies and
payloads are kept as a bounded preview (2 KB by default) when
`captureBodyPreviews` is on, as it is for a logger SimTool armed. Without
SimTool's proxy, mock rules answer the calls an app's interceptor asks
`MockStore` about (polled by `MockRulePoller`, deprecated) — unary gRPC only.
With the proxy no interceptor is needed: it logs every call it decrypts and
answers mock rules on the wire, unary and streaming gRPC, HTTP and
WebSockets ([SimTool's proxy](proxy.md)). That is the way to go for a new
app; the logger stays for what the proxy cannot see.

## How SimTool arms it

`app_launch` (with the project's server running), the viewer's Launch and
`simtool serve --app <bundle-id>` arm the logger for the app
they launch, pointed at their server ([Project config](project-config.md)).

`SimToolNetworkLogger.makeFromEnvironment()` reads `SIMTOOL_NETWORK_LOGGER` and
`SIMTOOL_SERVER_URL` for you, returning `nil` (no capture) unless the logger is
enabled. For simulator development prefer `SimToolNetworkLogger.resolved()`: it
behaves like `makeFromEnvironment()` but, **only in the iOS Simulator**, also
self-activates from an on-device marker it persists the first time SimTool arms
it. That keeps network events flowing after you fully kill and relaunch the app
outside SimTool — by tapping its icon or running from Xcode — where the
`SIMTOOL_*` environment is gone. It is hard-gated to the simulator, so device,
TestFlight, and App Store builds never auto-enable, and an explicit
`SIMTOOL_NETWORK_LOGGER=0` opts a run out. To arm it by hand, launch the app with
`--env SIMTOOL_NETWORK_LOGGER=1 --env SIMTOOL_SERVER_URL=…` (see
[Installing and launching apps](app-launch.md)).

## SimTool's proxy instead

A project that names its backend hosts in `network.intercept` gets its app's
calls from SimTool's proxy instead ([SimTool's proxy](proxy.md)): no
interceptor, any protocol on HTTP/2, the app's network layer untouched. The app
calls `SimToolProxy.routeConnections()` once at its start, in the simulator as
on a device, and SimTool launches it with `SIMTOOL_NETWORK_LOGGER=0` — the
logger stays off, whatever its version, and the calls are not shown twice. The
logger is still the way to report what the proxy cannot see: a protocol over
Bluetooth or a local socket, a call the app answers itself.

## On a physical device

On an iPhone or iPad SimTool launches from `serve --device <device> --network`,
the logger is armed with the server's address on the network, not the
device's own loopback; the device has to trust SimTool's certificate
([physical devices](physical-devices.md#your-app-on-the-device)).

The same launch carries `SIMTOOL_PROXY_URL`: a proxy through the Mac, so the
app reaches backends the Mac reaches — over its VPN — without one on the
device. In proxy mode the same route is how the app's calls are decrypted and
logged, in the simulator too, where the proxy is on the Mac's loopback. `SimToolProxy` routes the app's Network.framework connections through
it — URLSession, and SwiftNIO on Network.framework (gRPC, Connect) — once,
before the first connection:

```swift
import SimToolNetworkLogger

// At startup, in debug builds. Without SIMTOOL_PROXY_URL it does nothing.
SimToolProxy.routeConnections(
    excluding: ["cdn.example.com"],   // hosts the app reaches directly, if any
    log: { logger.info("\($0)") }     // where the app logs
)
```

`only:` routes just the hosts it names instead. SimTool's own server is always
reached directly. The route is the process's: it holds for every connection
opened after the call.

## One release for SimTool and the app

An app that links `SimToolNetworkLogger` or `SimToolStateLogger` talks to SimTool's
server, so pin the package to the release SimTool is — with a mise pin,
the same number in both places:

```swift
.package(url: "https://github.com/platacard/SimTool.git", exact: "1.4.2"),
```

The network logger reports its release to the server with every event batch
and mock poll. When its major or minor differs from SimTool's, the `doctor` tool
(the `network logger` row, while a server for the project runs) and the
viewer's **Network** tab say so — "The app links SimToolNetworkLogger 1.0, SimTool
is 1.1" — and `GET /api/v1/mocks/ack` carries the report as `logger`.
Loggers before 1.0 report nothing and read as older.

## In the viewer

The viewer's **Network** tab shows what the app reports — calls as rows, each
stream session as one row with its messages — see
[The Network and Logs tabs](usage.md#the-network-and-logs-tabs).
