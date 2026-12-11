---
title: Use a WebSocket transport
description: Connect Ewe or Mist to beryl, read ConnectSeed request data, configure codecs, and tune heartbeats.
---

The examples use [Ewe](https://hexdocs.pm/ewe/) to serve HTTP and WebSockets;
if your application already runs on [Mist](https://hexdocs.pm/mist/), jump to
the [Mist setup](#mist). Both transports share the same beryl runtime,
configuration builders, authentication hooks, origin checks, connection limits,
and wire codecs.

## Add WebSocket upgrades

### Ewe

Use `beryl_ewe.handler` to combine WebSocket upgrades with regular HTTP
routing on a single Ewe listener. Ewe handles both HTTP/1 WebSocket upgrades
and HTTP/2 extended `CONNECT` requests, canceling open streams if the beryl
runtime stops:

```gleam
import beryl
import beryl/transport/server
import beryl_ewe
import ewe
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}

pub fn start_ewe(sockets: beryl.Sockets) -> Nil {
  let assert Ok(_) =
    beryl_ewe.handler(
      sockets,
      server.default_config("/socket/websocket"),
      fn(
        http_request: Request(ewe.Connection),
      ) -> Response(ewe.Body) {
        case request.path_segments(http_request) {
          [] ->
            response.new(200)
            |> response.set_body(ewe.Text("Hello!"))
          _ ->
            response.new(404)
            |> response.set_body(ewe.Empty)
        }
      },
    )
    |> ewe.new
    |> ewe.listening(on: 8000)
    |> ewe.start

  Nil
}
```

`beryl_ewe.handler` routes matching WebSocket upgrades through beryl's
admission pipeline and forwards every other request to your fallback handler.
If an existing Ewe router already controls HTTP responses, call
`beryl_ewe.upgrade` inside your router instead (`beryl_mist.upgrade` provides
the same callback shape for Mist):

```gleam
pub fn route_request(
  http_request: Request(ewe.Connection),
  sockets: beryl.Sockets,
) -> Response(ewe.Body) {
  use <- beryl_ewe.upgrade(
    http_request,
    sockets,
    server.default_config("/socket/websocket"),
  )
  response.new(404) |> response.set_body(ewe.Empty)
}
```

### Mist

If your application serves HTTP with Mist, mount `beryl_mist.handler` with the
same `beryl.Sockets` handle and `server.TransportConfig` builders. Mist handles
HTTP/1 WebSocket upgrades:

```gleam
import beryl
import beryl/transport/server
import beryl_mist
import gleam/bytes_tree
import gleam/http/request
import gleam/http/response
import mist

pub fn start_mist(sockets: beryl.Sockets) -> Nil {
  let assert Ok(_) =
    beryl_mist.handler(
      sockets,
      server.default_config("/socket/websocket"),
      fn(req) {
        case request.path_segments(req) {
          [] ->
            response.new(200)
            |> response.set_body(mist.Bytes(bytes_tree.from_string("Hello!")))
          _ -> response.new(404) |> response.set_body(mist.Bytes(bytes_tree.new()))
        }
      },
    )
    |> mist.new
    |> mist.port(8000)
    |> mist.start
  Nil
}
```

Both `channel.supervised` and `beryl.supervised` return the same
`beryl.Sockets` handle, so transport wiring stays the same under either API.

:::tip[Phoenix JS clients]
The official Phoenix JavaScript client (`new Socket("/socket", ...)`) appends
`/websocket` to the base URL, so configure your transport path as
`server.default_config("/socket/websocket")`. Raw WebSocket clients connect
to the configured path without adding a suffix. Path matching normalizes
trailing and doubled slashes, so `/socket/websocket/` matches
`/socket/websocket`.
:::

## WebSocket compression

Both adapters decline `permessage-deflate` by default. A client can offer the
extension and complete the handshake, but must send uncompressed messages.
This policy applies to Mist HTTP/1 upgrades and Ewe HTTP/1 upgrades and HTTP/2
extended CONNECT, through both `handler` and `upgrade`.

Ewe closes connections that send compressed frames without negotiation.
Mist 6.0.3 with gramps 6.0.1 retains the invalid input instead of closing the
connection.

To allow compression, opt in on the transport configuration:

```gleam
let websocket_config =
  server.default_config("/socket/websocket")
  |> server.with_compression
```

The transport negotiates compression only if the client offers it. Opt-in does
not require clients to compress messages.

:::caution[Compression can allocate memory before beryl checks size]
With Mist 6.0.3 / gramps 6.0.1, the transport inflates compressed payloads
without an output cap before beryl receives them. A small compressed payload
can cause a large allocation. Use `with_compression` only if you accept this
risk.

Ewe 9.0.0 / websocks 4.0.1 use separate default limits of 16 MiB per frame
and 64 MiB per message, with limited inflation. These dependency limits do
not follow beryl's configured inbound limit and do not bound total transport
memory.

beryl checks inbound size **after assembly and inflation**. Its inbound
frame-size limit does not bound transport memory. Disabling compression does
not establish a beryl memory bound for uncompressed streamed or fragmented
messages. See [deployment hardening](/guides/production-hardening/).
:::

The Ewe adapter constrains its dependency to the verified Ewe 9.0.0 release
because HTTP/1 caches extension offers in private connection metadata.
A small compatibility shim clears those offers before the default upgrade.
Updating Ewe requires checking that representation until Ewe provides a public
compression switch.

## Upgrade admission order

When a request hits the configured socket path, both transports run the shared
admission pipeline in `beryl/transport/server` before the handshake finishes:

1. **Origin policy:** applies `SameAuthority` by default, or your configured
   origin policy, and returns HTTP `403` on failure.
2. **Protocol version (`?vsn=`):** accepts requests with no `vsn` query
   parameter or a `2.*` value (such as `vsn=2.0.0`), and rejects older values
   like `vsn=1.0.0` with HTTP `403`.
3. **Client IP resolution:** reads the TCP peer address or runs your
   `server.with_client_ip_extractor` callback. When per-IP connection or rate
   limits are active and no address is available, the transport rejects the
   request with HTTP `403`.
4. **Connection limits and rates:** acquires a connection permit and checks
   per-IP and node-wide ceilings, returning HTTP `429` when a limit is full.
5. **`on_connect` callback:** runs your authentication hook last so unauthenticated
   floods stop at origin or rate checks first. Returning
   `Error(server.ConnectRejected)` releases the permit and responds with HTTP
   `403`.

Attach `server.with_on_connect` to verify tokens or cookies once before the
WebSocket handshake completes, and configure `server.with_allowed_origins` to
block Cross-Site WebSocket Hijacking (CSWSH) for browser cookie sessions.
See [Authenticate WebSocket connections](/guides/authentication/) for token
verification, fail-closed join authorization, and origin policy details.

## Read request data from `ConnectSeed`

After an upgrade succeeds, the transport builds a `socket.ConnectSeed` from
the HTTP request and passes it to every channel handler's `join` callback as
`channel.JoinContext.seed` (or to raw dispatch `init` as `ConnectInfo.seed`):

| Field | Type | Description |
| --- | --- | --- |
| `path` | `String` | Request path the client connected to |
| `query` | `List(#(String, String))` | Parsed query parameters |
| `headers` | `List(#(String, String))` | HTTP request headers |
| `metadata` | `List(#(String, String))` | Verified string pairs returned by `on_connect` |

`metadata` preserves insertion order and duplicate keys (so `list.key_find`
returns the first matching pair), and holds strings only; return `Ok([])` from
`on_connect` when you need no metadata. Transports never log `metadata`
values, but because every join callback on the socket receives the same seed,
store verified identities there rather than raw secrets.

:::tip[Troubleshooting connections]
If clients fail to connect, see
[Clients cannot connect at all](/troubleshooting/#clients-cannot-connect-at-all)
for path mismatch, reverse-proxy header, and upgrade checks.
:::

## Choose the wire protocol

Pass `wire.phoenix_codec()` to `beryl.config` to speak the Phoenix JSON array
format (`[join_ref, ref, topic, event, payload]`) on text frames and Phoenix
V2 binary framing on binary frames with no extra dependencies. Decoded binary
frames enter the normal `Join` and `Message` paths; raw dispatch receives
`socket.Binary` only when a custom `beryl/wire/codec.Codec` omits a binary
decoder. Each outbound frame uses the frame type your codec produces. See
[Phoenix frame format](/reference/#phoenix-frame-format) for system events and
sample wire frames.

## Heartbeats

Clients send periodic heartbeat frames (`[null, "ref_123", "phoenix", "heartbeat", {}]`)
to keep connections alive, and beryl evicts sockets that stay silent past the
configured timeout. The default is `60_000` milliseconds. Because the runtime
checks at half that window, values below `2` fail `beryl.validate_config` with
`HeartbeatTimeoutTooLow(2)`. The official Phoenix JavaScript client sends
heartbeats every 30 seconds by default, so keep your server timeout well above
the client interval (for example, twice the interval):

```gleam
import beryl/wire

let config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_heartbeat(timeout_milliseconds: 60_000)
```

## Limit traffic and connections

Configure message rates, connection limits, and runtime queues on
`beryl.Config`, and configure reverse-proxy client IP extraction
(`server.with_client_ip_extractor`) and per-connection outbound write budgets
(`server.with_outbound_limits(max_frames:, max_bytes:)`, defaulting to `256`
frames and `1_048_576` bytes and returning
`Result(TransportConfig, OutboundConfigError)`) on `server.TransportConfig`.
See [Choose initial limits](/guides/production-hardening/#choose-initial-limits)
and
[Limits behind proxies](/guides/production-hardening/#limits-behind-proxies-and-shared-ip-addresses).

## Next steps

- [Authentication](/guides/authentication/): verify tokens in `on_connect`, enforce `Origin` checks, and authorize joins
- [Channel handlers](/guides/channels/): build topic handlers for your mounted transport
- [Wire & transport architecture](/architecture/wire-and-transport/): custom codecs, transport SPI, and connection lifecycle
- [Troubleshooting](/troubleshooting/): diagnose handshake, proxy, and message delivery failures
