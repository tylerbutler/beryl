---
title: What is beryl?
description: How beryl models channels, sockets, presence, and real-time state on the Erlang (BEAM) runtime.
---

beryl is a **type-safe library for real-time Gleam channels and presence** on
the Erlang (BEAM) runtime. It gives your application Phoenix-compatible
WebSocket topics, distributed presence, and multi-node PubSub without a
separate message broker or database.

## beryl's model in one minute

Each client opens one WebSocket connection, which beryl represents as a
**socket**. Over that connection, the client joins one or more named **topics**
such as `room:lobby` or `poll:demo`.

With the **channel layer** (`beryl/channel`), the recommended API for most
apps, you write one handler for each topic pattern. On each join, the matching
handler runs its `join` callback and either rejects the attempt or accepts it
with private, typed state. From that point on, each joined topic runs in its
own worker process:

1. A client sends an event on the topic, or another BEAM process sends a typed
   server-side message to the channel.
2. beryl delivers that input to the channel's `on_message`, `on_info`, or
   `on_presence` callback with the channel's current state.
3. The callback returns the next state and an ordered list of actions scoped to
   that topic, such as replying, pushing an event, broadcasting, or tracking
   presence.
4. The socket actor applies those actions in list order on the wire.

For example, a room handler can match `"room:*"`, accept valid room names with
private state, broadcast typing indicators to sibling subscribers, and notify
the room when a member leaves:

```gleam
import beryl/channel
import gleam/json

type State {
  State(room_id: String, user_id: String)
}

pub fn room() -> channel.Handler {
  channel.handler("room:*", fn(context: channel.JoinContext(Nil)) {
    case context.parameters {
      [room_id] if room_id != "" ->
        channel.accept(State(room_id: room_id, user_id: context.socket_id))
        |> channel.on_message(fn(state, message: channel.Message) {
          case message.event {
            "typing" ->
              channel.next(state, [
                channel.broadcast_from(
                  "typing",
                  json.object([#("user_id", json.string(state.user_id))]),
                ),
                channel.discard_reply(message.reply),
              ])

            _ -> channel.next(state, [channel.discard_reply(message.reply)])
          }
        })
        |> channel.on_terminate(fn(state, _reason) {
          [
            channel.broadcast(
              "left",
              json.object([#("user_id", json.string(state.user_id))]),
            ),
          ]
        })

      _ ->
        channel.reject(json.object([#("reason", json.string("invalid_room"))]))
    }
  })
}
```

Because each joined topic runs inside its own worker, a slow `on_message` or
`on_info` callback delays only that topic while heartbeats and sibling topics
on the same socket continue to run.

If your app serves a single topic family or needs one socket-wide state machine
with direct control over cross-topic routing and effect order, use **raw
dispatch** (`beryl`) instead. Raw dispatch skips the handler table and topic
workers: one `init` function builds the socket's initial model, and one
`update` function handles every input across all topics on that socket.

Both APIs run on the same socket runtime and return a `beryl.Sockets` handle
paired with a child specification for your application's supervision tree. Keep
shared domain state, such as room contents or poll totals, in your own OTP
actors so channels coordinate through them. To compare both styles side by
side, read [Choose an API](/choosing-an-api/). To build a working app with
`beryl/channel` and `beryl/presence`, follow the
[live-poll tutorial](/tutorial/); if you want a step-by-step walkthrough of raw
dispatch's `Model` and `update` loop, read
[Coming from Elm and Lustre](/guides/coming-from-elm-and-lustre/).

## Real-time features beryl handles

Real-time apps coordinate state across many open connections, whether they
power chat rooms, live polls, shared documents, or online rosters. beryl
handles the transport and coordination primitives on the BEAM:

- **Channels (`beryl/channel`):** Match topic patterns to self-contained
  handlers with private typed state, typed server-side messages, and lifecycle
  callbacks.
- **Presence (`beryl/presence`):** Track active sessions across Erlang nodes
  using a conflict-free replicated data type (CRDT) that reconciles joins and
  leaves happening at the same time on different nodes, and removes sessions
  when channels close or crash.
- **PubSub (`beryl/pubsub`):** Fan out topic events across connected Erlang
  nodes over built-in `pg` process groups.
- **Groups (`beryl/group`):** Organize topics into named groups for multi-topic
  broadcasts.
- **Raw dispatch (`beryl`):** Handle every event on a socket inside one typed
  `update` function if you need socket-wide state or cross-topic effect
  ordering.
- **WebSocket servers and codecs:** Plug into Ewe or Mist for WebSocket
  upgrades and pick how beryl encodes frames on the wire.

## How beryl keeps socket code safe

### Type safety first

Each `beryl/channel` handler keeps its private state type and server-side
message type sealed inside its registration closure, so handlers with different
state and message types can sit together in one `List(channel.Handler)` without
erasing values to `Dynamic` or using unchecked casts. In the `room()` handler
above, the Gleam compiler checks every pattern-match branch on `State` and
separates active actions (`Action(Active)`) from closing-phase actions
(`Action(Closing)`), rejecting pushes or replies inside `on_terminate` at
compile time.

Raw dispatch applies the same compile-time guarantees at the socket level: your
app defines one `Model` type and one `socket.Input(msg)` union, and the Gleam
compiler checks every branch in `update`. See the
[raw dispatch guide](/guides/dispatch/) for a full example.

### One process per socket and joined topic

Register your handlers once with `channel.supervised` to obtain a
`beryl.Sockets` handle and a child specification for your application
supervisor (or call `beryl.supervised` with `init` and `update` for raw
dispatch):

```gleam
import beryl
import beryl/wire

let assert Ok(#(sockets, child_specification)) =
  channel.supervised(
    beryl.config(wire.phoenix_codec()),
    handlers: [room()],
  )
```

That `beryl.Sockets` handle points to a supervised beryl subtree containing a
router actor and a socket supervisor. Each new client connection starts a
socket actor that owns protocol state, heartbeats, references, subscriptions,
and frame writes, while the router maintains the socket and topic indexes.

Under `beryl/channel`, each accepted topic runs in its own worker process
supervised by its socket actor, matching Phoenix Channels' isolation model.
The socket actor waits up to five seconds for `join` to finish; once the join
succeeds, topic workers run side by side without blocking sibling topics or
heartbeats. Beside the socket subtree, a separate OTP actor manages the
presence CRDT and Erlang `pg` distributes PubSub broadcasts across nodes.

### Phoenix client compatibility

Configuring beryl with `wire.phoenix_codec()` enables the Phoenix Channels wire
protocol: JSON array text frames (`[join_ref, ref, topic, event, payload]`),
Phoenix V2 binary frames, heartbeats, and `presence_state` / `presence_diff`
events. Existing Phoenix client libraries connect without a custom adapter or
serializer. For a module-by-module comparison of processes, callbacks, assigns,
and presence, read [Coming from Phoenix](/guides/coming-from-phoenix/).

## Next steps

- [Build a live poll](/tutorial/): learn channel handlers, presence, timers, and
  supervision across five runnable checkpoints
- [Run the live poll](/quick-start/): download the example app and try it in
  your browser in under two minutes
- [Choose an API](/choosing-an-api/): compare `beryl/channel` and raw dispatch
  by app structure
- [Coming from Phoenix](/guides/coming-from-phoenix/): map Phoenix Channels
  processes, callbacks, assigns, and Presence onto beryl
- [Coming from Elm and Lustre](/guides/coming-from-elm-and-lustre/): map
  `Model`, `Msg`, `update`, and `Effect` onto beryl
