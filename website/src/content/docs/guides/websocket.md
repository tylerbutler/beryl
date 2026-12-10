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

Use `ewe_transport.handler` to combine WebSocket upgrades with regular HTTP
routing on a single Ewe listener:

```gleam
import beryl
import beryl/transport/server
import beryl_ewe as ewe_transport
import ewe
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}

pub fn start_ewe(sockets: beryl.Sockets) -> Nil {
  let assert Ok(_) =
    ewe_transport.handler(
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

`ewe_transport.handler` routes matching WebSocket upgrades through beryl's
admission pipeline and forwards every other request to your fallback handler.
If an existing Ewe router already controls fallback responses, call
`ewe_transport.upgrade` directly for the socket path instead.

### Mist

If your application serves HTTP with Mist, mount `beryl_mist.handler` with the
same `beryl.Sockets` handle and `server.TransportConfig` builders:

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

Because `channel.supervised` and `beryl.supervised` return the exact same
`beryl.Sockets` handle, transport setup is identical for both APIs.

:::tip[Phoenix JS clients]
The official Phoenix JavaScript client (`new Socket("/socket", ...)`) appends
`/websocket` automatically, so configure your transport path as
`server.default_config("/socket/websocket")`. Raw WebSocket clients connect
directly to the configured path with no suffix added.
:::

## Authenticate upgrades and check origins

Attach `server.with_on_connect` to verify tokens or cookies once before the
WebSocket handshake completes, and configure `server.with_allowed_origins` to
block Cross-Site WebSocket Hijacking (CSWSH) when clients rely on cookies.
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
`on_connect` when no metadata is needed. Transports never log `metadata`
values, but because every join callback on the socket receives the same seed,
store verified identities there rather than raw secrets.

:::tip[Troubleshooting connections]
If clients fail to connect, see
[Clients cannot connect at all](/troubleshooting#clients-cannot-connect-at-all)
for path mismatch, reverse-proxy header, and upgrade checks.
:::

## Choose the wire protocol

Pass `wire.phoenix_codec()` to `beryl.config` to speak the Phoenix JSON array
format (`[join_ref, ref, topic, event, payload]`) with no extra dependencies.
To use another text or binary format, pass a custom `beryl/wire/codec.Codec`
to `beryl.config`; the transport sends each outbound frame using the frame
type your codec produces. See
[Phoenix frame format](/reference/#phoenix-frame-format) for system events and
sample wire frames.

## Heartbeats

Clients send periodic heartbeat frames (`[null, "ref_123", "phoenix", "heartbeat", {}]`)
to keep connections alive, and beryl evicts sockets that stay silent past the
configured timeout:

```gleam
let config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_heartbeat(
    timeout_milliseconds: 60_000,  // Server evicts after 60s silence (must be >= 2)
  )
```

## Limit traffic and connections

Rate limits, connection limits, outbound byte budgets, and reverse-proxy
client IP extraction (`server.with_client_ip_extractor`) are configured on
`beryl.Config` and `server.TransportConfig`. See
[Choose initial limits](/guides/production-hardening/#choose-initial-limits)
and
[Limits behind proxies](/guides/production-hardening/#limits-behind-proxies-and-shared-ip-addresses).

## Next steps

- [Authentication](/guides/authentication/): verify tokens in `on_connect`, enforce `Origin` checks, and authorize joins
- [Channel handlers](/guides/channels/): build topic handlers for your mounted transport
- [Wire & transport architecture](/architecture/wire-and-transport/): custom codecs, transport SPI, and connection lifecycle
- [Troubleshooting](/troubleshooting/): diagnose handshake, proxy, and message delivery failures
