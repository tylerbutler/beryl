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

This handler accepts `room:*` joins, answers `ping`, broadcasts `typing` to
other subscribers, tracks joined topics in its model, and pushes server-side
`Tick` notifications to every joined room:

```gleam
import beryl/socket
import beryl/topic
import gleam/json
import gleam/list
import gleam/option.{None, Some}

pub type Message {
  Tick(Int)
}

pub type Model {
  Model(joined_topics: List(String), self: socket.Sender(Message))
}

fn init(info: socket.ConnectInfo(Message)) -> #(Model, List(socket.Effect)) {
  #(Model(joined_topics: [], self: info.self), [])
}

fn update(model: Model, input: socket.Input(Message)) -> socket.Next(Model) {
  let room_pattern = topic.parse_pattern("room:*")

  case input {
    socket.Join(topic_name, _payload, reference) ->
      case topic.extract_id(room_pattern, topic_name) {
        Ok(room_id) ->
          socket.Next(
            Model(
              joined_topics: [topic_name, ..model.joined_topics],
              self: model.self,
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

    socket.Message(_topic_name, "ping", _payload, Some(reference)) ->
      socket.Next(
        model,
        [
          socket.ReplyOk(
            reference,
            json.object([#("status", json.string("ok"))]),
          ),
        ],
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
          joined_topics: list.filter(model.joined_topics, fn(topic) {
            topic != topic_name
          }),
        ),
        [],
      )

    socket.Info(Tick(at)) -> {
      let effects =
        list.map(model.joined_topics, fn(topic_name) {
          socket.Push(
            topic_name,
            "tick",
            json.object([#("at", json.int(at))]),
          )
        })
      socket.Next(model, effects)
    }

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
- **Release unused reply references** with `socket.discard_reply(reference)`
  (which returns an empty list for `None`), because pending references hold
  socket capacity until you reply, discard them, or close the topic.
- **Prune topic state on `socket.Closed(topic, reason)`**, which fires on
  client leave, disconnect, heartbeat timeout, `KickTopic`, and graceful stop.
- **Match `socket.Info(msg)` for server events** rather than mixing untrusted
  wire payloads into your internal message type.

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
import beryl/socket

pub type Message {
  JobFinished(String)
}

fn notify_socket(
  sender: socket.Sender(Message),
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

## Effects run in list order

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
`[KickTopic(topic), Push(topic, "last", payload)]` on a joined topic sends
`last` before delivering `Closed` and the terminal close frame.

## Next steps

- [Channel handlers](/guides/channels/): isolate multiple topic families with private state and workers
- [Error handling](/guides/error-handling/): callback panics, heartbeat timeouts, and rejected joins
- [WebSocket transport](/guides/websocket/): connect Ewe or Mist and inspect `ConnectSeed`
- [Runtime architecture](/architecture/runtime/): socket actors, effect ordering, and crash boundaries
