---
title: What is beryl?
description: How beryl models sockets, topics, and effects, and what it provides for real-time Gleam apps.
---

beryl is a **type-safe library for real-time Gleam channels and presence** on
the Erlang (BEAM) runtime.

## beryl's model in one minute

Each client connection is a **socket**. beryl starts one actor for that socket
and processes its inputs one at a time. The actor owns the socket's state, so a
slow callback delays only that socket.

The core raw-dispatch loop uses per-socket state, inputs, and effects:

1. A client joins a **topic** or sends a message.
2. beryl delivers that input to your code.
3. Your code returns the next state and effects such as accepting the join,
   replying, pushing an event, or broadcasting.
4. beryl applies those effects in list order.

beryl ships one runtime and two ways to program it.

The **channel layer** (`beryl/channel`) is the recommended default. It
organizes this loop by topic. A handler matches a topic pattern and creates
one channel with private state and callbacks for each accepted join. Each
callback returns the next state and ordered actions scoped to that channel.
The layer routes those actions through the same socket runtime:

```gleam
let assert Ok(#(sockets, child_specification)) =
  channel.supervised(
    beryl.config(wire.phoenix_codec()),
    handlers: [lobby.channel(), room.channel(), document.channel()],
  )
```

With **raw dispatch** (`beryl`), you own the loop directly. One `init`
function creates the state for each socket. One `update` function receives
every socket input and returns the next model and effects. Use it for one
topic family or for full control of routing and effect order:

```gleam
let assert Ok(#(sockets, child_specification)) =
  beryl.supervised(
    beryl.config(wire.phoenix_codec()),
    init: init,
    update: update,
  )
```

Add either child specification to your application's supervision tree. Keep
shared application state, such as room data or document contents, in your own
actors or services. See [Choose an API](/choosing-an-api/) for a comparison,
and the [tutorial](/tutorial/) for this model step by step.

## Real-time features beryl handles

Real-time features must coordinate state across many connected clients. These
features include chat rooms, live cursors, shared editing, and presence
indicators. beryl provides:

- **Channels:** Register one handler for each topic pattern. Each channel keeps
  private, typed state and a server-side message type (`beryl/channel`).
- **Raw dispatch:** Route all socket events in one typed `update` function.
  Match topic patterns such as `"room:*"`.
- **Presence:** Track connected users across Erlang nodes. A conflict-free
  replicated data type (CRDT) resolves joins and leaves that happen at the
  same time on different nodes.
- **PubSub:** Broadcast events across Erlang nodes with built-in `pg` process
  groups.
- **Groups:** Put topics in named groups for multi-topic broadcasts.
- **WebSocket servers:** Connect through Ewe or Mist and choose how beryl
  encodes messages.

You can use these features without running a separate message broker or database.

## How beryl keeps socket code safe

### Type safety first

beryl does not erase typed socket state to `Dynamic`. It does not use unchecked
coercion. With the channel layer, each channel defines private state and
server-side message types. The channel keeps these types inside its closures,
so unrelated channels can use one handler list. With raw dispatch, your socket
app defines one `Model` type and one `update` function. The Gleam compiler
checks each branch:

```gleam
import beryl/socket
import gleam/json
import gleam/option.{None}

pub type Model {
  Model(user_id: String, room_id: String)
}

fn update(model: Model, input: socket.Input(Nil)) -> socket.Next(Model) {
  case input {
    socket.Join("room:" <> room_id, _payload, reference) ->
      socket.Next(Model(..model, room_id: room_id), [socket.AcceptJoin(reference, None)])

    socket.Message(topic, "typing", _payload, reference) ->
      socket.Next(model, [
        socket.BroadcastFrom(
          topic,
          "typing",
          json.object([#("user_id", json.string(model.user_id))]),
        ),
        ..socket.discard_reply(reference)
      ])

    socket.Message(_, _, _, reference) ->
      socket.Next(model, socket.discard_reply(reference))

    socket.Join(_, _, _)
    | socket.Binary(_, _)
    | socket.Closed(_, _)
    | socket.Info(_) ->
      socket.Next(model, [])
  }
}
```

### One process per socket and joined topic

Each `beryl.Sockets` handle identifies one router actor and one actor for each
connected socket. The socket actor owns that socket's connection state and
frame writes, while the router maintains the socket and topic indexes. With
the channel layer, each joined topic runs its callbacks in its own worker
process, as in Phoenix. A separate OTP actor manages the presence CRDT.
PubSub uses Erlang `pg`.

### Phoenix client compatibility

The built-in `wire.phoenix_codec()` uses the Phoenix Channels JSON array
format: `[join_ref, ref, topic, event, payload]`. Phoenix client libraries can
use this format. The [Coming from Phoenix](/guides/coming-from-phoenix/) guide
compares Phoenix modules, callbacks, and assigns with both beryl APIs.

## Next steps

- [Build a live poll](/tutorial/) — learn beryl channel handlers, presence, and supervision step by step
- [Run the live poll](/quick-start/) — download the app and try it in your browser
- [Choose an API](/choosing-an-api/) — channel layer or raw dispatch
- [Coming from Elm and Lustre](/guides/coming-from-elm-and-lustre/) — map Model, Msg, update, and Effect onto beryl
- [Coming from Phoenix](/guides/coming-from-phoenix/) — map Phoenix Channels onto beryl
- [Channel handlers guide](/guides/channels/) — handlers, typed state, actions, and close behavior
- [Raw dispatch guide](/guides/dispatch/) — route topics, messages, and close events in one app
- [Supervision guide](/guides/supervision/) — recommended startup order and OTP supervision
- [Error handling guide](/guides/error-handling/) — rejected joins, rate limits, and more
- [Troubleshooting](/troubleshooting/) — symptom-first diagnostics
