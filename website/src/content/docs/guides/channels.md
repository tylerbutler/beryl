---
title: Build channel handlers
description: Build topic handlers with private state, typed server messages, ordered actions, and lifecycle callbacks.
---

`beryl/channel` is the **recommended default** for applications that serve
more than one topic namespace on a socket, or that follow a Phoenix Channels
design. Register a list of channel handlers. The layer routes each join,
message, server message, and close to the correct channel. For one topic
family and complete control over routing, use
[raw dispatch](/guides/dispatch/), the core API under the channel layer. See
[Choose an API](/choosing-an-api/) to decide.

:::note[No extra package]
The `beryl` package includes the `beryl/channel` module. Applications need
`beryl` and one transport. See
[Installation](/installation/) for the dependency block.
:::

## Define a channel handler

A channel is a **topic pattern** plus a typed `join` callback. The `join`
callback receives one context value. It rejects the join or accepts it with
private state and callbacks.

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
      channel.next(
        State(..state, sent: state.sent + 1),
        [
          channel.discard_reply(message.reply),
          channel.broadcast_from(message.event, json.int(state.sent + 1)),
        ],
      )
    })
    |> channel.on_info(fn(state: State, note: Note) {
      let Tick(at) = note
      channel.next(state, [channel.push("tick", json.int(at))])
    })
    |> channel.on_terminate(fn(state: State, _reason) {
      [channel.broadcast("left", json.string(state.username))]
    })
    |> channel.with_reply(
      json.object([#("room", json.string(context.topic))]),
    )
    |> channel.with_actions([
      channel.broadcast("joined", json.string(state.username)),
    ])
  })
}
```

`State` and `Note` stay private. `channel.handler` returns a
`channel.Handler`, not a generic value. Unrelated channels can therefore use
one handler list.

## Start a channel system

`channel.supervised` takes the same `beryl.Config` as `beryl.supervised`. The
config contains the codec, rate limits, presence handle, PubSub, and logging.
`channel.supervised` also takes the handler table. It returns a
`beryl.Sockets` handle and a child specification for the application
supervision tree.

```gleam
// src/my_app.gleam
import beryl
import beryl/transport/server
import beryl/wire
import beryl/channel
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

`handle_http` is the HTTP fallback. `beryl_ewe.handler` routes WebSocket
upgrades on the configured path to beryl. It sends all other requests to
`handle_http`. The
[WebSocket transport guide](/guides/websocket/#ewe)
shows how to serve pages from this function.

`supervised` reports eager validation failures as
`channel.ChildSpecificationError`:

| Variant | Meaning |
|---|---|
| `InvalidPattern(pattern, reason)` | A handler pattern is invalid |
| `DuplicatePattern(pattern)` | The same pattern was registered twice |
| `InvalidConfig(beryl.ConfigError)` | The core's eager config validation failed |

The channel layer uses the core child processes, restart policy, and
`beryl.stop` behavior; see [Supervise beryl](/guides/supervision/). The
application starts and supervises PubSub, presence, and group actors, and
passes their handles to `beryl.Config`. After a runtime crash, the handle
keeps working for new connections, but every live channel is gone: clients
reconnect and rejoin, and each join runs again.

## Match topics in registration order

Patterns use beryl topic syntax, such as `"room:lobby"`, `"room:*"`,
`"document:*:ops"`, and `"*"`. The layer checks patterns in
**registration order**. The first match owns the topic.

A bigger `handlers()` returns one entry per channel module:

```gleam
// A fragment of `handlers()`. See "Start a channel system" above.
[
  // Special-case one topic by putting it ahead of the wildcard.
  lobby_channel.lobby(),        // "room:lobby"
  room_channel.room(),          // "room:*"
  document_channel.document(),  // "document:*"
]
```

Patterns can overlap. Put `"room:lobby"` before `"room:*"` to give the lobby a
separate channel. Put specific patterns first. If `"room:*"` comes first, the
lobby handler cannot receive a join. The layer cannot detect this routing
error. It rejects duplicate pattern strings because the second handler cannot
receive a join. It also rejects unmatched topics with
`{"reason": "unmatched topic"}`.

`InvalidPattern` contains the core
[`topic.TopicError`](/reference/api/beryl-topic/) instead of a string, so you
can match on the reason. Name each variant explicitly so the compiler
identifies the matches that need an update when the API adds a variant:

```gleam
Error(channel.InvalidPattern(pattern, topic.EmptyTopic)) ->
  panic as { "channel pattern " <> pattern <> " is empty" }
Error(channel.InvalidPattern(pattern, topic.InvalidFormat(detail))) ->
  panic as { "invalid channel pattern " <> pattern <> ": " <> detail }
```

The same rule applies to
`beryl.InvalidTopicPattern(pattern, reason)`, which nests the identical
`topic.TopicError`.

`supervised` first checks pattern syntax in registration order. It then checks
for duplicate strings in the same order. Both checks happen before it builds
the supervised child processes.

## Keep typed state in each channel

Phoenix keeps per-channel state in `socket.assigns`, a map of atoms to
untyped terms. A beryl channel keeps a **value of its own type**, chosen
by the channel and known to the compiler:

```gleam
type State {
  State(room_id: String, username: String, sent: Int)
}

// Inside the `join` callback:
channel.accept(State(room_id: context.topic, username: name, sent: 0))
```

`channel.handler` keeps the state in its callbacks. Each `channel.next` result
creates the next callbacks with the new state. The layer does not convert the
state to `Dynamic` or use unchecked conversion. One `List(Handler)` can
therefore contain channels with unrelated state types.

The layer keeps **one instance per joined topic**. A socket joined to
`room:general` and `room:random` has two independent `State` values, and
the layer prunes an instance when its topic closes. You do not write
cleanup code for the state itself.

### Keep room-wide state in your app

Channel state is private to one accepted join, not shared by the room. Two
clients on `room:general` get two `State` values, even when they join the same
topic. Use channel state for per-join data such as the current user, transient
UI state, or a typed sender for that join.

When several joins must share one mutable value or one writer, move that state
into an application-owned process or store and capture its handle in the
handler closure. Add a room-wide or domain owner only when you have a real
shared invariant to protect.

The examples show two common choices.
[`live_poll/store.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/store.gleam)
keeps one in-memory actor that serializes `get`, `vote`, and `close` calls with
`join` and `leave` updates. It monitors each membership's calling process, so
worker loss removes membership even when `on_terminate` cannot run. A raw socket
process can own memberships in several rooms. Callers that use `get`, `vote`,
or `close` wait for that actor before they continue.
[`collab_document/document_store.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/collab_docs/src/collab_document/document_store.gleam)
also keeps one in-memory actor, but `merge_state` only enqueues a merge and
returns. OR-Map merges still converge, but another process can read before that
merge runs, so there is no cross-process read-after-write guarantee.

Do not shard these example stores unless measurement shows real contention.
Start with one owner for the invariant you need.

Presence is not that owner. Use presence for ephemeral online state, not for
locks, authorization, durable membership, or atomic capacity checks. See
[Presence](/guides/presence/#use-presence-for-online-state-not-ownership).

## Handle client and server messages

Add callbacks to an accepted join with the `on_*` builders. Each callback
receives the channel's current state:

| Callback | Input | Signature |
|---|---|---|
| `on_message` | A client message on this topic | `fn(state, channel.Message) -> Next(state)` |
| `on_decoded_message` | An application-decoded client command or decode error | Registers `decode`, `handle`, and `on_error`; see [Typed client commands](#typed-client-commands) |
| `on_info` | A `notify` addressed to this join | `fn(state, info) -> Next(state)` |
| `on_presence` | This topic's initial roster and later changes | `fn(state, presence.Event) -> Next(state)` |
| `on_terminate` | A live worker handling this channel's close | `fn(state, socket.StopReason) -> List(Action(Closing))` |

Without callbacks, `channel.accept(state)` stays joined and does nothing. The
default message callback discards reply references without a wire reply.
Unhandled server-side notifications have no effect.
For raw binary frames, use [raw dispatch](/guides/dispatch/).

A `channel.Message` has `event`, the raw `payload` as `Dynamic`, and
`reply: Option(socket.ReplyReference)`, which is present only when the client asked for a
reply. Store `context.topic` in channel state when a callback needs it:

```gleam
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

Every callback answers with a `channel.Next(state)`:

| Result | Behavior |
|---|---|
| `next(state, actions)` | Stay joined, applying the active-phase actions in order |
| `stay(state)` | Stay joined with no actions |
| `close(actions)` | Apply active-phase actions, then leave this channel |

A pending reply reference consumes socket capacity until you reply, discard it, or
close the topic. `stay` and `next` do not release it on their own. If a custom
handler will not answer a message, return `discard_reply(message.reply)`.
For a deferred reply, keep the reference in your state and reply from a later callback,
such as `on_info`.

The exact live reply reference is a single-use capability on its socket.
A handler may pass it to a sibling topic's handler on the same socket, for
example through a typed `channel.notify`. That handler may call `reply_ok`,
`reply_error`, or `discard_reply` with it. Replies keep the original topic,
join reference, and message reference. Guessed, stale, and cross-socket
references have no effect. Reconstructing the wire fields does not recreate
the capability.

`close` applies its actions first and then closes the topic, so a
farewell broadcast still reaches the topic's subscribers.

### Typed client commands

Use `on_decoded_message` to separate event and payload decoding from your
application callback:

```gleam
channel.accept(initial_state)
|> channel.on_decoded_message(
  decode: decode_command,
  handle: handle_command,
  on_error: handle_invalid_message,
)
```

Provide these functions with your own command and error types:

| Function | Signature |
|---|---|
| `decode_command` | `fn(String, Dynamic) -> Result(Command, CommandError)` |
| `handle_command` | `fn(State, Command, Option(ReplyReference)) -> Next(State)` |
| `handle_invalid_message` | `fn(State, CommandError, Option(ReplyReference)) -> Next(State)` |

The decoder receives the event name and payload together. beryl calls it in
the topic worker, after protocol routing and admission. Successful decoding
calls `handle`; failed decoding calls only `on_error`. Both callbacks receive
the exact original optional reply handle. Reply, discard it, or store it for a
later turn. An unanswered handle still consumes socket capacity.

You must supply `on_error`, including a policy for messages without a reply
reference. You can push an error, ignore the input, or close this topic.
The adapter does not close the connection on decode failure. Your actions
follow the same order and phase rules as `on_message` actions, and decoder and
callback panics close only this topic, as an `on_message` panic does.

`on_message` and `on_decoded_message` replace the same callback. The last
registration wins in either direction, including repeated calls to the same
builder. A rejected join stays rejected. Command and error types stay in
closures, so channels with unrelated types can share one `List(Handler)`.

The [Live Poll channel](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/channel_handler.gleam)
uses this adapter for `GetState`, `Vote(Choice)`, and `Close`. Its
[decoder](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/poll.gleam)
reports unknown events and invalid vote choices. The channel keeps the
tutorial's policy of discarding unsupported input, with or without a reference.

For outbound messages, keep domain types and total encoders in your
application. Live Poll's `encode_event` returns `#(String, Json)` for each
`ServerEvent`. It passes that pair to the `push`, `broadcast`, or
`broadcast_from` action. Its reply encoders return `Json`, and `reply_ok`
and `reply_error` retain status and correlation. Presence actions still use
their own schemas and apply-time encoders.

These types check the server callback boundary. They do not prove that clients
conform, that subscribers agree on a schema, or that a reply has a
request-specific type.

## Return actions from callbacks

Actions target **this channel's own topic**, except replies and discards, which
follow the supplied reference on the same socket. Constructor functions return
one action. Put actions in a list in the order clients should observe them:

| Action | Effect |
|---|---|
| `push(event, payload)` | Server-initiated message to this socket on this topic |
| `broadcast(event, payload)` | To every subscriber of this topic, including this socket |
| `broadcast_from(event, payload)` | To every subscriber except this socket |
| `reply_ok(reply, payload)` | Success reply when `Message.reply` is `Some`; no effect for `None` |
| `reply_error(reply, payload)` | Error reply with the same optional-reference behavior |
| `discard_reply(reply)` | Release an intentionally unanswered reply handle without a wire reply |
| `presence_track(key, metadata)` | Track this socket under `key` and emit the `presence_diff` join |
| `presence_untrack(key)` | Untrack and emit the `presence_diff` leave |
| `push_presence(event, encode)` | Presence snapshot for this topic, to this socket |
| `broadcast_presence(event, encode)` | Presence snapshot for this topic, to every subscriber |

No action names a topic. Pushes, broadcasts, and presence actions apply to the
channel that returned them. For cross-topic publishing, use the external APIs described in
[When to use raw dispatch or another process](#when-to-use-raw-dispatch-or-another-process).

Presence actions need a presence handle on the config
(`beryl.with_presence_handle`); without one they are dropped with a
warning, exactly as the equivalent core effects are.

For the standard Phoenix presence flow, add `channel.with_presence` to an
accepted join instead of assembling the track and snapshot actions yourself:

```gleam
channel.accept(state)
|> channel.with_presence(key: state.username, metadata: metadata(state))
```

This is shorthand for `presence_track` followed by `push_presence` with the
Phoenix event name and encoder. See
[Add presence to a channel](/guides/presence/#add-presence-to-a-channel).

To react on the server, register `channel.on_presence`. It receives a
`presence.Snapshot` first, then topic-scoped `presence.Changed` events, and
returns the same `Next(state)` as other callbacks. Observation is independent
of tracking. See [React to presence changes](/guides/presence/#react-to-presence-changes-in-a-channel)
for the initial roster, update, and failure contracts.

### Clients observe action list order

The runtime applies channel actions in list order. Each action maps to one core
`socket.Effect`. An asynchronous presence effect can pause this socket while
other sockets continue. The remaining actions resume after the effect
completes.

The `encode` callbacks of `push_presence` and `broadcast_presence` run
**when the action is applied**, so a snapshot already reflects any
`presence_track` or `presence_untrack` earlier in the same list:

```gleam
[
  channel.presence_track(state.username, metadata(state)),
  channel.broadcast_presence("presence_list", presence_helpers.encode_users),
]
```

## Run actions after a join

`channel.with_actions` attaches ordered actions to an accepted join. They
are emitted with the acknowledgment and applied strictly after it:

```gleam
channel.accept(state)
|> channel.with_reply(reply)
|> channel.with_actions([
  channel.presence_track(state.username, metadata(state)),
  channel.broadcast("new_msg", joined_message(state)),
  channel.broadcast_presence("presence_list", encode_users),
])
```

This ordering has two consequences:

- **The acknowledgment always reaches the wire first.** The socket is
  already subscribed to the topic when the join's own actions run, so a
  `push` cannot overtake its own join reply.
- **Effect order is per socket, not a cross-socket transaction.** If an
  action starts asynchronous presence work, the runtime may process other
  sockets while this one waits. Use application-owned synchronous state for
  an atomic capacity reservation.

`with_actions` appends, so it composes with itself, and it returns
`channel.reject` results unchanged: a refused join has no topic to act on.

Use join actions instead of sending `notify` to the same channel from `join`.
`notify` schedules a later input. Join actions stay directly after the join
acknowledgment.

## Read `JoinContext` and use its typed sender

The `join` callback receives a `channel.JoinContext(info)`:

| Field | Type | Description |
|---|---|---|
| `socket_id` | `String` | Unique id of the socket that is joining |
| `seed` | `socket.ConnectSeed` | Request data the transport assembled before the upgrade: path, query, headers, and any `on_connect` metadata |
| `self` | `channel.Sender(info)` | This channel instance's own typed sender |
| `topic` | `String` | Concrete topic being joined |
| `parameters` | `List(String)` | Wildcard captures in pattern order; exact patterns receive `[]` |
| `payload` | `Dynamic` | Raw client join payload |

The layer builds one `JoinContext` for each join. It is not the core
`socket.ConnectInfo`. The layer owns the socket model and message type. This
lets channels keep private state and private message types. Each join receives
the required connection data and a sender for that join.

`channel.notify(sender, message)` delivers `message` to that channel's
`on_info` callback with its type intact:

```gleam
pub type Note {
  Tick(Int)
}

// Call from a timer, application actor, or HTTP handler:
let assert Ok(Nil) = channel.notify(sender, Tick(1))
```

This mechanism does not use casts. `notify` keeps the value in a typed
function and sends it to the worker process of that join. Only that join can
read the value during delivery. No mailbox stores the typed value between
turns.

Because `notify` admits work to the channel's worker queue, it reserves worker
capacity before publication. Gleam does not guarantee how many bytes a sealed
function retains, so limit application payload sizes as well as queue item
counts.

### Senders from closed or rejoined channels

A sender applies only to the join that produced it. `notify` returns an
admission Result. Queue saturation and a closed or unavailable worker return
an error. `Ok(Nil)` confirms admission, not callback completion. Accepted
messages retain their queue order; the runtime does not combine them.

A long-lived process can keep a sender but cannot use it to reach a different
join. Handle errors when the target is gone or full; do not build an unlimited
retry queue. See [overload handling](/guides/overload/).

Use `notify` to schedule a **later** turn, including from another process. Put
work that must occur during the join in
[actions after a join](#run-actions-after-a-join).

## Handle channel termination

When the worker is alive and can finish its queued work, `on_terminate` runs
once after `phx_leave`, rejoin, `close([])`, socket disconnect, heartbeat timeout,
or graceful `beryl.stop`. A caught callback panic also runs it with the state
from before that callback. A rejected join has no accepted channel to clean up.

The callback cannot run after the worker dies, including an untrappable kill
or loss of its socket actor or supervision tree. A blocked worker can be killed
before cleanup starts or finishes. Normal closes allow five seconds for queued
work and cleanup; graceful stop allows at most one second per worker.
Cleanup is therefore not guaranteed.

Put required resource cleanup in a surviving application owner that monitors
the worker. Live Poll's store monitors the process that calls `store.join` and
removes its memberships on exit. Its `on_terminate` callback still calls
`store.leave` for prompt normal cleanup, but a killed worker cannot leave an
empty poll behind.

Cleanup runs even when socket output capacity is full. The runtime checks the
returned actions against the callback and socket queue limits. If they do not
fit, it logs an admission rejection and closes without those actions.

The runtime converts the returned actions to effects during the turn that
closes the topic,
right after the instance has been removed. Closing-phase lists can contain
`broadcast`, `broadcast_from`, `presence_untrack`, and
`broadcast_presence`. Active-only pushes, replies, presence tracking, and
presence pushes do not type-check in `on_terminate`.

Put a leave announcement and updated roster here instead of sending them from
code outside the channel:

```gleam
|> channel.on_terminate(fn(state: State, _reason) {
  [
    channel.broadcast("new_msg", departure(state)),
    channel.presence_untrack(state.username),
    channel.broadcast_presence("presence_list", encode_users),
  ]
})
```

Put `presence_untrack` before `broadcast_presence`. The runtime encodes the
snapshot after it applies the untrack, so the roster is current. The runtime
also removes presence entries when the topic closes. That removal occurs after
`Closed`, not before your actions.

## When channel callbacks run

The socket actor owns the connection and writes every frame. Each accepted
join runs in its own topic worker, which holds the channel state and runs its
callbacks.

```mermaid
sequenceDiagram
  participant Client
  participant Socket as socket actor
  participant Worker as topic worker
  Client->>Socket: phx_join "room:lobby"
  Socket->>Socket: first matching pattern wins
  Socket->>Worker: start worker, run join(JoinContext)
  Worker-->>Socket: accept(state) |> on_message(..) |> with_reply(reply)
  Socket-->>Client: phx_reply ok, then the join's actions
  Client->>Socket: event on "room:lobby"
  Socket->>Worker: on_message(state, Message)
  Worker-->>Socket: next(state', actions)
  Socket-->>Client: actions, in order
  Client->>Socket: phx_leave / disconnect
  Socket->>Worker: on_terminate(state, reason)
  Worker-->>Socket: closing-phase actions
```


<a id="crash-behavior"></a>

## When callbacks panic

An app panic does not stop the runtime. The core limits the effect based on
where the panic occurred:

| Panic in | Effect |
|---|---|
| `join` | That join is rejected; the socket survives |
| `on_message` | The runtime closes that topic with `phx_error` and runs `on_terminate`. Other topics on the socket continue |
| `on_decoded_message` (decoder or callback) | Same as `on_message` |
| `on_info` | The runtime closes that topic with `phx_error` and runs `on_terminate`. Other topics on the socket continue |
| `on_presence` | The runtime closes that topic with `phx_error`. Rejoin to get a fresh snapshot |
| `on_terminate` | The runtime logs the panic and completes the close without its actions. It still runs termination actions for sibling channels |

Each topic runs in its own worker process. A panic in a callback keeps the
state from before that callback, so `on_terminate` still sees it. Once
`on_terminate` finishes, the worker stops, and a sender for that join can no
longer reach it.

If the worker stops unexpectedly instead, the runtime closes the topic with
`phx_error` without running `on_terminate`, because the worker held the
channel state. The client must rejoin. The runtime also kills a worker that
does not finish its queued work and `on_terminate` within five seconds, then
completes the close without the termination actions. During a graceful
`beryl.stop`, this bound is one second per worker. Several blocked workers on
one socket can still exceed the total stop budget.

Crash isolation stops at the socket for other faults: a fault in the socket
actor loses only that socket and its workers, while a router crash loses every
socket on that `beryl.Sockets` handle. See
[Runtime](/architecture/runtime/).

## When to use raw dispatch or another process

### Publish to other topics

A channel's publishing actions apply only to its own topic: a `room:general`
channel cannot broadcast on `lobby`. To publish across topics, use the
`Sockets` APIs (`beryl.broadcast`, `beryl.broadcast_from`, or a `beryl/group`
actor) with the handle that `channel.supervised` returns.

Handlers are built before that handle exists, so a channel cannot capture it
directly. Keep the handle in a small actor that exposes a
`publish(topic, event, payload)` function, like Phoenix's
`Endpoint.broadcast/3`. Bind it after `supervised` returns and before the
transport starts accepting connections.
[`examples/showcase`](https://github.com/tylerbutler/beryl/tree/main/examples/showcase)
does this for its `lobby` room list.

Channels do not share state with each other either. Anything two channels both
need, such as a document store, presence handle, or groups actor, is a
dependency you capture in the handler closures when you build the table.

### Send typed updates from another process

Pass `context.self` to a producer that can call
`channel.notify(sender, message)`. The channel receives the message in
`on_info`. A sender belongs to one join; after it closes, notification returns
an admission error.

A `channel.Sender` is not a `Subject`, so it cannot directly replace a
Subject-only subscription. If the producer cannot accept a sender or a
callback, the application must own the adaptation and its cleanup.

### Use raw dispatch for the whole endpoint

The layer owns the socket-level model and message type, so use one API for
each socket endpoint; you cannot mix hand-written `update` logic into a
channel system. Raw binary frames require raw dispatch, though binary frames
that the configured codec decodes into normal events still reach `on_message`.

### Keep slow work out of `join`

Each channel runs in its own worker, so a slow callback delays only its own
topic. The socket actor still waits up to five seconds for `join`, so keep it
short and return long-running results through `channel.notify`. beryl does not
define an order between topics: actions for one topic keep their order, but
replies and pushes for different topics on one socket can interleave.

## Next steps

- [Build a live poll](/tutorial/): five-chapter tutorial using channel handlers, presence, timers, and supervision
- [Choose an API](/choosing-an-api/): when to use channels or raw dispatch
- [Coming from Phoenix](/guides/coming-from-phoenix/): a callback-by-callback comparison
- [Coming from Elm and Lustre](/guides/coming-from-elm-and-lustre/): map Model, Msg, update, and Effect onto beryl
- [Raw dispatch](/guides/dispatch/): the core API under the channel handlers
- [Presence](/guides/presence/): start the presence actor required by presence actions
- [Supervision](/guides/supervision/): child processes, restarts, and shutdown behavior
- [`beryl/channel`](/reference/api/beryl-channel/): generated API reference
