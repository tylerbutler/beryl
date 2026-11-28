---
title: Use a WebSocket transport
description: Connect Ewe or Mist to beryl, authenticate connections, and use the Phoenix wire protocol.
---

The examples use [Ewe](https://hexdocs.pm/ewe/) to serve HTTP and WebSockets.
If your application uses [Mist](https://hexdocs.pm/mist/), use the [Mist setup](#mist).
Both transports use the same beryl runtime,
configuration, authentication, origin checks, connection limits, and wire
codecs.

## Add WebSocket upgrades

### Ewe

Use `ewe_transport.handler` to combine WebSocket upgrades and regular HTTP
routing in one Ewe listener:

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

`handler` sends matching WebSocket requests through the beryl admission
pipeline and sends every other request to the fallback function. Use
`ewe_transport.upgrade` instead when an existing Ewe handler already controls
the fallback.

### Mist

If you already serve HTTP with Mist, pass your HTTP handler to `beryl_mist.handler`.
Keep your beryl configuration and socket path:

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

Both transports work with both beryl APIs. A handle from
`channel.child_spec` is the same `beryl.Sockets` type as one from
`beryl.child_spec`, so the setup is identical for both.

:::tip[Phoenix JS clients]
The Phoenix JS client (`new Socket("/socket", ...)`) adds `/websocket` to the
path. Configure the transport to use `/socket/websocket`:

```gleam
// Matches Phoenix JS: new Socket("/socket", ...)
server.default_config("/socket/websocket")
```

Raw WebSocket clients connect directly to the configured path with no suffix appended.
:::

## Authenticate before the upgrade

Use `with_on_connect` to authenticate a connection before the upgrade. It is
similar to Phoenix `UserSocket.connect/3`. The hook runs once for each socket
before any channel join. It can reject the connection.

```gleam
let websocket_config =
  server.default_config("/socket/websocket")
  |> server.with_on_connect(fn(http_request: Request(ewe.Connection)) {
    // Validate once; reject the whole connection on failure.
    case validate_token(http_request) {
      Ok(user_id) -> Ok([#("user_id", user_id)])
      Error(_) -> Error(server.ConnectRejected) // Reject with 403
    }
  })

ewe_transport.handler(sockets, websocket_config, http_fallback)
```

With Mist, use `Request(mist.Connection)` in the callback and pass the
configuration to `beryl_mist.handler`. Both adapters use the same
configuration builders.

Return `Ok(metadata)` to accept the connection. The metadata is a list of
string pairs that reaches your app; see
[Read request data from `ConnectSeed`](#read-request-data-from-connectseed).
Return `Error(server.ConnectRejected)` to send HTTP 403 before the WebSocket
upgrade. For a complete token check, see
[Authenticate WebSocket connections](/guides/authentication/). For diagnostic
steps, see [Authentication failures](/troubleshooting#authentication-failures).

### Block cross-site WebSocket hijacking (CSWSH)

Browsers include cookies on WebSocket handshakes. If your socket authentication
uses cookies, a malicious site can open a WebSocket to your application from a
victim's browser unless you validate the `Origin` header. This is Cross-Site
WebSocket Hijacking (CSWSH).

Use `with_allowed_origins` to allow only your application origins. Values match
the full `Origin` header exactly: scheme, host, and port when present.

```gleam
let websocket_config =
  server.default_config("/socket/websocket")
  |> server.with_allowed_origins(["https://app.example.com"])
  |> server.with_on_connect(fn(http_request: Request(ewe.Connection)) {
    validate_cookie_session(http_request)
  })
```

Requests with missing or non-matching origins are rejected with HTTP 403 before
the WebSocket handshake. Without an explicit allow-list, the default
`SameAuthority` policy compares the `Origin` authority (host and explicit port)
with the request `Host`, without regard to case. It ignores the scheme, so
`http://app.example.com` and `https://app.example.com` both match
`Host: app.example.com`. Explicit ports must match: default ports are not
normalized, so `https://app.example.com:443` does not match that `Host`.
Requests without `Origin`, such as those from native clients, are admitted.

Behind a reverse proxy, preserve the public `Host` header or configure
`with_allowed_origins` with the public origins. beryl does not trust
`X-Forwarded-Host` or other forwarded-host headers. Ewe's HTTP/2 extended
CONNECT path uses the parsed `:authority` when `Host` is absent.

Use `with_allowed_origins` when the scheme must also match.

If you cannot use an origin allow-list, avoid cookie-based WebSocket
authentication. Use a token passed explicitly to `on_connect` and reject invalid
tokens before upgrading.

### Read request data from `ConnectSeed`

`on_connect` accepts or rejects the upgrade. The transport puts the request
path, query parameters, and headers in a `ConnectSeed`, and your `init`
function receives it as `ConnectInfo.seed`:

| Field | Type | Description |
| --- | --- | --- |
| `path` | `String` | The request path the client connected to. |
| `query` | `List(#(String, String))` | Parsed query parameters. |
| `headers` | `List(#(String, String))` | Request headers. |
| `metadata` | `List(#(String, String))` | Whatever `on_connect` returned. |

Return `Ok([])` when there is nothing to pass on. The list keeps the order
`on_connect` produced and keeps duplicate keys, so `list.key_find` returns the
first pair for a key. Values are strings only: encode anything richer, such as
a list of roles, into one. Transports never log metadata values, but the seed
reaches every join callback on that socket, so put an identity there rather
than a secret.

`init` reads the metadata from `info.seed.metadata`, so it does not decode the
request again. With the channel layer, the same seed arrives in every
handler's `join` callback as `channel.JoinContext.seed`. See
[Build the socket model from verified data](/guides/authentication/#4-build-the-socket-model-from-verified-data).

:::tip[Troubleshooting connections]
If clients cannot connect, see [Clients cannot connect at all](/troubleshooting#clients-cannot-connect-at-all) for path mismatch, reverse proxy, and upgrade header checks.
:::

## Choose the wire protocol

Pass `wire.phoenix_codec()` to `beryl.config` to use the Phoenix JSON array format:

```json
[join_ref, ref, topic, event, payload]
```

Applications can pass a custom codec to `beryl.config(codec)`. The codec can
use another text or binary message format. The transport sends each outbound
frame as the type that the codec returns.

`wire.phoenix_codec()` uses beryl's Phoenix wire implementation and adds no
dependencies. To use another message format, implement the public
`beryl/wire/codec.Codec` API.

| Field | JSON type | Description |
|-------|------|-------------|
| `join_ref` | `string \| null` | Reference from the join (for reply routing) |
| `ref` | `string \| null` | Unique message reference (for reply matching) |
| `topic` | `string` | Topic name (e.g., `"room:lobby"`) |
| `event` | `string` | Event name (e.g., `"phx_join"`, `"new_message"`) |
| `payload` | `any` | JSON payload |

### Phoenix protocol events

| Event | Direction | Purpose |
|-------|-----------|-------------|
| `phx_join` | Client -> Server | Join a channel |
| `phx_leave` | Client -> Server | Leave a channel |
| `heartbeat` | Client -> Server | Keepalive ping |
| `phx_reply` | Server -> Client | Reply to a client message |
| `phx_error` | Server -> Client | Error notification |
| `phx_close` | Server -> Client | Channel closed |

### Join request and reply

Client sends:
```json
["1", "1", "room:lobby", "phx_join", {"user": "alice"}]
```

Server replies:
```json
["1", "1", "room:lobby", "phx_reply", {"status": "ok", "response": {}}]
```

## Connection steps

1. Client connects via WebSocket to the configured path
2. The `on_connect` callback runs, if configured. Rejection returns HTTP 403.
3. The transport connection process builds the `ConnectSeed`, generates a
   unique socket ID, and starts a socket actor. The router admits and monitors
   that actor, which runs your `init`.
4. The client sends `phx_join` messages to subscribe to topics. Each one
   arrives at `update` as a `Join` event.
5. Messages are routed through the runtime to `update` as `Message` events
6. On disconnect, `update` receives a `Closed` event for every joined topic

## Heartbeats

Clients should send periodic heartbeat messages to stay connected:

```json
[null, "ref_123", "phoenix", "heartbeat", {}]
```

Configure heartbeat timing in the beryl config:

```gleam
let config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_heartbeat(
    timeout_ms: 60_000,  // Server evicts after 60s silence (must be >= 2)
  )
```

## Limit traffic and connections

Rate limits, per-IP connection limits, and the client IP extractor for
reverse proxies are part of the beryl and transport configuration. See
[Evaluate deployment hardening](/guides/production-hardening/#choose-initial-limits)
for the limits and
[Limits behind proxies](/guides/production-hardening/#limits-behind-proxies-and-shared-ip-addresses)
for `server.with_client_ip_extractor`.

## Next steps

- [Error handling guide](/guides/error-handling/): rejected joins, malformed frames, and client errors
- [Channels guide](/guides/channels/): use the transport with the channel layer
- [Supervision guide](/guides/supervision/): understand runtime restarts and shutdown
- [Troubleshooting](/troubleshooting/): diagnose connection, join, and message delivery failures
