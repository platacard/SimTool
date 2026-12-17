# SimTool's proxy: the app's traffic, decrypted

SimTool can show an app's calls without any code in the app's network layer:
its proxy decrypts the traffic to the hosts a project names and logs every
call and stream in the viewer's **Network** tab — gRPC, HTTP over HTTP/2, and
whatever else the app sends to them. Everything else the app reaches goes
through the proxy as it is, a tunnel logged by its host and size.

The app takes part with one call, at its start and in its debug build only —
the same call that routes an app on a physical device through the Mac:

```swift
#if DEBUG
import SimToolNetworkLogger

SimToolProxy.routeConnections(log: { logger.info("\($0)") })
#endif
```

Without `SIMTOOL_PROXY_URL` in its environment — a launch SimTool did not
make, a release build — the call does nothing.

## Turning it on

Name the hosts in the project's `.simtool/config.yml`:

```yaml
network:
  intercept: [api.example.com, "*.example.net"]   # exact names, or every name under a domain
```

`simtool serve` — the server `server_start` starts — is then in **proxy
mode** for the apps SimTool launches (`app_launch`, the viewer's Launch, test
runs):

- each launch gets `SIMTOOL_PROXY_URL=http://<launch>:<token>@127.0.0.1:<port>`
  and `SIMTOOL_NETWORK_LOGGER=0`: the proxy logs the app's calls, the network
  logger in the app stays off whatever its version, so nothing is shown twice
  (a logger that reports anyway from a launch in proxy mode is not heard);
- the user name of that URL is the launch: the proxy hands it back with every
  event, so a call is the app's and its launch's without the app saying so;
- the token is the server's, new each time it starts; without it the proxy
  answers 407. It listens on 127.0.0.1 only, and this Mac's loopback is not a
  destination.

Only the server's own simulator is given the interception authority: an
`app_launch` on another device (its `device`) goes without the proxy, with its
own network logger, and its answer says why.

`server_start` with `noIntercept` (`serve --no-intercept`), or a config without
`network.intercept`, turns proxy mode off: the app is launched with its own
network logger, as before. A server already running keeps its mode —
`server_stop` it first.

`test_run` launches its app the same way when its server is in proxy mode;
the test's network evidence is the proxy's.

## What is decrypted

Only the listed hosts, on any port. For each connection to one of them the
proxy reads the app's TLS ClientHello, opens TLS to the backend itself — with
the app's own protocol offer and this Mac's normal certificate checks, its
keychain included; nothing turns them off — and answers the app with a
certificate for that host from **SimTool's interception authority** and the
protocol the backend chose.

- **HTTP/2** (gRPC, Connect, HTTP/2 requests) is decrypted and logged.
- **HTTP/1.1** — plain HTTPS requests and WebSockets — is decrypted too: the
  app's requests go one by one to the backend's connection.
- Plain `http://` to a listed host is not TLS: it goes through as it is, a
  `tunnel` row ("not TLS: passed as it is"), its requests not in the log.
- A backend whose TLS fails from this Mac goes through as it is: the proxy
  steps back before it answered the app and replays the app's ClientHello to
  the backend byte for byte, so the app sees what it would see without the
  proxy. The log names the reason.

Every other host — analytics, crash reporters, CDNs — goes through as it is,
so their certificate pinning is never in the way.

### When the app refuses the certificate

An app that pins its certificates, or a device that does not trust the
interception authority, refuses the proxy's certificate. The proxy logs it
once (a `tls` row: "the app did not trust SimTool's interception authority for
…"), takes the host off decryption and lets every later connection to it
through as it is, so the app keeps working without a log of that host. The
Network tab and the `proxy` tool (`simtool mcp --all-tools`) say so. The `proxy` tool's action `reset`
with `hostName` (or a restart of the server) tries it again.

## The interception authority

It is not the network door's authority, which may vouch only for local names
and private addresses. This one may vouch only for the listed hosts: its name
constraints are their domains, so a copy of its key could not impersonate any
other site to a device that trusts it. It lives in
`~/Library/Application Support/SimTool/network/interception/` (moved with
`SIMTOOL_NETWORK_HOME`), its key readable by you alone, and is valid two
years; each host's certificate is issued on first use (397 days) and kept.
A list that grows past what it covers makes a new one; the `proxy` tool's
action `authority` lists them, `prune-authorities` removes all but the one in
use.

- **A simulator** is given it by the server, once per simulator
  (`simctl keychain <udid> add-root-cert`). simctl cannot take one root out
  again; `simctl keychain <udid> reset` clears the whole keychain, the apps'
  sign-ins with it.
- **A physical device** trusts it by hand, once: the page the network door
  shows over plain HTTP offers it beside SimTool's own certificate. Install it,
  then turn it on in Settings → General → About → Certificate Trust Settings.
  **Test devices only:** a trusted root holds for every app on the device, a
  release build of the same app included. Remove it in Settings → General →
  VPN & Device Management.

## On a physical device

`serve --device <iPhone> --network` gives the app the proxy through the
network door — `https://<launch>:<token>@<this Mac>:<port>`. The door checks
the token at its edge and hands each CONNECT to the same proxy on loopback,
which tunnels it — the app reaches what the Mac reaches, over its VPN — or, in
proxy mode, decrypts it. Without `network.intercept` it is a tunnel only, as it
always was ([physical devices](physical-devices.md#the-macs-network-vpn-included-for-the-app)).

## In the log

Calls are rows like a logger's: a gRPC call with its service, method,
metadata, status and trailers; an HTTP call with its URL, headers and status.
A gRPC call with a second message either way is a stream session — its
messages each way as they come, its end with the status. A connection that
went through as it is is a `tunnel` row; an app refusing the certificate, a
`tls` row. A connection the proxy could not set up is a `tunnel` row with an
error that says what it was waiting for — no address of the host answering
(the app gets `504`; `502` when they refuse, each address named), a backend
that takes the connection and never finishes TLS (closed after 10 seconds),
the app leaving first. Every row carries the backend's address the proxy
reached (`rawMetadata.address`): whether a host went over IPv6 or IPv4. On a
Mac whose VPN, or another network filter, holds IPv6 connections — the kernel
calls such a connect done on a socket that never connects — an IPv6 address
counts as one that did not answer, and the host is reached over IPv4 at once.

- **Bodies** without schemas are shown as their numbered fields
  (`{"1": "abc", "2": {"1": 5}}`); compressed bodies (`grpc-encoding: gzip`,
  `content-encoding: gzip`/`deflate`) are unpacked for the log only — what goes
  on is never changed. A short answer keeps its bytes
  (`rawMetadata.responseBase64`) — unless the log hides something in it: a
  hidden secret is not kept beside it in the clear.
- **Secrets**: headers, metadata, URL query parameters and body members named
  like a secret (`authorization`, `…token…`, `…secret…`, `password`, `api-key`
  and the project's `network.redact.keys`) are hidden before anything is kept;
  `network.redact.bodies: false` leaves bodies as they are.
- **Timing** is measured on the Mac (`rawMetadata.timing`): `upstreamMs`, the
  backend's part, `proxyMs` the rest, and for the first call on a connection
  `connectMs`, `upstreamTLSMs`, `clientTLSMs` and — when the host's
  certificate was issued for it, not reused — `leafMs`. The app also waits
  for the link between it and the Mac — nothing on a simulator, the Wi-Fi on a
  device.
- **Pictures**: a body that is a picture, told by its bytes (a static file
  often comes as `binary/octet-stream`), has an eye beside Copy in the Network
  tab that shows it; the proxy keeps the pictures of the latest calls whole
  (64 MB of them), so a large one shows though the log holds only its start.
  A link in a body that points straight to a picture has the eye too: the
  server fetches it from the Mac, so it is there for a viewer on the Mac
  only.
- **Sound and video**: a body that is sound or video, or a link in one
  straight to such a file, has the eye as well, and it plays in the same
  dialog. A GET's body the log holds only the start of plays from the call's
  own link, the server passing the player's ranges on to it from the Mac — a
  viewer on the Mac only, like a picture's link.
- **What the app answers itself** — a mock of its own, a cache, a request it
  never sends — never reaches the proxy and is not in the Network tab; the
  app's OSLog in the Logs tab is where it shows.

`network.previewBytes` sets how much of a rendered body is kept (16 KB by
default).

## Schemas

Messages are read through the project's protobuf schemas when it has them:
a call's body is then proto3 JSON — field names, enums by name, 64-bit
integers as strings, well-known types as their JSON — with its type in the
log (`rawMetadata.schema`). SimTool knows nothing of where the `.proto` files
are; the project's command does:

```yaml
network:
  protobuf:
    generate: "cd ~/src/protos && buf build --as-file-descriptor-set --exclude-source-info -o {output}"
    cacheKey: "git -C ~/src/protos rev-parse HEAD"
    descriptorSets: [build/contract.binpb]       # optional: ready-made sets too
```

- `generate` writes a FileDescriptorSet (`buf build --as-file-descriptor-set`,
  `protoc --include_imports --descriptor_set_out`, a Buf image, a file your
  CI built) to `{output}`. It runs in the project's directory with your `PATH`
  (Homebrew's added), in the background as the server starts, at most ten
  minutes; its output goes to SimTool's log.
- `cacheKey` prints the schemas' version — a commit, a pipeline id. The set is
  kept in `.simtool/cache/protobuf/` by that key and the command: the same key
  builds nothing. Without `cacheKey` it builds when nothing is cached, and on
  the `proxy` tool's action `refresh-schemas`.
- `descriptorSets` are read as they are, and again when the file changes.
- A build that fails leaves the last set that built in use (`stale`); without
  one the proxy shows numbered fields and refuses mock rules that need a
  schema, saying why. The `proxy` tool, `doctor` (`protobuf schemas`) and
  `GET /api/v1/proxy` say which it is.

The machine needs what the command needs — for buf, `buf` itself
(`brew install bufbuild/buf/buf`), the schemas' repository, and the first time
the network to the Buf Schema Registry for the dependencies it names.

### Sensitive fields by their option marks

A project whose schemas mark sensitive fields with custom options names them:

```yaml
network:
  redact:
    sensitiveOptions: [pkg.options.sensitive.field, pkg.options.sensitive.message, pkg.options.sensitive.method]
```

Each is the full name of an extension of `google.protobuf.FieldOptions`,
`MessageOptions` or `MethodOptions`. A field that carries the option (any
value) is `"<redacted>"` in the log — each element of a repeated field or map,
a message-typed field whole; a message type that carries it is
`"<redacted>"` wherever it appears; a method that carries it keeps no bodies
at all, only their sizes. A name the schemas do not declare is said as a
warning and hides nothing. Mock rules still match on the real values; only
the log, the viewer, "Copy as YAML mock" and a test's `network.jsonl` see
`"<redacted>"`. Without schemas the marks cannot be read: gRPC bodies are then
shown as numbered fields as they are, unless `network.redact.requireSchema:
true` keeps no gRPC bodies of the listed hosts at all.

## Mocks

In proxy mode the proxy answers the mock rules — `mock_set`,
`POST /api/v1/mocks` and a test's `mocks:` ([tests](tests.md#mocks-in-proxy-mode)).
A rule is matched as each request reaches the proxy, so it holds from the
moment it is posted; the app needs no code for it and its own poller is not
asked.

- **gRPC, unary**: a JSON `body` written through the method's schema, an
  `error` with its message and trailers, `bodyBase64` (the message's bytes, no
  schema needed), `passthrough` with a delay (the backend's own answer, held
  back) or with `requestHeaders` (the backend's own answer to a request whose
  metadata the rule changed — [below](#changing-the-request-on-its-way-to-the-backend)),
  `reset` (the stream cut off, as a failing network would).
- **HTTP**, over HTTP/2 and HTTP/1.1: by `host` and path (`method`),
  `httpMethod`, answered with `status`, `headers` and a body (JSON or
  `bodyBase64`), or with `passthrough` and a delay, or `reset`.
- A rule names its protocol with `protocol: grpc|http`; left out, it is HTTP
  when it gives a `status`, `headers` or an `httpMethod`, else gRPC — so a rule
  of `passthrough` or `reset` alone for an HTTP path needs `protocol: http`, and
  is taken with a warning saying so when its `method` is no gRPC method.
- A rule is checked as it is posted: a body that does not fit the response
  type of each method its `method` glob matches is refused with the path to
  the bad field — narrow the glob when it matches other versions of a service.
  A `host` the proxy does not decrypt is accepted with a warning.
- `skip` and `times` count for as long as the rule lives; `mock_list` and
  `GET /api/v1/mocks` show how many times each answered (`hits`).
- A mocked call is in the Network tab as the app got it, tagged **Mock**:
  "SimTool's proxy answered; the backend was not called".
- **What the app answers itself** — its own debug mocks, a cache, a call it
  blocks — never reaches the proxy, so no rule fires for it and a `strict:`
  rule makes the test `infra`; the app's OSLog is where such a call shows.

### Changing the request on its way to the backend

A `passthrough` rule can change the headers (gRPC: metadata) of the request it
lets through — to see what the backend answers another device model, locale or
flag than the app sends, with the backend's real answer and nothing to change
in the app:

```json
{"method": "*/GetFeatures", "passthrough": true,
 "requestHeaders": {"x-device-model": "iPhone 17 Pro"},
 "removeRequestHeaders": ["x-debug-flags"]}
```

- `requestHeaders` sets or replaces headers — an object, or `KEY=VALUE`
  entries in `mock_set` — and `removeRequestHeaders` drops them. Names compare
  case-insensitively: a header the rule sets replaces every value the app gave
  it and goes after the app's own; on HTTP/2 names go lowercase, on HTTP/1.1
  as the rule writes them. Only the request's headers change, never its body.
- The rule matches the request as the app sent it — `method`, `matchHost`,
  `matchHeader` (a header the rule changes included), `matchBody`,
  `httpMethod` — and `delay`, `skip` and `times` work as for any rule. The
  first rule that matches applies, so one rule carries every change for its
  requests.
- gRPC unary calls and streams, HTTP over HTTP/2 and HTTP/1.1. A stream's
  headers go once, when it opens: the rule applies to the streams opened
  after it is posted. Removing the rule (`mock_remove`, `mock_clear`)
  restores the app's own headers from the next request on, with no relaunch;
  a stream already open under it is the backend's and runs on to its end.
- A rule without `protocol` is a gRPC one, as any rule: `method: "*"` then
  rewrites every gRPC call — and no HTTP one, which takes a second rule with
  `protocol: http`.
- Refused as it is posted, with the path to the bad field: a pseudo-header
  (`:authority`, `:path`, …) and `host`, which are the request itself; the
  framing headers `content-length`, `te` and `transfer-encoding`; the
  connection's own (`connection`, `keep-alive`, `proxy-connection`,
  `upgrade`); an empty or malformed name, or a value with a line break; a
  header both set and dropped; and a rewrite without `passthrough` or beside
  `body`, `error`, `bodyBase64`, `reset` or `stream`, whose requests never
  reach the backend.

In the log the call is the request as it went to the backend, tagged **Mock**
with the rule's id, and `rawMetadata.rewrittenHeaders` names each header the
rule changed with the app's value and the one that went on —
`{"x-device-model": {"from": "iPhone Duo", "to": "iPhone 17 Pro"}}`, `null`
for a header the app did not send or the rule dropped; a stream says it at its
start (`connected`). A secret's values stay hidden there as in the headers
(`"<redacted>"`). `network_events` marks such a call `rewritten: true` in its
brief list.

### gRPC streams

A server stream or a bidirectional one (known from its method's descriptor;
without schemas, from a second message either way) is a session in the
Network tab: connected, each message each way as it passes, the end with its
status. While it is open SimTool can act on it with the `network_stream`
tool — its action `list` lists the open ones by session, as the Network tab
shows them:

- `inject` with `session` and `message: {…}` (or `bodyBase64`) puts a
  message into the app's side, written through the
  method's response type. It goes in between the backend's messages, never
  inside one: a message the backend is still sending is let through first.
- `end` with `session`, `status: unavailable`, `reason` (and `trailers`)
  ends the app's side with that status, as the backend would; the backend's
  side is cancelled.
- `reset` with `session` cuts the stream off, as a failing network would.

A message SimTool put in carries `"simtool": "injected"` in its event's
metadata; an end it made, `"simtool": "ended"` or `"reset"`.

A rule answers a stream step by step:

```yaml
mocks:
  - method: "*/WatchOrders"
    stream:
      - message: { id: "1", state: NEW }     # through the schema
        delay: 500                           # then a pause
      - bodyBase64: "CgEy"                   # or the message's bytes
      - end: { status: ok }                  # or `hold: true`: open until the rule goes
```

The backend is not called. A held stream takes `inject`, `end` and `reset`
like a live one, and ends with `unavailable` when its rule is removed — the
app then reconnects to the real backend.

### WebSockets and Centrifugo

A WebSocket to a listed host is a session in the Network tab: `connecting`
with the upgrade's headers (secrets hidden), `connected`, each message each
way (text, or bytes as base64), pings and pongs, the close with its code. The
upgrade reaches the backend without `Sec-WebSocket-Extensions`, so no
compression is agreed and every frame can be read; each frame is passed on
as it came, masked toward the backend.

A socket that speaks [Centrifugo](https://centrifugal.dev)'s client protocol
— the `centrifuge-protobuf` subprotocol, or a path named in
`network.websocket` (`[{path: "*/connection/websocket", decoder: centrifugo}]`,
for its JSON protocol) — is read as that protocol: `connect` and `connected`
(the client id, the server's version, its ping interval), `subscribing` and
`subscribed` (or `subscriptionError`) by channel with the offset and epoch,
each `publication` with its channel, data (the application's JSON as text)
and offset, `join`, `leave`, `disconnect`, and the empty commands and replies
that are its pings. Connect and subscribe tokens are hidden.

While a socket is open (`network_stream`'s action `list` lists it):

- `send` with `session` and `text` (or `bodyBase64`) puts a message into it,
  to the app — `toBackend: true` the other way — never inside a message still
  arriving in fragments;
- `publish` with `session`, `channel` and `message: {…}` (and `tags`) puts a
  publication into a Centrifugo channel, to the app,
  **without an offset**: the app's place in the channel's history does not
  move, so its recovery after a reconnect is not disturbed;
- `close` with `session`, `code: 3005` and `reason` sends the app a close
  frame with that code — Centrifugo's disconnect codes included — and
  closes the backend's side; what the app does with the code is its own;
- `drop` with `session` drops both connections without a close frame, as a failing network would: the app reconnects and, with
  Centrifugo, recovers from the real server.

Whatever `send` puts in, the app answers as the backend's, and the backend
sees that answer. A Centrifugo ping sent to the app (`bodyBase64: "AA=="`, an
empty reply) makes it pong a server that never pinged, and Centrifugo
disconnects it with 3501 `bad request` — a code its client does not reconnect
after, so the socket is gone until the app restarts. `publish`, `close` and
`drop` leave the protocol to the two ends.

A rule on the upgrade request answers it like any HTTP request: `status:
503` refuses the upgrade, `reset: true` cuts the connection off; the session
it opened ends with an `error` row that says why. SimTool
does not play a Centrifugo server: a socket's connect and subscriptions are
the real server's.

"Copy as YAML mock" on a call gives a rule that answers it the same way,
named by the method's full name: its JSON body with schemas (the values the
log hides left out, named in a comment to fill in), its bytes (`bodyBase64`)
without, an HTTP call by host, path and status, a call cut off without an
answer as `reset: true`.

## Network conditions

`network_condition` holds the app's traffic to the proxy to the condition, as it holds traffic to the backends; SimTool's loggers on loopback
stay untouched.

## Checking it

The `proxy` tool shows what the running server's proxy decrypts, every host
it saw and how (`mitm`, `blind`, `degraded`), and what went wrong — an app that
launched and never went through it, a host it gave up on. `GET /api/v1/proxy`
answers the same ([HTTP API](http-api.md#simtools-proxy)).
