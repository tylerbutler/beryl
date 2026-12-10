---
title: Build channel handlers
description: Build topic handlers with private state, typed server messages, ordered actions, and lifecycle callbacks.
---

`beryl/channel` is the **recommended default** for applications that serve
more than one topic namespace on a socket or follow a Phoenix Channels design.
You register a list of channel handlers, and beryl routes each join, client
message, server notification, and close to the handler that owns that topic.
When you want a single socket-wide model, raw binary frames, or direct control
over routing in one `update` function, use [raw dispatch](/guides/dispatch/)
instead. See [Choose an API](/choosing-an-api/) to compare both options.

:::note[No extra package]
The `beryl` package includes the `beryl/channel` module, so you only need
`beryl` and one transport. See [Installation](/installation/) for the
dependency setup.
:::

## Define a channel handler

A channel pairs a **topic pattern** with a typed `join` callback. When a client
joins a matching topic, your callback receives a `JoinContext` and either
rejects the request or accepts it with private state and lifecycle callbacks.

```gleam
// src/my_app/room_channel.gleam
import beryl/channel
import gleam/json

/// This channel's private state. Each joined topic has one value.
type State {
  State(room_id: String, username: String, sent: Int)
}

/// This channel's server-side message type.
type Note {
  Tick(Int)
}

pub fn room() -> channel.Handler {
  channel.handler("room:*", fn(context: channel.JoinContext(Note)) {
    let state =
      State(
        room_id: context.topic,
        username: context.socket_id,
        sent: 0,
      )

    channel.accept(state)
    |> channel.on_message(fn(state: State, message: channel.Message) {
      case message.event {
        "ping" ->
          channel.next(
            State(..state, sent: state.sent + 1),
            [
              channel.reply_ok(
                message.reply,
                json.object([#("sent", json.int(state.sent + 1))]),
              ),
              channel.broadcast_from("pinged", json.string(state.username)),
            ],
          )

        _ -> channel.next(state, [channel.discard_reply(message.reply)])
      }
    })
    |> channel.on_info(fn(state: State, note: Note) {
      let Tick(at) = note
      channel.next(state, [channel.push("tick", json.int(at))])
    })
    |> channel.on_terminate(fn(state: State, _reason) {
      [channel.broadcast("left", json.string(state.username))]
    })
    // Optional join reply and post-join actions (see "Run actions after a join").
    |> channel.with_reply(
      json.object([#("room", json.string(context.topic))]),
    )
    |> channel.with_actions([
      channel.broadcast("joined", json.string(state.username)),
    ])
  })
}
```

Because `channel.handler` erases the handler's internal `State` and `Note`
types behind closures and returns a plain `channel.Handler`, unrelated channel
modules compose cleanly in one list without sharing a model or message union.

## Start a channel system

`channel.supervised` accepts the same `beryl.Config` as `beryl.supervised`
(codec, rate limits, presence handle, PubSub, and logging) along with your
handler list. It returns a `beryl.Sockets` handle and a child specification for
your OTP supervision tree.

```gleam
// src/my_app.gleam
import beryl
import beryl/channel
import beryl/transport/server
import beryl/wire
import beryl_ewe
import ewe
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/otp/static_supervisor
import my_app/room_channel

pub fn handlers() -> List(channel.Handler) {
  [room_channel.room()]
}

pub fn main() -> Nil {
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_frame_rate(per_second: 35, burst: 70)
    |> beryl.with_message_rate(per_second: 30, burst: 60)

  let assert Ok(#(sockets, channel_specification)) =
    channel.supervised(config, handlers: handlers())
  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(channel_specification)
    |> static_supervisor.start()

  // `sockets` is an ordinary core handle: hand it to a transport, to
  // `beryl.broadcast`, and to `beryl.stop`.
  let assert Ok(_) =
    beryl_ewe.handler(
      sockets,
      server.default_config("/socket/websocket"),
      handle_http,
    )
    |> ewe.new
    |> ewe.listening(on: 8000)
    |> ewe.start

  process.sleep_forever()
}

fn handle_http(
  _req: request.Request(ewe.Connection),
) -> response.Response(ewe.Body) {
  response.new(404)
  |> response.set_body(ewe.Empty)
}
```

`beryl_ewe.handler` upgrades WebSocket requests on `/socket/websocket` and
forwards every other HTTP request to `handle_http`; see the
[WebSocket transport guide](/guides/websocket/#ewe) for routing regular pages
alongside WebSockets.

`channel.supervised` validates patterns and core settings before starting any
processes, returning `channel.ChildSpecificationError` (`InvalidPattern`,
`DuplicatePattern`, or `InvalidConfig`) when something is misconfigured. For
restart semantics, graceful shutdown, and supervising companion actors such as
presence and groups, see [Supervise beryl](/guides/supervision/).

## Match topics in registration order

Topics are colon-delimited strings, and handlers match them using three pattern
forms:

- **Exact strings** such as `"room:lobby"` match only that literal topic.
- **Trailing wildcards** such as `"room:*"` or `"*"` capture the entire
  remaining suffix, including any later colons.
- **Segment wildcards** such as `"document:*:ops"` or `"document:*:*"` match
  one colon-delimited segment per `*`.

Unsupported forms such as `"room:*:sub*"` or `"room:sub**"` are treated as
exact literal strings rather than wildcards. Every captured wildcard value
arrives in order in `context.parameters`, while exact patterns receive `[]`.

beryl checks handlers in **registration order**, so place specific patterns
ahead of broader wildcards:

```gleam
// A fragment of `handlers()`. See "Start a channel system" above.
[
  // Special-case one topic by putting it ahead of the wildcard.
  lobby_channel.lobby(),        // "room:lobby"
  room_channel.room(),          // "room:*"
  document_channel.document(),  // "document:*"
]
```

If `"room:*"` comes before `"room:lobby"`, the lobby handler can never match a
join. beryl rejects duplicate pattern strings at startup and automatically
rejects joins for unmatched topics with `{"reason": "unmatched topic"}`. For
startup error matching on `InvalidPattern(pattern, topic.TopicError)`, see
[Startup configuration errors](/guides/error-handling/#startup-configuration-errors).

## Keep typed state in each channel

Unlike Phoenix's untyped `socket.assigns` map, each beryl channel stores a
Gleam value of its own type that the compiler checks at every callback:

```gleam
type State {
  State(room_id: String, username: String, sent: Int)
}

// Inside the `join` callback:
channel.accept(State(room_id: context.topic, username: name, sent: 0))
```

Each accepted join runs in its own topic worker with an independent `State`
value, so a socket joined to both `room:general` and `room:random` keeps two
isolated states that beryl discards automatically when each topic closes.

### Keep room-wide state in your app

Channel state belongs to one accepted join rather than to the whole room, so
two clients on `room:general` each hold their own `State`. Keep per-join values
such as the current user, transient UI state, or a join sender in channel
state, and move shared mutable state into an application-owned OTP actor or
database whose handle you capture in the handler closure.

For example,
[`live_poll/store.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/store.gleam)
uses a single actor to serialize poll votes and membership tracking while
monitoring each calling worker so crashes cannot leak memberships, whereas
[`collab_document/document_store.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/collab_docs/src/collab_document/document_store.gleam)
enqueues CRDT merges asynchronously. Start with one owner for the invariant you
need and shard only after measuring contention. Do not use presence as a lock,
authorization source, or atomic room-capacity limiter; see
[Use presence for online state, not ownership](/guides/presence/#use-presence-for-online-state-not-ownership).

## Handle client and server messages

Attach callbacks to an accepted join with the `on_*` builders, each receiving
the channel's current state:

| Callback | Input | Signature |
|---|---|---|
| `on_message` | A client message on this topic | `fn(state, channel.Message) -> Next(state)` |
| `on_decoded_message` | A decoded client command or decode error | Registers `decode`, `handle`, and `on_error`; see [Typed client commands](#typed-client-commands) |
| `on_info` | A `channel.notify` message addressed to this join | `fn(state, info) -> Next(state)` |
| `on_presence` | This topic's initial roster and later changes | `fn(state, presence.Event) -> Next(state)` |
| `on_terminate` | A live worker handling this channel's close | `fn(state, socket.StopReason) -> List(Action(Closing))` |

Without callbacks, an accepted channel stays joined, discards incoming reply
references by default, and ignores notifications. Attaching a custom
`on_message` or `on_decoded_message` callback replaces that default reply
disposal, so every branch (including catch-all `_` branches) must reply to or
discard `message.reply`. Raw binary frames require
[raw dispatch](/guides/dispatch/), though binary frames that your codec decodes
into standard events still reach `on_message`.

Each `channel.Message` provides `event`, the raw `Dynamic` `payload`, and
`reply: Option(socket.ReplyReference)` (present only when the client requested
a reply). Store `context.topic` in state if later callbacks need it:

```gleam
channel.accept(initial_state)
|> channel.on_message(fn(state: State, message: channel.Message) {
  case message.event {
    "new_msg" ->
      channel.next(state, [
        channel.broadcast("new_msg", body(message.payload)),
        channel.reply_ok(message.reply, json.object([])),
      ])

    "typing" ->
      channel.next(state, [
        channel.discard_reply(message.reply),
        channel.broadcast_from("typing", json.object([])),
      ])

    _ -> channel.next(state, [channel.discard_reply(message.reply)])
  }
})
```

Every active callback returns a `channel.Next(state)`:

| Result | Behavior |
|---|---|
| `next(state, actions)` | Stay joined and apply active-phase actions in list order |
| `stay(state)` | Stay joined with no actions |
| `close(actions)` | Apply active-phase actions, run `on_terminate` with `socket.Normal`, and close only this topic (sibling channels and the socket stay open) |

Pending reply references count against socket capacity until you reply, discard
them with `channel.discard_reply(message.reply)`, or close the topic, because
`stay` and `next` do not release references automatically. For a deferred
reply, store the `ReplyReference` in state and answer it from a later callback
such as `on_info`. References are single-use capabilities scoped to their
socket: you can even forward one to a sibling channel on the same socket via
`channel.notify`, while guessed, stale, or cross-socket references do nothing.

### Typed client commands

Use `on_decoded_message` when you want to decode event names and payloads into
a custom command type before running handler logic:

```gleam
channel.accept(initial_state)
|> channel.on_decoded_message(
  decode: decode_command,
  handle: handle_command,
  on_error: handle_invalid_message,
)
```

| Function | Signature |
|---|---|
| `decode_command` | `fn(String, Dynamic) -> Result(Command, CommandError)` |
| `handle_command` | `fn(State, Command, Option(ReplyReference)) -> Next(State)` |
| `handle_invalid_message` | `fn(State, CommandError, Option(ReplyReference)) -> Next(State)` |

beryl runs the decoder inside the topic worker, routes `Ok` values to `handle`,
and routes `Error` values to `on_error` along with the original optional
`ReplyReference`. You control the failure policy in `on_error` (reply with an
error, push an error, discard, or close the topic), and decode failures do not
close the WebSocket connection. Registering `on_message` and
`on_decoded_message` targets the same slot, so the last registration wins. See
[`examples/live_poll/src/live_poll/channel_handler.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/channel_handler.gleam)
for a complete example pairing typed commands with outbound encoders.

## Return actions from callbacks

Actions target **this channel's own topic**, except replies and discards, which
follow the supplied reference on the same socket. Return actions in the exact
order clients should observe them:

| Action | Effect |
|---|---|
| `push(event, payload)` | Send a server-initiated event to this socket on this topic |
| `broadcast(event, payload)` | Send to every subscriber of this topic, including this socket |
| `broadcast_from(event, payload)` | Send to every subscriber of this topic except this socket |
| `reply_ok(reply, payload)` | Send a success reply when `reply` is `Some`; no effect for `None` |
| `reply_error(reply, payload)` | Send an error reply with the same optional-reference behavior |
| `discard_reply(reply)` | Release an unanswered reply reference without sending a frame |
| `presence_track(key, metadata)` | Track this socket under `key` and emit a `presence_diff` join |
| `presence_untrack(key)` | Untrack `key` and emit a `presence_diff` leave |
| `push_presence(event, encode)` | Push a presence snapshot for this topic to this socket |
| `broadcast_presence(event, encode)` | Broadcast a presence snapshot for this topic to all subscribers |

Presence actions require `beryl.with_presence_handle` on the config; without
it, the runtime drops them with a warning. For the standard Phoenix presence
join flow, attach `channel.with_presence(key: ..., metadata: ...)` instead of
building `presence_track` and `push_presence` by hand; see
[Add presence to a channel](/guides/presence/#add-presence-to-a-channel). To
react to roster changes inside the channel worker, register
`channel.on_presence`; see
[React to presence changes](/guides/presence/#react-to-presence-changes-in-a-channel).

### Clients observe action list order

The socket actor applies actions sequentially in list order. Although an
asynchronous presence action pauses this socket while other sockets continue,
remaining actions resume in order once it completes. Snapshot encoders in
`push_presence` and `broadcast_presence` run when their action is applied, so
placing `presence_track` or `presence_untrack` earlier in the list guarantees
the snapshot includes that change:

```gleam
[
  channel.presence_track(state.username, metadata(state)),
  channel.broadcast_presence("presence_list", presence_helpers.encode_users),
]
```

## Run actions after a join

Attach post-join work with `channel.with_actions` instead of sending a
self-notification during `join`:

```gleam
channel.accept(state)
|> channel.with_reply(reply)
|> channel.with_actions([
  channel.presence_track(state.username, metadata(state)),
  channel.broadcast("new_msg", joined_message(state)),
  channel.broadcast_presence("presence_list", encode_users),
])
```

The runtime sends the join acknowledgment before running these actions, so a
push or presence snapshot can never overtake the join reply on the wire.
`with_actions` appends when called more than once and leaves `channel.reject`
unchanged. Keep in mind that action ordering is per socket rather than a
cross-socket transaction, so serialize shared capacity checks in an
application-owned actor.

## Read `JoinContext` and use its typed sender

Each `join` callback receives a `channel.JoinContext(info)` built specifically
for that join:

| Field | Type | Description |
|---|---|---|
| `socket_id` | `String` | Unique ID of the joining socket |
| `seed` | `socket.ConnectSeed` | Transport request data: path, query, headers, and `on_connect` metadata |
| `self` | `channel.Sender(info)` | Typed sender targeting this join's topic worker |
| `topic` | `String` | Concrete topic being joined |
| `parameters` | `List(String)` | Wildcard captures in pattern order; exact patterns receive `[]` |
| `payload` | `Dynamic` | Raw client join payload |

Because each channel runs inside its own topic worker with its own `JoinContext`
rather than a shared socket `ConnectInfo`, every channel keeps its state and
server-message type private. External processes deliver typed events to `on_info`
by calling `channel.notify(sender, message)`:

```gleam
pub type Note {
  Tick(Int)
}

// Call from a timer, application actor, or HTTP handler:
let assert Ok(Nil) = channel.notify(sender, Tick(1))
```

A sender targets only the exact join that created it and never delivers to a
later rejoin of the same topic. `channel.notify` returns an admission `Result`
(`Ok(Nil)` means queued in the worker, not finished); when the worker is full,
closed, or gone, handle the `overload.AdmissionError` rather than building an
unlimited retry queue. Call `channel.queue_snapshot(sender)` to read the
worker's current queue occupancy without waiting for it, and see
[Overload handling](/guides/overload/) for worker queue limits and admission
errors.

## Handle channel termination

When a topic closes normally (via `phx_leave`, rejoin, `close([])`, disconnect,
heartbeat timeout, graceful `beryl.stop`, or a caught callback panic), a live
worker runs `on_terminate(state, reason)` once before stopping. Closing-phase
actions are checked at compile time: you may return `broadcast`,
`broadcast_from`, `presence_untrack`, and `broadcast_presence`, while
active-only actions such as `push`, `reply_ok`, and `presence_track` do not
type-check.

```gleam
channel.accept(initial_state)
|> channel.on_terminate(fn(state: State, _reason) {
  [
    channel.broadcast("new_msg", departure(state)),
    channel.presence_untrack(state.username),
    channel.broadcast_presence("presence_list", encode_users),
  ]
})
```

Put `presence_untrack` ahead of `broadcast_presence` so the encoded snapshot
reflects the removal; the runtime's own automatic presence cleanup runs after
your termination actions. Termination actions still go through callback and
socket queue admission limits, so if admission fails, beryl logs the rejection
and finishes closing without applying them.

`on_terminate` cannot run if the worker dies abruptly, exceeds its cleanup
timeout (five seconds on normal close, one second per worker on graceful stop),
or loses its socket actor or supervision tree. When cleanup is mandatory, have
a surviving application owner monitor the worker process (as
`live_poll/store.gleam` does) and keep `on_terminate` for prompt normal
teardown. For callback panic isolation across every channel callback, see
[When callbacks panic](/guides/error-handling/#when-callbacks-panic).

## When to use raw dispatch or another process

### Publish to other topics

Channel actions apply only to their own topic, so a `room:general` handler
cannot broadcast directly to `lobby`. To publish across topics, call
`beryl.broadcast`, `beryl.broadcast_from`, or `group.broadcast` with the
`Sockets` handle returned by `channel.supervised`. Because you construct
handlers before `channel.supervised` returns that handle, store the handle in a
small publisher actor (as
[`examples/showcase`](https://github.com/tylerbutler/beryl/tree/main/examples/showcase)
does for its `lobby` room list) and capture that actor's reference when you
build the handler list. Shared dependencies such as a store, presence handle,
or groups actor are captured in handler closures the same way.

### Send typed updates from another process

Pass `context.self` to any producer that accepts a `channel.Sender(info)` or a
callback returning `channel.notify`'s admission result. A `channel.Sender` is
not a BEAM `Subject`, so if an existing producer accepts only a `Subject`,
adapt it in an application-owned process that handles conversion, admission
errors, and cleanup when the join ends.

### Use raw dispatch for the whole endpoint

`channel.supervised` and `beryl.supervised` configure separate socket runtimes,
so choose one API per `beryl.Sockets` endpoint rather than mixing hand-written
`update` logic into a channel system. Endpoints that need undecoded raw binary
frames (`socket.Binary`), a single socket-wide model, or whole-socket
`socket.Stop` should use [raw dispatch](/guides/dispatch/).

### Keep slow work out of `join`

Because each joined topic runs in its own worker process, slow message or info
callbacks delay only that topic while sibling topics on the same socket keep
running. The socket actor still waits up to five seconds for `join` to return;
if `join` exceeds that timeout, beryl rejects the join with
`{"reason": "join crashed"}` while keeping the WebSocket connection open. Keep
`join` fast and deliver slow database or HTTP results later through
`channel.notify`. Actions within one topic keep their exact list order, while
frames from different topics on the same socket can interleave; see
[Socket processes & restarts](/architecture/runtime/) for runtime concurrency
details.

## Next steps

- [Build a live poll](/tutorial/): five-chapter tutorial using channel handlers, presence, timers, and supervision
- [Presence](/guides/presence/): add `with_presence` and `on_presence` to your channels
- [Error handling](/guides/error-handling/): rejected joins, payload errors, callback panics, and startup validation
- [Raw dispatch](/guides/dispatch/): core `beryl.supervised` API for socket-wide state and raw binary frames
