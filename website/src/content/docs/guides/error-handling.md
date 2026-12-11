---
title: Handle errors
description: Reject invalid requests, understand callback panic isolation, validate startup config, and return Phoenix-compatible errors.
---

beryl surfaces protocol, callback, and configuration failures as typed results
or isolated closes so your application decides how to respond to clients.

## Rejected joins

In `beryl/channel`, return `channel.reject` from a handler's `join` callback to
refuse a topic join while keeping the WebSocket connection open:

```gleam
import beryl/channel
import gleam/json

pub fn room() -> channel.Handler {
  channel.handler("room:*", fn(context) {
    case authenticate(context.payload) {
      Error(_) ->
        channel.reject(
          json.object([#("reason", json.string("unauthorized"))]),
        )
      Ok(user) -> channel.accept(user)
    }
  })
}
```

The client receives a `phx_reply` with `status: "error"`, which Phoenix JS
clients pass straight to `.join().receive("error", ...)`:

```json
["1", "1", "room:lobby", "phx_reply", {"status": "error", "response": {"reason": "unauthorized"}}]
```

Any topic that matches no registered handler is rejected with
`{"reason": "unmatched topic"}`, and a handler that attaches
`channel.on_presence` without `beryl.with_presence_handle` rejects joins with
`{"reason": "on_presence requires a configured presence handle"}`. In
[raw dispatch](/guides/dispatch/), return `socket.RejectJoin(reference, payload)`
from `update` instead; an unanswered `socket.Join` is rejected and logged so a
missing match branch cannot admit a client.

## Reject a connection during authentication

An `on_connect` hook that returns `Error(server.ConnectRejected)` rejects the
WebSocket upgrade with HTTP 403 before the handshake completes or any topic
join can arrive. See [Authenticate WebSocket connections](/guides/authentication/)
for setup details.

## Handle malformed messages

When a client sends a frame that the configured codec (such as
`wire.phoenix_codec()`) cannot parse, beryl treats it as a protocol violation
and drops it without sending an error frame. Frames that exceed
`beryl.with_max_inbound_frame_bytes` stop the connection before decoding runs;
see [Production hardening](/guides/production-hardening/#choose-initial-limits).

To validate application payloads and send explicit errors back to the client,
decode inputs with `gleam/dynamic/decode` inside `channel.on_decoded_message`
and answer with `channel.reply_error`:

```gleam
channel.accept(initial_state)
|> channel.on_decoded_message(
  decode: decode_command,
  handle: handle_command,
  on_error: fn(state, _error, reply) {
    channel.next(state, [
      channel.reply_error(
        reply,
        json.object([#("reason", json.string("invalid_payload"))]),
      ),
    ])
  },
)
```

In raw dispatch, run `decode.run` inside `socket.Message` and return
`socket.reply_error(reference, payload)` (or match `Some(ref)` to build
`socket.ReplyError(ref, payload)`). Keep in mind that `reply_ok` and
`reply_error` only send a frame when the client requested a reply (`Some`); for
fire-and-forget messages (`None`), send a server-initiated `push` event if the
client needs feedback.

## Messages on unjoined topics

When a client sends a message with a reference to a topic it never joined,
beryl automatically replies with `status: "error"` and
`{"reason": "unmatched topic"}` to match Phoenix. Messages without a reference
are dropped silently.

## Heartbeat timeouts

If a client stays silent past the `beryl.with_heartbeat` timeout, the runtime
closes the WebSocket connection and notifies every joined topic with
`socket.HeartbeatTimeout` (via `on_terminate` in channels or `socket.Closed`
in raw dispatch):

```gleam
import beryl/channel
import beryl/socket

channel.accept(initial_state)
|> channel.on_terminate(fn(_state, reason) {
  case reason {
    socket.HeartbeatTimeout -> {
      // Release app-owned resources; runtime-owned presence is cleaned up automatically.
      []
    }
    socket.Normal -> []
    socket.Shutdown -> []
    socket.Errored(_) -> []
    socket.AdmissionRejected(_) -> []
    socket.EncodingFailed(_) -> []
  }
})
```

Standard Phoenix JS clients detect the server close and reconnect
automatically.

## Outbound encoding errors

Custom codec encoders return `Result(Frame, codec.EncodeError)`. When an
encoder returns `Error`, beryl stops remaining effects on that socket, closes
the connection, releases pending reply references, and notifies open topics
with `socket.EncodingFailed(error)` without running further encoders or undoing
earlier effects.

Inspect the error by matching `codec.MetadataTooLong(component, byte_size)`,
`codec.PayloadNotByteAligned`, or `codec.EncodingRejected(reason)`, and format
it for logs with `codec.format_encode_error` (keeping secrets out of custom
reasons). See
[Return encoding results](/architecture/wire-and-transport/#return-encoding-results)
for custom encoder patterns.

## When callbacks panic

An application panic does not stop the beryl runtime. Instead, beryl catches
the exception, logs a depth-limited crash description (avoid putting secrets in
exception reasons), and isolates the close to the narrowest safe boundary.

### Channel callbacks (`beryl/channel`)

Each joined topic runs inside its own topic worker process, preserving the
state from before the crashing callback so `on_terminate` can still inspect it:

| Panic or exit | Effect |
|---|---|
| `join` | That join is rejected with `{"reason": "join crashed"}` (also used if `join` exceeds its 5-second timeout); the socket survives |
| `on_message` / `on_decoded_message` | Only that topic closes with `phx_error` and runs `on_terminate`; sibling topics continue |
| `on_info` | Only that topic closes with `phx_error` and runs `on_terminate`; sibling topics continue |
| `on_presence` | Only that topic closes with `phx_error` and runs `on_terminate`; sibling topics continue; rejoin to obtain a fresh snapshot |
| `on_terminate` | Panic is logged and the close completes without its actions; sibling channels still run `on_terminate` |
| Unexpected worker exit | That topic closes with `phx_error` without running `on_terminate` (worker state was lost) |

### Raw dispatch callbacks (`beryl.supervised`)

| Panic in | Effect |
|---|---|
| `init` | The socket is not registered and the connection closes |
| `update` on `Join` | The join is rejected (`{"reason": "join crashed"}`); the socket survives |
| `update` on `Message` / `Binary` | Only that topic closes with `phx_error`; other topics survive |
| `update` on `Info` | The entire socket closes |
| `update` on `Closed` | Panic is logged and the close completes anyway |

Faults outside these callbacks stop the socket actor (closing only that
connection), while a router crash triggers supervision and disconnects all
sockets on that `Sockets` handle. See
[What closes after a callback crash](/architecture/runtime/#what-closes-after-a-callback-crash)
for crash-log formatting limits and isolation trade-offs.

## Startup configuration errors

`channel.supervised` validates handler patterns first (`InvalidPattern` and
`DuplicatePattern`) and then validates core configuration (`InvalidConfig`),
returning before allocating names or starting processes. Match every
`topic.TopicError` and `beryl.ConfigError` variant explicitly so compiler
checks catch future additions:

```gleam
import beryl
import beryl/topic

case channel.supervised(config, handlers: handlers()) {
  Ok(#(sockets, child_specification)) ->
    add_to_supervisor(sockets, child_specification)
  Error(channel.InvalidPattern(pattern, topic.EmptyTopic)) ->
    panic as { pattern <> " is empty" }
  Error(channel.InvalidPattern(pattern, topic.InvalidFormat(detail))) ->
    panic as { pattern <> ": " <> detail }
  Error(channel.DuplicatePattern(pattern)) ->
    panic as { "duplicate pattern: " <> pattern }
  Error(channel.InvalidConfig(config_error)) ->
    handle_config_error(config_error)
}

fn handle_config_error(error: beryl.ConfigError) -> Nil {
  case error {
    beryl.HeartbeatTimeoutTooLow(_minimum) ->
      panic as "heartbeat timeout must be at least 2 ms"
    beryl.NegativeConnectionLimit(_limit, _value) ->
      panic as "use zero (unlimited) or a positive connection limit"
    beryl.InvalidProtocolConfig(_reason) ->
      panic as "use supported protocol limits"
    beryl.RateLimitTooHigh(_maximum) ->
      panic as "reduce the per-second rate limit"
    beryl.InvalidRateLimitBurst(_burst) ->
      panic as "use a non-negative rate-limit burst"
    beryl.InvalidTopicPattern(pattern, topic.EmptyTopic) ->
      panic as { pattern <> " is empty" }
    beryl.InvalidTopicPattern(pattern, topic.InvalidFormat(detail)) ->
      panic as { pattern <> ": " <> detail }
  }
}
```

Use `beryl.validate_config(config)` to check core settings ahead of time
without starting processes (note that it validates `beryl.Config` only, not a
channel handler table). `NegativeConnectionLimit` identifies
`PerIpConnections` or `TotalConnections`, while `InvalidProtocolConfig` wraps
`beryl_protocol.InvalidConfig(limit, value)` (pass its reason to
`beryl_protocol.describe_error` for logs). Construct your child specification
once and reuse it across restarts; see
[Construct once and reuse](/guides/supervision/#construct-once-and-reuse).

## Admission, rate-limit, and companion-actor errors

Other beryl subsystems report failures through typed `Result` values or silent
drops rather than exceptions. Each subsystem's own guide documents the full
error types and recovery rules:

| Subsystem | Behavior on failure | Where to look |
|---|---|---|
| Rate limits | Drops over-rate frames and messages without error frames; over-rate joins get `reason: "rate_limited"` | [Production hardening](/guides/production-hardening/#choose-initial-limits) |
| Broadcasts & typed senders (`channel.notify`, `socket.notify`) | Returns `Result(Nil, overload.AdmissionError)` (`Ok` confirms admission, not callback completion) | [Overload handling](/guides/overload/#handle-send-results) |
| Graceful shutdown (`beryl.stop`) | Returns `Result(Nil, beryl.StopError)` (`NotRunning`, `StopTimeout`, or `StopInvalidTimeout`) | [Supervision](/guides/supervision/) |
| Presence calls | Reports admission failure, timeout, or owner exit; timed-out mutations may still complete | [Overload handling](/guides/overload/#presence-calls-and-timeouts) |
| Groups | Returns `GroupError`; `group.broadcast` reports `GroupLookupFailed` or partial `BroadcastRejected` | [Groups](/guides/groups/#group-errors) |
| PubSub | Returns `PubsubError` (`pubsub.describe_error` formats logs); timed-out joins/leaves retry idempotently | [PubSub](/guides/pubsub/#restarts-and-recovery) |

## Client error messages

With `wire.phoenix_codec()`, clients receive standard Phoenix JSON frames:

**Join rejected:**
```json
["1", "1", "room:lobby", "phx_reply", {"status": "error", "response": {}}]
```

**Channel error:**
```json
["1", "1", "room:lobby", "phx_error", {}]
```

**Channel closed:**
```json
["1", "1", "room:lobby", "phx_close", {}]
```

Terminal `phx_error` and `phx_close` frames repeat the topic's join reference
in both reference slots so Phoenix clients mark the channel errored or closed
and schedule a rejoin.

## Next steps

- [Troubleshooting](/troubleshooting/): diagnose connection failures, dropped frames, and authentication errors
- [Authentication](/guides/authentication/): reject unauthorized connections in `on_connect`
- [Overload handling](/guides/overload/): handle admission errors, queue pressure, and timeouts
- [Supervision](/guides/supervision/): runtime restarts and graceful shutdown
