---
title: Coming from Phoenix
description: Map Phoenix Channels processes, callbacks, assigns, and Presence to both beryl APIs.
---

When configured with `wire.phoenix_codec()`, beryl speaks the same wire
protocol as Phoenix Channels (`phx_join`, refs, heartbeats,
`presence_state`/`presence_diff`), so Phoenix client libraries work without
changes. The server programming model is different. This page compares the
two systems.

To see the client work, run the
[official Phoenix Channels chat tutorial on beryl](/examples/#official-phoenix-tutorial-on-beryl).
The existing chatrooms server serves it at `http://localhost:8001/phoenix`.
Its official Phoenix client joins `room:lobby`, pushes `new_msg` with `{body}`,
and receives broadcasts without an adapter or serializer override.
Only the endpoint and browser import setup change. This demonstrates Channels
over WebSockets, not LiveView or all Phoenix features.

beryl gives you two layers, and Phoenix maps onto both:

- **`beryl/channel`, the channel layer:** This is the closest match and the
  recommended default for a Phoenix style app. Register one handler for each
  topic pattern. Each channel has callbacks and private state.
- **`beryl`, raw dispatch:** This is the core API. Define one `init`
  and `update` pair for the socket system. beryl runs them separately for each
  connected socket. Your `update` function owns topic dispatch.

[Choose an API](/choosing-an-api/) compares both APIs. Both support
colon-delimited topics, wildcard patterns, CRDT presence, `pg` PubSub,
and heartbeats. Both use the Phoenix JSON array format when configured with
`wire.phoenix_codec()`.

## Compare processes and state

In Phoenix, you declare a routing table in the socket module (such as
`channel "room:*", RoomChannel`), and the framework starts **one channel
process per joined topic**, running `join`, `handle_in`, `handle_info`, and
`terminate` over an untyped `socket.assigns` map.

beryl starts **one socket actor per connected socket** alongside a router actor
that tracks socket and topic indexes. With `beryl/channel`, each joined topic
also runs in its own worker process with a private typed state value, matching
Phoenix's per-topic isolation so a slow callback delays only its own topic
while the socket actor waits for `join` during startup. With raw dispatch,
there are no topic workers: a single `update` function handles every
`socket.Input(msg)` for that socket over one `model`.

beryl catches callback panics and isolates the close to the affected join or
topic, and an unexpected worker exit skips `on_terminate` just as a Phoenix
channel crash skips `terminate/2`. See
[When callbacks panic](/guides/error-handling/#when-callbacks-panic).

## Phoenix-to-beryl comparison

| Phoenix | beryl channel layer (`beryl/channel`) | beryl raw dispatch (`beryl`) |
| --- | --- | --- |
| `socket "/socket", UserSocket` in the Endpoint | `beryl_ewe` or `beryl_mist` mounted on your HTTP server | same |
| `UserSocket.connect(params, socket)` | transport `on_connect`; request data reaches `join` as `context.seed` | `init(info)`; request data is in `info.seed` |
| `channel "room:*", RoomChannel` routing table | the handler list passed to `channel.supervised` | topic pattern match in `update`, with `beryl/topic` helpers |
| One channel process per joined topic | one socket actor per connection and one worker process per joined topic, each with its own private state | one socket actor and one `model` per connection, covering all its topics |
| `socket.assigns` + `assign/3` | the channel's own `state` type, returned from each callback | your `model`, returned from each `update` |
| `join/3` callback | the handler's `join` callback | `socket.Join(topic, payload, reference)` |
| `{:ok, socket}` / `{:ok, reply, socket}` | `channel.accept(state)` / `accept(..) |> channel.with_reply(reply)` | `socket.AcceptJoin(reference, None)` / `socket.AcceptJoin(reference, Some(reply))` |
| `{:error, %{reason: ...}}` | `channel.reject(reason)` | `socket.RejectJoin(reference, reason)` |
| `handle_in/3` | `channel.on_message` | `socket.Message(topic, event, payload, reference)` |
| `{:reply, {:ok, payload}, socket}` | `channel.reply_ok(message.reply, payload)` / `channel.reply_error(message.reply, payload)` action | `socket.ReplyOk(reference, payload)` / `socket.ReplyError(reference, payload)` |
| `{:noreply, socket}` (no later reply) | `channel.next(state, [channel.discard_reply(message.reply)])` | `socket.discard_reply(reference)` |
| `socket_ref/1` + `Phoenix.Channel.reply/2` (reply later) | keep `Option(ReplyReference)` in the channel's state and call `reply_ok` from a later active callback | store the `ReplyReference` in your model, `socket.ReplyOk` from a later `update` turn |
| `push(socket, event, payload)` | `channel.push(event, payload)` action | `socket.Push(topic, event, payload)` effect |
| `broadcast!/3` | `channel.broadcast(event, payload)` action | `socket.Broadcast(topic, event, payload)` effect |
| `broadcast_from!/3` | `channel.broadcast_from(event, payload)` action | `socket.BroadcastFrom(topic, event, payload)` effect |
| `handle_info(msg, socket)` + `send(pid, msg)` | `channel.on_info` + `channel.notify(sender, msg)`; typed per channel | `socket.Info(msg)` + `socket.notify(sender, msg)`; typed per socket |
| `:after_join` self-send | `channel.with_actions` on the accepted join (ordered immediately after the ack) | order the effects after `AcceptJoin` in the same list |
| `terminate/2` | `channel.on_terminate`, which returns actions | `socket.Closed(topic, reason)` event, delivered on every exit path |
| `{:stop, reason, socket}` (ends one channel) | `channel.close(actions)` | `socket.KickTopic(topic)` |
| ending the whole socket | use raw dispatch | `socket.Stop(reason)` |
| `MyAppWeb.Endpoint.broadcast/3` from anywhere | `beryl.broadcast(sockets, topic, event, payload)` | same |
| `Phoenix.PubSub` | `beryl/pubsub`, also built on `pg` | same |
| `Phoenix.Presence.track/3` / `untrack/3` | `channel.presence_track(key, metadata)` / `channel.presence_untrack(key)` actions | `socket.PresenceTrack(topic, key, metadata)` / `socket.PresenceUntrack(topic, key)` effects |
| `Phoenix.Presence.update/4` | repeat `channel.presence_track(key, metadata)`; for standalone references, `presence.update(handle, reference, metadata)` | repeat `socket.PresenceTrack(topic, key, metadata)`; for standalone references, `presence.update(handle, reference, metadata)` |
| `push(socket, "presence_state", Presence.list(socket))` | `channel.push_presence("presence_state", presence_wire.encode_state)` | `socket.PushPresence(topic, "presence_state", presence_wire.encode_state)` |
| `intercept` / `handle_out` | no equivalent; create payloads before `broadcast`, or use `push` for one socket | no equivalent; use the same approach |

Phoenix names the wire fields `join_ref` and `ref`. In beryl's app-facing API,
use `socket.JoinReference`, `socket.ReplyReference`, and the `reference` argument
label. These opaque handles include unique runtime tokens; return the exact
handle from the input. The wire/codec API keeps Phoenix's field names.

## Compare room channel examples

The same channel in all three models. Phoenix first:

```elixir
defmodule MyAppWeb.RoomChannel do
  use Phoenix.Channel

  def join("room:" <> room_id, _payload, socket) do
    {:ok, %{room_id: room_id}, assign(socket, :room_id, room_id)}
  end

  def handle_in("ping", _payload, socket) do
    {:reply, {:ok, %{status: "ok"}}, socket}
  end

  def handle_in("typing", _payload, socket) do
    broadcast_from!(socket, "typing", %{})
    {:noreply, socket}
  end

  def handle_info({:tick, at}, socket) do
    push(socket, "tick", %{at: at})
    {:noreply, socket}
  end
end
```

The channel layer follows the same structure: one module per channel,
callbacks in that module, and per-topic state. It turns the imperative
`push` and `broadcast_from!` calls into ordered action values:

```gleam
import beryl/channel
import gleam/json

type State {
  State(room_id: String)
}

pub type Note {
  Tick(Int)
}

pub fn room() -> channel.Handler {
  channel.handler("room:*", fn(context: channel.JoinContext(Note)) {
    channel.accept(State(room_id: context.topic))
    |> channel.on_message(fn(state: State, message: channel.Message) {
      case message.event {
        "ping" ->
          channel.next(state, [
            channel.reply_ok(
              message.reply,
              json.object([#("status", json.string("ok"))]),
            ),
          ])

        "typing" ->
          channel.next(state, [
            channel.discard_reply(message.reply),
            channel.broadcast_from("typing", json.object([])),
          ])

        _ -> channel.next(state, [channel.discard_reply(message.reply)])
      }
    })
    |> channel.on_info(fn(state: State, note: Note) {
      let Tick(at) = note
      channel.next(state, [
        channel.push("tick", json.object([#("at", json.int(at))])),
      ])
    })
    |> channel.with_reply(
      json.object([#("room_id", json.string(context.topic))]),
    )
  })
}
```

Raw dispatch puts the same behavior in branches of one `case` and names the
topic on every effect:

```gleam
import beryl/socket
import gleam/json
import gleam/option.{Some}

pub type Message {
  Tick(Int)
}

pub type Model {
  Model(room_id: String)
}

fn init(_info: socket.ConnectInfo(Message)) -> #(Model, List(socket.Effect)) {
  #(Model(room_id: ""), [])
}

fn update(model: Model, input: socket.Input(Message)) -> socket.Next(Model) {
  case input {
    socket.Join("room:" <> room_id, _payload, reference) ->
      socket.Next(Model(room_id: room_id), [
        socket.AcceptJoin(
          reference,
          Some(json.object([#("room_id", json.string(room_id))])),
        ),
      ])

    socket.Message(_topic, "ping", _payload, Some(reference)) ->
      socket.Next(model, [
        socket.ReplyOk(reference, json.object([#("status", json.string("ok"))])),
      ])

    socket.Message(topic, "typing", _payload, reference) ->
      socket.Next(model, [
        socket.BroadcastFrom(topic, "typing", json.object([])),
        ..socket.discard_reply(reference)
      ])

    socket.Message(_, _, _, reference) ->
      socket.Next(model, socket.discard_reply(reference))

    socket.Info(Tick(at)) ->
      socket.Next(model, [
        socket.Push(
          "room:" <> model.room_id,
          "tick",
          json.object([#("at", json.int(at))]),
        ),
      ])

    socket.Join(..) | socket.Binary(..) | socket.Closed(..) ->
      socket.Next(model, [])
  }
}
```

Both beryl APIs differ from Phoenix in four key ways:

- **Pending replies consume capacity.** Because `channel.stay` and
  `channel.next` never release references automatically, you must either
  discard a reference you will not answer or store it in state for a later
  reply (the default channel message callback discards references).
- **Side effects are ordered values.** Instead of calling imperative `push`
  and `broadcast_from!` functions, a beryl callback returns a list that the
  runtime applies in order after the turn. Because one socket actor writes
  every frame for that WebSocket connection in list order, a join
  acknowledgment goes out on the wire ahead of any follow-up push (and arrives
  first on an intact connection).
- **Join acknowledgments are explicit and fail closed.** Rather than inferring
  an acknowledgment from `join/3`, you return `channel.accept` or
  `channel.reject` (or `AcceptJoin` / `RejectJoin` in raw dispatch); an
  unanswered join is rejected, and the channel layer rejects unmatched topics
  with `{"reason": "unmatched topic"}`.
- **Server-side messages are typed and scoped.** Phoenix's `handle_info`
  receives any Erlang term, whereas a channel's `on_info` receives only that
  channel's own `info` type delivered via `JoinContext.self` (and raw
  `Info(msg)` wraps the socket's `msg` type). beryl tracks which join owns a
  sender and drops stale deliveries if that join closes or rejoins.

## Assigns become a typed state value

Where Phoenix stores state in an untyped `socket.assigns` map, a beryl channel
uses a Gleam record you define:

```gleam
type State {
  State(room_id: String, username: String, joined_at: Int)
}
```

Instead of calling `assign/3`, each callback returns the updated state directly
(for example with `channel.next(State(..state, joined_at: now), actions)`).
Because every channel keeps its state type private, unrelated channels in the
same handler table can use completely different state types while the compiler
still checks every field access.

## Replace the `:after_join` self-send

A common Phoenix idiom sends `:after_join` to `self()` so presence tracking
runs after Phoenix sends the join reply:

```elixir
def handle_info(:after_join, socket) do
  {:ok, _} = Presence.track(socket, socket.assigns.user_id, %{status: "online"})
  push(socket, "presence_state", Presence.list(socket))
  {:noreply, socket}
end
```

In beryl, you can skip the self-send altogether by attaching follow-up actions
with `channel.with_actions`, which the runtime applies in list order right
after sending the join acknowledgment:

```gleam
channel.accept(state)
|> channel.with_actions([
  channel.presence_track(
    "user:" <> state.username,
    json.object([#("status", json.string("online"))]),
  ),
  channel.push_presence("presence_state", presence_wire.encode_state),
])
```

Because snapshot actions encode at the moment they run, `presence_state`
already includes the `presence_track` right before it (the same holds when you
place raw effects in one list after `AcceptJoin`). Presence mutations run
asynchronously in the runtime: this socket pauses to preserve its own action
order while other sockets keep progressing.

Phoenix's `terminate/2` maps to `channel.on_terminate`, which returns closing
actions so leave announcements and roster updates stay inside the channel:

```gleam
|> channel.on_terminate(fn(state: State, _reason) {
  [
    channel.presence_untrack("user:" <> state.username),
    channel.broadcast_presence("presence_state", presence_wire.encode_state),
  ]
})
```

The closing phase allows broadcasts, presence untracking, and presence
broadcasts, while active-only pushes, replies, and presence tracking are
rejected at compile time. See
[Handle channel termination](/guides/channels/#handle-channel-termination).

The wire payloads (`presence_state`, `presence_diff`) match Phoenix Presence's
format; see the [Presence guide](/guides/presence/) for setup and cross-node
replication.

## Broadcast from outside a socket

From a controller or background job, Phoenix uses
`MyAppWeb.Endpoint.broadcast("room:lobby", "notice", %{})`. In beryl, call
`beryl.broadcast` with the `Sockets` handle returned by `channel.supervised` or
`beryl.supervised`:

```gleam
beryl.broadcast(sockets, "room:lobby", "notice", json.object([]))
```

When PubSub is configured, `beryl.broadcast` distributes across the cluster in
the same way `Endpoint.broadcast` rides `Phoenix.PubSub`.

You can also use `beryl.broadcast` when a channel needs to send to **another**
topic. Because channel actions apply only to their own topic and the `Sockets`
handle is created after `supervised` returns, hold the handle in a small actor
and call it from channel callbacks as your layer's equivalent to
`Endpoint.broadcast/3`; see
[When to use raw dispatch or another process](/guides/channels/#when-to-use-raw-dispatch-or-another-process).

To message one specific channel (Phoenix: `send(channel_pid, msg)`), store the
`channel.Sender(info)` from `JoinContext.self` and call `channel.notify` so the
value arrives in `on_info`, or with raw dispatch store `ConnectInfo.self` and
call `socket.notify`.

## Next steps

- [Channel handlers](/guides/channels/): build handlers with private state, actions, and callbacks
- [Choose an API](/choosing-an-api/): compare channel handlers and raw dispatch
- [WebSocket transport](/guides/websocket/): mount Ewe or Mist for Phoenix clients
- [Presence](/guides/presence/): add `with_presence` and cross-node replication
