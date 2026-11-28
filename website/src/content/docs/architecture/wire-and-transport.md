---
title: WebSocket frames & transports
---

Two pieces sit between the network and the runtime:

- A **transport** connects beryl to a WebSocket server such as Mist or Ewe.
  It accepts connections, receives frames, and writes frames back.
- A **codec** decodes incoming frames into `Inbound` values for the runtime,
  and encodes the runtime's replies and pushes into `Frame` values for the
  client.

```mermaid
flowchart LR
  FR["raw WS frame"] --> ADAPTER["beryl_mist / beryl_ewe"]
  ADAPTER --> CORE["transport/server"]
  CORE -->|text| CD["wire/codec"]
  CORE -->|binary, no decoder| RB["Binary input"]
  CD -->|decoded Join / Message| RT["runtime"]
  RB --> RT
  RT --> EN["encode reply/push"] --> CORE --> ADAPTER --> CL["client"]
```

## Codecs

Every beryl `Config` needs a codec. There is no default:

```gleam
beryl.config(wire.phoenix_codec())
```

`wire.phoenix_codec()` speaks the Phoenix protocol: JSON text frames and V2
binary frames. To use another protocol, pass your own `Codec` to
`beryl.config`. The runtime and your app logic stay the same.

### What a codec does

`Codec` is opaque. Build one with `codec.new(...)` from `beryl/wire/codec`,
then add optional behavior with builders such as `codec.with_binary_decoder`,
`codec.with_close_encoder`, `codec.with_error_encoder`, and
`codec.with_topicless_events`.

| Behavior | Purpose |
|---|---|
| `decode_text` | Parse a text frame into an `Inbound` |
| `decode_binary` | Parse a binary frame into an `Inbound` (optional) |
| `encode_reply` | Encode a reply to a client message |
| `encode_push` | Encode a push the server starts |
| `encode_heartbeat_reply` | Encode the heartbeat acknowledgement |
| `encode_close` | Encode a graceful topic close (optional, via `with_close_encoder`) |
| `encode_error` | Encode an abnormal topic end (optional, via `with_error_encoder`) |

### Return encoding results

Encoders return `Result(Frame, codec.EncodeError)`. Text helpers such as
`wire.push` return a plain `Frame`, so wrap them in `Ok`:

```gleam
let codec =
  codec.new(
    decode_text: wire.decode_message,
    encode_reply: fn(join_ref, ref, topic, status, response) {
      Ok(wire.reply_json(join_ref, ref, topic, status, response))
    },
    encode_push: fn(topic, event, payload) {
      Ok(wire.push(topic, event, payload))
    },
    encode_heartbeat_reply: fn(ref) { Ok(wire.heartbeat_reply(ref)) },
  )
```

Return `Error(codec.EncodingRejected(reason))` for a failure specific to your
codec.

Phoenix binary helpers return structured errors. Map them with
`wire.binary_encode_error_to_encode_error`:

```gleam
wire.binary_push(None, topic, event, bytes)
|> result.map_error(wire.binary_encode_error_to_encode_error)
```

The mapping keeps `MetadataTooLong(component, byte_size)` and
`PayloadNotByteAligned`. Each Phoenix binary metadata component can be at most
255 bytes.

To test your callbacks, call the public `apply_encode_*` functions. These
calls never close a runtime socket.

- Required encoders return `Result(Frame, EncodeError)`.
- Optional close and error encoders return
  `Option(Result(Frame, EncodeError))`. `None` means the codec has no such
  encoder; `Some(Error(error))` means the encoder rejected the output.

### Encoding failure closes the socket

If an encoder returns `Error`, beryl closes only the affected socket with
`socket.EncodingFailed(error)`.

- **It does:** stop later application effects, release pending reply
  references, and complete worker and presence cleanup.
- **It does not:** roll back earlier effects, retry the encoder, send a
  fallback frame, or call the codec again during cleanup, including terminal
  encoders.

Broadcasts are encoded separately for each recipient. One recipient's
encoding failure does not close other sockets or undo broadcasts already
sent. Encoding happens before the frame is queued for the transport, so an
encoding failure is separate from a queue rejection or a write error.

## Phoenix frame format

Every Phoenix message is a JSON array:

```
[join_ref, ref, topic, event, payload]
```

- `join_ref` and `ref` are nullable strings that link requests to replies.
- `topic` is the subscription key, such as `"room:lobby"`.
- `event` names the protocol action or user event.

Clients send heartbeats with topic `"phoenix"` and event `"heartbeat"`.

### Phoenix helpers

| Function | Description |
|---|---|
| `decode_message(json_string)` | Parse a JSON string into an `Inbound`. Malformed input returns `InvalidJson` or `InvalidFormat`. |
| `encode(msg)` | Convert an `Inbound` to a Phoenix JSON string |
| `reply_json(join_ref, ref, topic, status, response)` | Build a `phx_reply` frame with payload `{"status": "ok"\|"error", "response": <payload>}` |
| `push(topic, event, payload)` | Build a server push. `join_ref` and `ref` are `null`, because a push does not answer a client message. |
| `heartbeat_reply(ref)` | Build the heartbeat acknowledgement: topic `"phoenix"`, event `"phx_reply"`, status `"ok"`, and an empty response |

## Transports

`beryl/transport/server` holds the shared logic for admission, connections,
and frames. `beryl_mist` and `beryl_ewe` add only what is specific to their
server: the WebSocket upgrade, frame sending, and peer IP lookup.

### How a transport handles a connection

1. **Check the origin.** Before the handshake, the server checks the `Origin`
   header against the origin policy and rejects a disallowed origin with
   HTTP 403. With `with_allowed_origins`, the full origin must match the list,
   and a missing origin is also rejected.
2. **Generate a socket ID.** The server creates a random 16-byte ID with
   `crypto.strong_random_bytes`, encoded in base16.
3. **Admit the socket.** The server looks up `transport.runtime_pid` and
   monitors it, then calls `transport.admit_socket` with the send functions,
   closer, codec, and `ConnectSeed`, all in one operation. If the runtime
   restarts or registration fails, the connection closes.
4. **Route text frames.** The connection process decodes each text frame with
   `transport.active_codec` and routes it with `transport.route_decoded`.
5. **Route binary frames.** If the codec has `decode_binary`, the connection
   process decodes binary frames and routes them with
   `transport.route_decoded_binary`. They become normal `Join` and `Message`
   inputs, counted as binary in telemetry. Without a binary decoder,
   `transport.route_binary` delivers the raw `BitArray` as a `Binary` input.
6. **Clean up on close.** Each adapter calls the shared close path, which
   releases the connection permit and calls `transport.socket_disconnected`.

### Configure the server

| Function | Description |
|---|---|
| `server.default_config(path)` | Create a `TransportConfig` with no connect hook and the default same-authority origin policy, which compares host and explicit port but not scheme |
| `server.with_on_connect(config, callback)` | Authenticate before the upgrade. The callback receives the HTTP request. Return `Ok(metadata)` to accept and append ordered string pairs to `ConnectSeed.metadata`, or `Error(ConnectRejected)` to reject with HTTP 403. |
| `server.with_allowed_origins(config, origins)` | Accept only exact-match browser `Origin` values, such as `["https://app.example.com"]`. Use this to protect cookie-authenticated WebSockets against cross-site WebSocket hijacking. |
| `server.with_outbound_limits(config, max_frames:, max_bytes:)` | Set the per-connection outbound budget. The defaults are 256 frames and 1 MiB. |

The outbound budget is reserved before a frame enters the connection's
mailbox. Text and binary frames count their referenced BEAM binary size,
including a sub-binary's backing allocation, until the write completes or the
connection closes. Going over either limit closes the connection. Frames are
never dropped silently. An `Ok` send result means the frame was queued, not
delivered.

### Handle requests

| Function | Description |
|---|---|
| `upgrade(request, channels, config, next)` | If the path matches the socket path, run the `on_connect` hook and upgrade to WebSocket. Otherwise call `next()`, so it works as middleware. |
| `is_websocket_request(request)` | Check for the `Upgrade: websocket` header |
| `handler(channels, config, http_fallback)` | Return one request handler that sends WebSocket upgrades to `upgrade` and everything else to `http_fallback` |

### Build your own transport

Third-party transports use the same shared server code. Create a telemetry
context without claiming a bundled transport's identity:

```gleam
import beryl/transport
import beryl/transport/server

let telemetry = transport.telemetry(sockets, transport.Custom)
```

Pass it as the `telemetry:` argument to `server.upgrade` and
`server.init_connection`. It follows the system's telemetry setting. When
telemetry is on, every custom transport reports under the fixed `custom`
label. When it is off, setup and routing still work without transport events.
See [telemetry labels](/guides/observability/#enable-telemetry-events).

## Source files

| Module | Path |
|---|---|
| Codec configuration | `src/beryl/wire/codec.gleam` |
| Phoenix wire helpers | `src/beryl/wire.gleam` |
| Shared server connection handling | `src/beryl/transport/server.gleam` |
| Origin policy | `src/beryl/transport/origin.gleam` |
| Mist transport | `packages/beryl_mist/src/beryl_mist.gleam` |
| Ewe transport | `packages/beryl_ewe/src/beryl_ewe.gleam` |
