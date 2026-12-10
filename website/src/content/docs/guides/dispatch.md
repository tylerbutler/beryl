---
title: Route socket events in one update function
description: Handle joins, messages, binary frames, closed topics, and typed server messages in one update function.
---

Most applications start with [channel handlers](/guides/channels/). Use **raw
dispatch** (`beryl.supervised`) when an endpoint needs one socket-wide `Model`,
strict wire ordering across multiple topics in one turn, undecoded raw binary
frames (`socket.Binary`), or whole-socket shutdown with `socket.Stop`.

With raw dispatch, you provide an `init` function that builds per-socket state
and one `update` function that handles every `socket.Input(msg)` for that
connection, returning `socket.Next(model, effects)` or `socket.Stop(reason)`.

## Start the runtime

Pass your `init` and `update` functions (defined in the example below) to
`beryl.supervised`, then add the returned child specification to a supervisor:

```gleam
import beryl
import beryl/socket
import beryl/wire
import gleam/otp/static_supervisor

let assert Ok(#(sockets, runtime_specification)) =
  beryl.supervised(
    beryl.config(wire.phoenix_codec()),
    init: init,
    update: update,
  )
let assert Ok(_root) =
  static_supervisor.new(static_supervisor.OneForOne)
  |> static_supervisor.add(runtime_specification)
  |> static_supervisor.start()
```

`init` runs once per WebSocket connection and returns `#(model, List(socket.Effect))`.
Afterward, every event for that socket reaches `update` as one of five
`socket.Input(msg)` variants:

- `socket.Join(topic, payload, reference)`
- `socket.Message(topic, event, payload, reference)`
- `socket.Binary(topic, data)`
- `socket.Closed(topic, reason)`
- `socket.Info(msg)`

## Topics and patterns

Topics are colon-delimited strings. While channel handlers parse patterns for
you, raw dispatch lets you parse and match them directly with `beryl/topic`:

```gleam
import beryl/topic

topic.parse_pattern("room:lobby")
// -> Exact("room:lobby")

topic.parse_pattern("room:*")
// -> Wildcard("room:")

topic.parse_pattern("document:*:ops")
// -> SegmentWildcard(["document", "*", "ops"])

topic.extract_id(topic.parse_pattern("room:*"), "room:lobby")
// -> Ok("lobby")

topic.extract_wildcards(
  topic.parse_pattern("document:*:*"),
  "document:tenant-a:doc-42",
)
// -> Ok(["tenant-a", "doc-42"])
```

A trailing `*` captures the rest of the topic including later colons, while
interior `*` wildcards each match one complete colon-delimited segment.
Unsupported forms such as `room:*:sub*` and `room:sub**` parse as exact
literals, and `extract_id` returns `Error(NoWildcard)` when a pattern contains
no wildcard segment.

## Single-topic example

This handler parses `room:*` once in `init`, accepts matching joins, answers
`ping` with `socket.reply_ok`, broadcasts `typing` to other subscribers, tracks
joined topics in a `Set`, and pushes server-side `Tick` notifications to every
joined room:

```gleam
import beryl/socket
import beryl/topic
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/set.{type Set}

pub type Message {
  Tick(Int)
  SessionRevoked
}

pub type Model {
  Model(
    room_pattern: topic.TopicPattern,
    joined_topics: Set(String),
    self: socket.Sender(Message),
  )
}

fn init(info: socket.ConnectInfo(Message)) -> #(Model, List(socket.Effect)) {
  #(
    Model(
      room_pattern: topic.parse_pattern("room:*"),
      joined_topics: set.new(),
      self: info.self,
    ),
    [],
  )
}

fn update(model: Model, input: socket.Input(Message)) -> socket.Next(Model) {
  case input {
    socket.Join(topic_name, _payload, reference) ->
      case topic.extract_id(model.room_pattern, topic_name) {
        Ok(room_id) ->
          socket.Next(
            Model(
              ..model,
              joined_topics: set.insert(model.joined_topics, topic_name),
            ),
            [
              socket.AcceptJoin(
                reference,
                Some(json.object([
                  #("room_id", json.string(room_id)),
                ])),
              ),
              socket.Push(
                topic_name,
                "system:joined",
                json.object([#("room_id", json.string(room_id))]),
              ),
            ],
          )

        Error(_) ->
          socket.Next(
            model,
            [
              socket.RejectJoin(
                reference,
                json.object([
                  #("reason", json.string("unknown topic")),
                ]),
              ),
            ],
          )
      }

    socket.Message(_topic_name, "ping", _payload, reference) ->
      socket.Next(
        model,
        socket.reply_ok(
          reference,
          json.object([#("status", json.string("ok"))]),
        ),
      )

    socket.Message(topic_name, "typing", _payload, reference) ->
      socket.Next(
        model,
        [
          socket.BroadcastFrom(topic_name, "typing", json.object([])),
          ..socket.discard_reply(reference)
        ],
      )

    socket.Closed(topic_name, _reason) ->
      socket.Next(
        Model(
          ..model,
          joined_topics: set.delete(model.joined_topics, topic_name),
        ),
        [],
      )

    socket.Info(Tick(at)) -> {
      let effects =
        model.joined_topics
        |> set.to_list
        |> list.map(fn(topic_name) {
          socket.Push(
            topic_name,
            "tick",
            json.object([#("at", json.int(at))]),
          )
        })
      socket.Next(model, effects)
    }

    socket.Info(SessionRevoked) -> socket.Stop(socket.Normal)

    socket.Binary(_topic_name, _data) ->
      socket.Next(model, [])

    socket.Message(_, _, _, reference) ->
      socket.Next(model, socket.discard_reply(reference))
  }
}
```

Keep these raw-dispatch rules in mind as your `update` function grows:

- **Answer joins explicitly** with `socket.AcceptJoin(reference, reply)` or
  `socket.RejectJoin(reference, reason)`; unanswered joins are rejected.
- **Use the reply helpers for `Option(ReplyReference)`:** `socket.reply_ok`,
  `socket.reply_error`, and `socket.discard_reply` each return a one-element
  list for `Some(reference)` and `[]` for `None`. Always reply to or discard
  unused references, because pending references hold socket capacity until you
  answer them, discard them, or close the topic.
- **Prune topic state on `socket.Closed(topic, reason)`**, which fires on every
  exit path (client leave, disconnect, heartbeat timeout, `KickTopic`, crash,
  admission rejection, encoding failure, and graceful stop). Frames pushed to
  the closing topic during `Closed` are dropped, while broadcasts still reach
  remaining subscribers.
- **Match `socket.Info(msg)` for server events** rather than mixing untrusted
  wire payloads into your internal message type.

## Handle binary frames and stop the socket

### Raw binary frames (`socket.Binary`)

When the configured codec has a binary decoder (such as `wire.phoenix_codec()`,
which decodes Phoenix V2 binary frames), binary payloads arrive as normal
`socket.Message` inputs. `socket.Binary(topic, data)` fires when a custom codec
omits a binary decoder and forwards the raw `BitArray` directly.

Because raw binary frames have no topic header for the codec to decode, codecs
without a binary decoder deliver the same raw frame **once per joined topic**.
If a socket can join several topics, filter `socket.Binary` to the topic that
owns binary traffic so you do not process the same bytes multiple times:

```gleam
import gleam/bit_array

fn handle_binary(
  model: Model,
  topic_name: String,
  data: BitArray,
) -> socket.Next(Model) {
  case topic_name {
    "stream:audio" ->
      socket.Next(model, [
        socket.Push(topic_name, "ack", json.int(bit_array.byte_size(data))),
      ])
    _ -> socket.Next(model, [])
  }
}
```

### Whole-socket shutdown (`socket.Stop`)

Returning `socket.Stop(reason)` (as the `SessionRevoked` branch above does with
`socket.Stop(socket.Normal)`) tears down the entire socket connection. The
runtime delivers `socket.Closed(topic, reason)` for every joined topic, sends
any configured terminal frames, and closes the underlying WebSocket transport.

## Use channels for several topic groups

When several namespaces share one socket, maintaining one large `Model` and a
single `update` function quickly gets repetitive. Switch to
[`beryl/channel`](/guides/channels/) so each topic pattern owns private state,
its own server-message type, and an isolated worker process.

For instance, the `showcase` example composes four topic handlers (`lobby`,
`cursor:*`, `room:*`, and `document:*`) with `beryl/channel`, while the
`cursors` example stays on raw dispatch because it serves only `cursor:*`.

## Typed server-side messages

`socket.ConnectInfo.self` provides a typed `socket.Sender(msg)` that external
processes can store and notify with `socket.notify`, delivering `socket.Info(msg)`
to that socket's `update` function:

```gleam
import beryl/overload

pub type JobMessage {
  JobFinished(String)
}

fn notify_socket(
  sender: socket.Sender(JobMessage),
  job_id: String,
) -> Result(Nil, overload.AdmissionError) {
  socket.notify(sender, JobFinished(job_id))
}
```

`Ok(Nil)` means the socket queued the message, not that `update` finished
processing it; if the socket has closed or saturated its queue, handle the
returned `overload.AdmissionError` rather than retrying indefinitely. Because a
`socket.Sender` is not a BEAM `Subject`, adapt Subject-only producers in an
application-owned process; see
[Overload handling](/guides/overload/#handle-send-results) and
[Backend integration](/guides/backend-integration/#send-typed-updates-to-one-socket).

## Available effects and ordering

Every `socket.Next(model, effects)` returns a `List(socket.Effect)`:

| Effect | Behavior |
|---|---|
| `AcceptJoin(reference, reply)` | Subscribe this socket to the topic and send the join reply (`Option(Json)`). |
| `RejectJoin(reference, reason)` | Reject the pending join with an error JSON payload. |
| `ReplyOk(reference, payload)` | Reply with `status: "ok"` (or use `socket.reply_ok` for `Option(ReplyReference)`). |
| `ReplyError(reference, payload)` | Reply with `status: "error"` (or use `socket.reply_error` for `Option(ReplyReference)`). |
| `DiscardReply(reference)` | Release a reply reference without sending a reply (or use `socket.discard_reply`). |
| `Push(topic, event, payload)` | Send a frame to this socket on a joined topic; dropped with a warning if unjoined. |
| `Broadcast(topic, event, payload)` | Send to every subscriber of `topic`, including this socket (and across PubSub if configured). |
| `BroadcastFrom(topic, event, payload)` | Send to every subscriber of `topic` except this socket. |
| `PresenceTrack(topic, key, metadata)` | Track presence under `key` (replaces an existing key atomically); requires `with_presence_handle`. |
| `PresenceUntrack(topic, key)` | Remove presence tracked under `key`; requires `with_presence_handle`. |
| `PushPresence(topic, event, encode)` | Push an apply-time presence snapshot to this socket; dropped if unjoined or without a presence handle. |
| `BroadcastPresence(topic, event, encode)` | Broadcast an apply-time presence snapshot to all subscribers; requires `with_presence_handle`. |
| `KickTopic(topic)` | Close this socket's subscription to `topic` after the remaining effects run, delivering `Closed(topic, Shutdown)`. |

The socket actor applies returned effects strictly in list order, except that
`KickTopic` closes its topic after the rest of the list runs:

```gleam
socket.Next(model, [
  socket.AcceptJoin(reference, None),
  socket.Push(topic_name, "ready", json.object([])),
])
```

Ordering `AcceptJoin` before `Push` guarantees the client receives the join
acknowledgment first and `ready` second. Likewise, returning
`[socket.KickTopic(topic_name), socket.Push(topic_name, "last", payload)]` on a
joined topic sends `last` before delivering `Closed` and the terminal close
frame. Presence effects wait for their mutation acknowledgement before later
effects on the same socket run, so `PushPresence` or `BroadcastPresence` placed
after `PresenceTrack` or `PresenceUntrack` always encodes the updated roster.

## Next steps

- [Channel handlers](/guides/channels/): isolate multiple topic families with private state and workers
- [Error handling](/guides/error-handling/): callback panics, heartbeat timeouts, and rejected joins
- [WebSocket transport](/guides/websocket/): connect Ewe or Mist and inspect `ConnectSeed`
- [Runtime architecture](/architecture/runtime/): socket actors, effect ordering, and crash boundaries
