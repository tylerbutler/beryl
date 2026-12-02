---
title: Handle errors
description: Reject invalid requests, understand callback panics, and return Phoenix-compatible errors.
---

beryl reports errors to your application and clients. Your application decides
how to respond.

## Rejected joins

Return a `RejectJoin` effect to reject a client. The error payload is sent back as a `phx_reply` with `status: "error"`:

```gleam
fn update(model: Model, input: Input(Message)) -> Next(Model) {
  case input {
    socket.Join(topic, payload, reference) ->
      case authenticate(payload) {
        Error(_) ->
          socket.Next(model, [
            socket.RejectJoin(
              reference,
              json.object([#("reason", json.string("unauthorized"))]),
            ),
          ])
        Ok(user) ->
          socket.Next(store_user(model, topic, user), [
            socket.AcceptJoin(reference, option.None),
          ])
      }
    // ...
  }
}
```

The client sees:
```json
["1", "1", "room:lobby", "phx_reply", {"status": "error", "response": {"reason": "unauthorized"}}]
```

After rejection, the client stays connected but does not join the topic. If the
payload has a `reason` field, Phoenix clients pass it to the
`.join().receive("error", ...)` callback.

With `beryl/channel`, return `channel.reject(reason)` from the handler's
`join` callback. A topic no handler matches is rejected automatically with
`{"reason": "unmatched topic"}`.

:::note[Unanswered joins are rejected]
Answer each `Join` with `AcceptJoin` or `RejectJoin` in the same update. The
runtime rejects and logs an unanswered join. A missing match branch cannot
admit a client.
:::

## Reject a connection during authentication

An `on_connect` hook that returns `Error(server.ConnectRejected)` rejects the
WebSocket upgrade with HTTP 403, before any topic join. The client never
receives a WebSocket handshake and cannot send any messages. See
[Authenticate WebSocket connections](/guides/authentication/) to set it up.

## Handle malformed messages

When configured with `wire.phoenix_codec()`, beryl parses Phoenix protocol
arrays: `[join_ref, ref, topic, event, payload]`. With any codec, it drops
frames that the active codec cannot decode and does not send an error.
Malformed frames are protocol violations.

To report payload decode errors to a client, decode the `Dynamic` payload with
`gleam/dynamic/decode` and return an explicit `ReplyOk` or `ReplyError`:

```gleam
socket.Message(_topic, "create_item", payload, option.Some(reference)) ->
  case decode.run(payload, item_decoder()) {
    Ok(item) ->
      // process item
      socket.Next(model, [
        socket.ReplyOk(reference, json.object([#("id", json.string(item.id))])),
      ])
    Error(_) ->
      socket.Next(model, [
        socket.ReplyError(
          reference,
          json.object([#("reason", json.string("invalid_payload"))]),
        ),
      ])
  }
```

:::note[Messages without a reply reference cannot be answered]
`ReplyOk` and `ReplyError` need the message `ReplyReference`. It is `Some` only when
the client expects a reply. A `Message` with `None` has no request reference.
Use `Push` for a server message with its own event name.
:::

## Messages on unjoined topics

Messages pushed to a topic the socket never joined get an automatic error
reply with `response: {"reason": "unmatched topic"}` when they include a
reference, matching Phoenix. Messages without a reference are dropped.

## Heartbeat timeouts

When a client goes silent beyond the `with_heartbeat` timeout, the runtime evicts the socket. Every joined topic receives a `Closed` event with `HeartbeatTimeout`:

```gleam
socket.Closed(topic, reason) -> {
  case reason {
    socket.HeartbeatTimeout -> {
      // Release locks or other app-owned resources. The runtime removes
      // this socket's runtime-owned presence entries itself.
      Nil
    }
    socket.Normal -> Nil
    socket.Shutdown -> Nil
    socket.Errored(_) -> Nil
    socket.AdmissionRejected(_) -> Nil
    socket.EncodingFailed(_) -> Nil
  }
  socket.Next(prune(model, topic), [])
}
```

The client-visible effect is that the WebSocket connection is closed from the server side. Phoenix JS clients will attempt to reconnect automatically.

## Outbound encoding errors

Custom codec encoders return `Result(Frame, codec.EncodeError)`. If one returns
`Error`, beryl closes that socket, stops later effects, and releases its pending
reply references and resources. Your application receives
`Closed(topic, socket.EncodingFailed(error))` for topics that still need their
close callback. A failed reply reference cannot be reused.

beryl does not undo earlier effects or generate a fallback reply. It skips
further encoders while it completes cleanup. If an encoder fails during a
topic's close, that topic may have received its `Closed` input before the
failure; beryl does not deliver it twice.

Match `codec.MetadataTooLong(component, byte_size)`,
`codec.PayloadNotByteAligned`, or `codec.EncodingRejected(reason)` to inspect
the cause. `codec.format_encode_error` provides log text. Keep secrets out of
custom rejection reasons. See
[Return encoding results](/architecture/wire-and-transport/#return-encoding-results)
for encoder and binary-helper examples.

## When `init` or `update` panics

beryl catches panics in `init` and `update` instead of stopping the socket's
runtime actor. The result depends on where the panic occurs:

| Crash site | Effect |
|------------|--------|
| `init` | The connecting socket is not registered; the connection is closed |
| `update` on `Join` | The join is rejected (`response: {"reason": "join crashed"}`); the socket survives |
| `update` on `Message`/`Binary` | Only that topic is closed (`phx_error`); other topics survive |
| `update` on `Info` | The socket is torn down |
| `update` on `Closed` | Logged; the close completes anyway |

Crash descriptions preserve the exception class (`error`, `exit`, or `throw`)
and a depth-limited reason. They also include up to three stack call sites with
module, function, arity, and available file/line information. Stack argument
values and other stack metadata are omitted. The reason can still contain
application data, so do not include secrets in exception reasons.

Each description is copied into a UTF-8 binary of at most 512 Unicode code
points (2048 bytes). Half of the text budget is reserved for call sites, so a
large reason cannot hide them. Each frame is limited to 80 code points; long
names and source locations can be truncated. These limits also bound retained
binary memory. beryl does not re-raise the caught exception.

This behavior applies only to the listed callbacks. A callback panic in the
socket actor would close every topic on that socket. beryl discards the failed
callback result and closes only the affected join, topic, or socket when safe.
Other faults stop that socket actor; the router closes the connection and
removes its entries. A router fault invokes supervision and disconnects all
sockets. See
[What closes after a callback crash](/architecture/runtime/#what-closes-after-a-callback-crash)
for the trade-off.

Channel callbacks get the same isolation, and each channel runs in its own
worker process. See [When callbacks panic](/guides/channels/#when-callbacks-panic).

## Rate limits and dropped traffic

When a client exceeds a rate limit, beryl **drops** the frame or message. It
does not send an error. An over-rate join is the exception. It receives an
error reply with `reason: "rate_limited"`.

If you need to tell the client that it has been rate-limited, track the rate
in `update` and return an explicit `ReplyError`. To configure the limits, see
[Choose initial limits](/guides/production-hardening/#choose-initial-limits).

## Group operation errors

Group operations return `Result(_, GroupError)`. `group.broadcast` reports a
failed lookup as `GroupLookupFailed` and a partial fan-out as
`BroadcastRejected`. A timed-out group mutation may still complete. See
[Group errors](/guides/groups/#group-errors) and
[partial fan-out](/guides/groups/#send-an-event-to-every-topic-in-a-group).

## Presence call errors

Presence mutations report admission failure, timeout, and owner exit. A
timed-out mutation may still complete. See
[Presence calls and timeouts](/guides/overload/#presence-calls-and-timeouts).

## PubSub operation errors

PubSub startup, membership operations, broadcasts, and subscriber queries
return `Result(_, PubsubError)`. Match the error at the call site.
`pubsub.describe_error` formats the cause for a log message.

```gleam
case pubsub.join(subscriber, "room:lobby") {
  Ok(Nil) -> Nil
  Error(reason) -> io.println_error(pubsub.describe_error(reason))
}
```

A successful broadcast does not confirm delivery. A failed or timed-out join
or leave may still take effect; retrying either operation is idempotent.
After registry loss, start PubSub again and rejoin with new subscribers.

## Startup configuration errors

`beryl.validate_config` checks core configuration without allocating
registered-name atoms or starting processes. `beryl.supervised` runs the same
checks before it allocates names or returns a child specification:

```gleam
case beryl.supervised(config, init: init, update: update) {
  Ok(#(sockets, child_specification)) ->
    add_to_supervisor(sockets, child_specification)
  Error(beryl.HeartbeatTimeoutTooLow(_minimum)) ->
    // a heartbeat timeout below 2 would silently disable eviction
    panic as "fix the heartbeat config"
  Error(beryl.NegativeConnectionLimit(_limit, _value)) ->
    panic as "use zero or a positive connection ceiling"
  Error(beryl.InvalidProtocolConfig(_reason)) ->
    panic as "use supported protocol limits"
  Error(beryl.RateLimitTooHigh(_maximum)) ->
    panic as "reduce the per-second rate"
  Error(beryl.InvalidRateLimitBurst(_burst)) ->
    panic as "use a non-negative burst"
  Error(beryl.InvalidTopicPattern(pattern, topic.EmptyTopic)) ->
    panic as { pattern <> " is empty" }
  Error(beryl.InvalidTopicPattern(pattern, topic.InvalidFormat(detail))) ->
    panic as { pattern <> ": " <> detail }
}
```

`NegativeConnectionLimit` identifies `PerIpConnections` or `TotalConnections`
and the rejected value. Zero remains unlimited. Non-positive rates and other
settings that document a disabled state keep that behavior.

`InvalidProtocolConfig` wraps `beryl_protocol.InvalidConfig(limit, value)`.
The typed `ConfigLimit` identifies `MaxTopicBytes`, `MaxEventBytes`,
`MaxChannels`, `MaxPending`, or `HeartbeatTimeoutMilliseconds`. These correspond to
`with_max_topic_length`, `with_max_event_length`,
`with_max_joined_topics_per_socket`, the socket queue's item limit, and
`with_heartbeat`. The runtime uses the same translation at socket admission.
For log text, pass the nested reason to `beryl_protocol.describe_error`.

`InvalidTopicPattern` contains `beryl/topic.TopicError` instead of a string.
Match each `TopicError` variant explicitly. If an API update adds a variant,
the compiler identifies the matches that need an additional branch.

`channel.supervised` validates the handler table first and reports
`InvalidPattern(pattern, reason)`, `DuplicatePattern(pattern)`, or
`InvalidConfig(beryl.ConfigError)`. `InvalidPattern` nests
`beryl/topic.TopicError`; handle its variants explicitly in the same way.
`beryl.validate_config` does not validate this handler table. Construct either
child specification once per long-lived system and reuse it for supervised
restarts; see [Construct once and reuse](/guides/supervision/#construct-once-and-reuse).

## Typed sender delivery is not confirmed

`socket.notify` sends a typed message to socket `update` as an `Info` event.
It returns `Result(Nil, overload.AdmissionError)`. An error means that the
socket is closed or its queue is full. `Ok(Nil)` means that the runtime
admitted the message, not that `update` handled it:

```gleam
case socket.notify(sender, MyMessage) {
  Ok(Nil) -> Nil
  // The socket is closed or full. Do not retry without a limit.
  Error(_admission_error) -> Nil
}
```

`channel.notify` returns the same Result. If you need confirmation that the
message was handled, have the `Info` branch of `update` send an acknowledgment
to the sending process. See [Handle send results](/guides/overload/#handle-send-results).

## Client error messages

With `wire.phoenix_codec()`, error responses look like this:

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

Terminal events repeat the topic's join ref in both reference slots. Phoenix
client libraries handle `phx_error` and `phx_close`. The client marks the
channel as errored or closed and can try to rejoin.

## Related guides

- [Troubleshooting](/troubleshooting/): diagnose connection failures, missed messages, and authentication problems
- [Authentication guide](/guides/authentication/): verify tokens in `on_connect`
- [Supervision guide](/guides/supervision/): understand runtime restarts and shutdown
