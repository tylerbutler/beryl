---
title: Track presence
description: Track connected users, publish Phoenix-compatible updates, and replicate presence across nodes.
---

Presence tracks who is connected to each topic along with per-connection
metadata. beryl stores this state in an add-wins, observed-remove CRDT from
`lattice_presence`, letting connected nodes merge concurrent changes without a
leader or consensus.

Most applications track presence from channel handlers or raw dispatch so the
runtime manages tracking, emits `presence_diff` events, and cleans up entries
automatically when a topic closes or a socket disconnects. Code outside the
socket runtime uses the public `beryl/presence` API directly.

## Start the presence actor

Start `presence.supervised` under your application supervisor and attach the
returned handle to your `beryl.Config`:

```gleam
import beryl/presence
import beryl/pubsub
import gleam/otp/static_supervisor

// Without PubSub (single-node only)
let #(presence_handle, presence_specification) =
  presence.supervised(presence.default_config("node1"))

// With PubSub for cross-node replication
let replication = pubsub.config_with_scope("my_app_presence")
let config =
  presence.default_config("node1")
  |> presence.with_pubsub(replication)
  |> presence.with_broadcast_interval(1500)
let #(presence_handle, presence_specification) = presence.supervised(config)

let assert Ok(_root) =
  static_supervisor.new(static_supervisor.OneForOne)
  |> static_supervisor.add(presence_specification)
  |> static_supervisor.start()
```

```gleam
let config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_presence_handle(presence_handle)
```

Pass `presence.with_pubsub` a `pubsub.PubsubConfig` rather than a running
PubSub handle so presence can rejoin its own scope after a restart. Reserve a
dedicated fixed scope for presence instead of sharing the JSON broadcast scope
passed to `beryl.with_pubsub`.

Synchronous presence mutations time out after 5 seconds by default; change the
limit with `presence.with_call_timeout`, and see
[Presence calls and timeouts](/guides/overload/#presence-calls-and-timeouts)
for mutation error types.

## Add presence to a channel

Attach `channel.with_presence` to an accepted join to track the connection and
push a Phoenix-compatible `presence_state` snapshot immediately after the join
acknowledgment:

```gleam
import beryl/channel
import gleam/json

pub fn room() -> channel.Handler {
  channel.handler("room:*", fn(context) {
    channel.accept(Nil)
    |> channel.with_presence(
      key: context.socket_id,
      metadata: json.object([#("status", json.string("online"))]),
    )
  })
}
```

Use an authenticated user ID as `key` when you want multiple browser tabs from
the same user grouped under one roster entry; each connection still keeps its
own metadata and tracking reference. `channel.with_presence` is shorthand for
adding `channel.presence_track(key, metadata)` followed by
`channel.push_presence("presence_state", presence_wire.encode_state)`, so use
the explicit actions whenever you want a custom snapshot event name or encoder:

```gleam
import beryl/presence/wire as presence_wire

channel.accept(state)
|> channel.with_actions([
  channel.presence_track(key, metadata),
  channel.push_presence("presence_state", presence_wire.encode_state),
])
```

To update metadata while joined, return `channel.presence_track(key, new_meta)`
for the same key; to stop tracking while remaining joined, return
`channel.presence_untrack(key)`. When the topic closes or the socket
disconnects, the runtime removes all tracked entries for that join
automatically without needing an `on_terminate` callback.

## React to presence changes in a channel

`channel.on_presence` delivers the topic's initial `presence.Snapshot` followed
by topic-scoped `presence.Changed(joins, leaves)` updates inside the channel
worker, where the callback can update private state and return normal channel
actions:

```gleam
import beryl/presence
import gleam/list

pub fn observed_room() -> channel.Handler {
  channel.handler("room:*", fn(_context) {
    channel.accept(0)
    |> channel.on_presence(fn(online_sessions, event) {
      let next = case event {
        presence.Snapshot(entries) -> list.length(entries)
        presence.Changed(joins, leaves) ->
          online_sessions + list.length(joins) - list.length(leaves)
      }
      channel.next(next, [
        channel.push("online_sessions", json.int(next)),
      ])
    })
  })
}
```

Observation works with or without `with_presence` (in either builder order) and
adds no extra process. Keep these practical rules in mind when maintaining a
roster in `on_presence`:

- **Apply `leaves` before `joins`**, because a metadata update arrives as one
  `Changed` event containing the old entry in `leaves` and the replacement in
  `joins`.
- **Avoid update loops:** calling `presence_track` unconditionally inside
  `on_presence` triggers another change event, so update metadata only when it
  genuinely changes.
- **Expect topic close on observer errors:** `on_presence` rejects the join if
  no presence handle is configured, and closes only that topic with `phx_error`
  if the presence actor restarts, the callback panics, or the observer's
  pending queue overflows. Rejoining fetches a fresh snapshot.

Unlike `presence.with_on_diff`, which runs inside the shared presence actor,
`on_presence` runs asynchronously in each observing topic worker after read
models are published. See
[Channel observers](/architecture/presence/#channel-observers) for snapshot
capture, queue credits, and backpressure mechanics.

## Use presence from raw dispatch

In raw dispatch, attach the handle with `beryl.with_presence_handle` and return
presence effects from `update` instead of calling synchronous presence
functions:

```gleam
socket.Join(topic, _payload, reference) ->
  socket.Next(model, [
    socket.AcceptJoin(reference, option.None),
    socket.PresenceTrack(topic, model.user_id, metadata),
    socket.BroadcastPresence(topic, "presence_list", encode_presence),
  ])

socket.Message(topic, "offline", _payload, reference) ->
  socket.Next(model, [
    socket.PresenceUntrack(topic, model.user_id),
    socket.BroadcastPresence(topic, "presence_list", encode_presence),
    ..socket.discard_reply(reference)
  ])
```

The runtime applies each mutation asynchronously while pausing only that socket
until the update finishes, so snapshot effects placed later in the same list
always observe the preceding track or untrack. Repeating `PresenceTrack` for
the same topic and key atomically replaces metadata, and closing the topic
removes all runtime-owned references for that join.

## Track presence from other processes

Application actors and background workers outside the socket runtime call the
public `beryl/presence` API directly. Never call these synchronous mutation
functions from `init`, `update`, or a channel callback. Entries created through
the public API are not runtime-owned, so you must untrack them yourself and
forward their diffs via [`with_on_diff`](#send-presence_diff-events).

### Track, update, and remove entries

```gleam
import gleam/json

// Track a connection (key groups connections for one user; session_id is unique)
let assert Ok(reference) = presence.track(
  presence_handle,
  "room:lobby",
  "user:alice",
  socket_id,
  json.object([
    #("status", json.string("online")),
    #("joined_at", json.int(1234567890)),
  ]),
)

// Replace metadata without removing the key from the roster
let assert Ok(new_reference) =
  presence.update(
    presence_handle,
    reference,
    json.object([#("status", json.string("away"))]),
  )

// Remove one tracked reference (store the replacement ref returned by `update`)
let assert Ok(Nil) = presence.untrack(presence_handle, new_reference)

// Remove every local entry for a logical session ID, including runtime-owned ones
let assert Ok(Nil) = presence.untrack_all(presence_handle, socket_id)
```

`presence.update` emits the old reference's leave and the new reference's join
in a single diff and returns a replacement reference; passing an unknown,
stale, or non-public reference returns `Error(presence.UnknownReference(ref))`.
`presence.untrack` removes only public references and returns `Ok(Nil)` without
modifying runtime-owned entries.

### Read presence

```gleam
// All entries in a topic
let assert Ok(entries) = presence.list(presence_handle, "room:lobby")

// All #(session_id, metadata) pairs for one key
let assert Ok(alice_sessions) =
  presence.get_by_key(presence_handle, "room:lobby", "user:alice")

// O(1) entry count without building the list
let assert Ok(online_count) = presence.count(presence_handle, "room:lobby")
```

Reads query the actor's ETS read model directly without waiting in its mailbox
and return `Error(Nil)` before the actor starts or while supervision restarts
it. Synchronous mutations update the read model before returning, so an
immediate read sees the change.

## Use presence for online state, not ownership

Presence answers who is online right now, not who owns a lock or a seat. Never
use presence as an authorization source, a durable membership record, or an
atomic room-capacity check, because a `count` followed by a `track` races with
concurrent joins.

When you need a strict capacity limit or another shared invariant, serialize it
in an application-owned actor. For example,
[`session_presence.track_if_below`](https://github.com/tylerbutler/beryl/blob/main/examples/example_helpers/src/example_helper/session_presence.gleam)
checks the count and inserts the session in one call, keeping the showcase test
[`a_full_room_rejects_the_next_join_test`](https://github.com/tylerbutler/beryl/blob/main/examples/showcase/test/channels_test.gleam#L438-L465)
at exactly 20 admitted joins under 21 concurrent requests.

## Send `presence_diff` events

Runtime presence actions and effects already broadcast their own
`presence_diff` frames, so a single-node app that tracks presence only through
the runtime needs nothing further. Configure `presence.with_on_diff` whenever
you track entries through the public `presence.track` API or run multiple nodes
(so local clients learn when a remote node disconnects, partitions, or returns).

Because `on_diff` runs inside the shared presence actor, keep it short and
non-blocking: read changes from the `Diff` argument (`diff_topics`,
`diff_joins`, `diff_leaves`) rather than calling `presence.list`, and offload
slow work to a separate worker. See
[Presence architecture](/architecture/presence/#on_diff-publication-order-and-isolation)
for snapshot publication ordering and callback error isolation.

### Send Phoenix-compatible `presence_diff` events

Pass the original `Diff` to `beryl.broadcast_presence_diff` for each topic in
the diff; the helper encodes only that topic's entries and formats the payload
to match Phoenix Presence (`joins` and `leaves` grouped by key):

```gleam
import beryl
import beryl/overload
import gleam/io
import gleam/list

let config =
  presence.default_config("node1")
  |> presence.with_pubsub(replication)
  |> presence.with_on_diff(fn(diff) {
    diff
    |> presence.diff_topics
    |> list.each(fn(topic) {
      // Pass the original diff so the helper can apply its delivery scope.
      case beryl.broadcast_presence_diff(sockets, topic, diff) {
        Ok(Nil) -> Nil
        Error(reason) -> io.println(overload.describe(reason))
      }
    })
  })
```

`beryl.broadcast_presence_diff` inspects `presence.diff_scope(diff)` so each
node's local failure detector cannot broadcast false leaves to healthy peers:

| Diff source | Scope | Socket delivery |
|---|---|---|
| Application mutations or `presence.diff(...)` | `Cluster` | Local and cross-node PubSub delivery |
| Remote snapshots, replica failure, and recovery | `LocalNode` | Local socket subscribers only (including sibling local runtimes in the same PubSub scope) |

:::caution[Preserve the diff's scope]
Do not encode a received diff manually with `beryl/presence/wire.encode_diff`
and `beryl.broadcast`, or rebuild it with `presence.diff(...)`, because both
discard its `LocalNode` scope. Custom publishers must inspect `diff_scope` and
keep `LocalNode` diffs on the observing node.
:::

## Replicate presence across nodes

With `presence.with_pubsub` configured, each node exchanges full snapshots with
its peers at startup and on every broadcast interval (1500 ms by default, or
disabled with a non-positive interval while keeping startup and peer-reply
exchanges). Give each node a unique replica name and run one live presence
actor per replica name.

When a remote actor exits, a node disconnects, or a partition breaks direct
sync-group membership, beryl hides the unreachable replica's entries and emits
local leave diffs while keeping local sessions available; a fresh snapshot
after reconnect restores current entries. See
[Sync between nodes](/architecture/presence/#sync-between-nodes) for snapshot
ordering, retention windows, and incarnation retirement.

## Restarts and node limits

The `Presence` handle uses stable process and ETS names, so it keeps working on
the same node after a supervised restart, though in-memory entries and tracking
references reset and connected clients must track again. If the underlying
PubSub membership registry is replaced, supervision restarts presence with a
fresh subscription.

Keep each `Presence` handle on the node where its child specification runs:
calls from another BEAM node fail with a call error and reads return
`Error(Nil)`. Share presence across nodes through PubSub replication rather
than sending handles between nodes.

## Next steps

- [PubSub guide](/guides/pubsub/): configure PubSub scopes for multi-node presence replication
- [Presence architecture](/architecture/presence/): CRDT sync, observer backpressure, and incarnation retirement
- [Troubleshooting](/troubleshooting/#presence-is-stale-or-incorrect): diagnose stale rosters and missing cross-node diffs
