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

`simtool serve` (and `simtool run`) is then in **proxy mode** for the apps it
launches:

- each launch gets `SIMTOOL_PROXY_URL=http://<launch>:<token>@127.0.0.1:<port>`
  and `SIMTOOL_NETWORK_LOGGER=0`: the proxy logs the app's calls, the network
  logger in the app stays off whatever its version, so nothing is shown twice
  (a logger that reports anyway from a launch in proxy mode is not heard);
- the user name of that URL is the launch: the proxy hands it back with every
  event, so a call is the app's and its launch's without the app saying so;
- the token is the server's, new each time it starts; without it the proxy
  answers 407. It listens on 127.0.0.1 only, and this Mac's loopback is not a
  destination.

`serve --no-intercept`, or a config without `network.intercept`, turns proxy
mode off: the app is launched with its own network logger, as before.

`simtool test run` launches its app the same way when its server is in proxy
mode; the test's network evidence is the proxy's.

## What is decrypted

Only the listed hosts, on any port. For each connection to one of them the
proxy reads the app's TLS ClientHello, opens TLS to the backend itself — with
the app's own protocol offer and this Mac's normal certificate checks, its
keychain included; nothing turns them off — and answers the app with a
certificate for that host from **SimTool's interception authority** and the
protocol the backend chose.

- **HTTP/2** (gRPC, Connect, HTTP/2 requests) is decrypted and logged.
- **HTTP/1.1** — a WebSocket, a plain HTTPS request — goes through as it is
  for now: the proxy steps back before it answered the app, and replays the
  app's ClientHello to the backend byte for byte.
- A backend whose TLS fails from this Mac goes through as it is the same way;
  the app sees what it would see without the proxy. The log names the reason.

Every other host — analytics, crash reporters, CDNs — goes through as it is,
so their certificate pinning is never in the way.

### When the app refuses the certificate

An app that pins its certificates, or a device that does not trust the
interception authority, refuses the proxy's certificate. The proxy logs it
once (a `tls` row: "the app did not trust SimTool's interception authority for
…"), takes the host off decryption and lets every later connection to it
through as it is, so the app keeps working without a log of that host. The
Network tab and `simtool proxy` say so. `simtool proxy reset <host>` (or a
restart of the server) tries it again.

## The interception authority

It is not the network door's authority, which may vouch only for local names
and private addresses. This one may vouch only for the listed hosts: its name
constraints are their domains, so a copy of its key could not impersonate any
other site to a device that trusts it. It lives in
`~/Library/Application Support/SimTool/network/interception/` (moved with
`SIMTOOL_NETWORK_HOME`), its key readable by you alone, and is valid two
years; each host's certificate is issued on first use (397 days) and kept.
A list that grows past what it covers makes a new one; `simtool proxy ca`
lists them, `--prune` removes all but the one in use.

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
`tls` row.

- **Bodies** without schemas are shown as their numbered fields
  (`{"1": "abc", "2": {"1": 5}}`); compressed bodies (`grpc-encoding: gzip`,
  `content-encoding: gzip`/`deflate`) are unpacked for the log only — what goes
  on is never changed. A short answer keeps its bytes
  (`rawMetadata.responseBase64`).
- **Secrets**: headers, metadata, URL query parameters and body members named
  like a secret (`authorization`, `…token…`, `…secret…`, `password`, `api-key`
  and the project's `network.redact.keys`) are hidden before anything is kept;
  `network.redact.bodies: false` leaves bodies as they are.
- **Timing** is measured on the Mac (`rawMetadata.timing`): `upstreamMs`, the
  backend's part, `proxyMs` the rest, and for the first call on a connection
  `connectMs`, `upstreamTLSMs`, `clientTLSMs` and `leafMs`. The app also waits
  for the link between it and the Mac — nothing on a simulator, the Wi-Fi on a
  device.
- **What the app answers itself** — a mock of its own, a cache, a request it
  never sends — never reaches the proxy and is not in the Network tab; the
  app's OSLog in the Logs tab is where it shows.

`network.previewBytes` sets how much of a rendered body is kept (16 KB by
default).

## Network conditions

`simtool network condition` holds the app's traffic to the proxy to the
condition, as it holds traffic to the backends; SimTool's loggers on loopback
stay untouched.

## Checking it

`simtool proxy` shows what the running server's proxy decrypts, every host it
saw and how (`mitm`, `blind`, `degraded`), and what went wrong — an app that
launched and never went through it, a host it gave up on. `GET /api/v1/proxy`
answers the same ([HTTP API](http-api.md#simtools-proxy)).
