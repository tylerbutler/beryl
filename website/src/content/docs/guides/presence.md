---
title: Track presence
description: Track connected users, publish Phoenix-compatible updates, and replicate presence across nodes.
---

Presence tracks who is connected to each topic, with metadata for each
connection. beryl stores it in a `lattice_presence` conflict-free replicated
data type (CRDT): an add-wins observed-remove set. Nodes merge concurrent
changes without a leader or consensus.

Most applications track presence from a channel or from `update`. The runtime
then tracks the connection, sends `presence_diff` events, and removes the
entries when the connection leaves. Code outside the socket runtime uses the
public `beryl/presence` API instead.

## Start the presence actor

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

Then attach the handle to the beryl config, so channels and `update` can use
it:

```gleam
let config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_presence_handle(presence_handle)
```

Pass `presence.with_pubsub` a `pubsub.PubsubConfig`, not a running PubSub
handle. Presence owns its replication subscription. Reserve a separate fixed
scope for presence; do not share the JSON broadcast scope used by
`beryl.with_pubsub`.

Presence mutations wait up to 5 seconds for the actor by default. Use
`presence.with_call_timeout` to change it. For mutation errors and timeouts,
see [Presence calls and timeouts](/guides/overload/#presence-calls-and-timeouts).

## Add presence to a channel

Use `channel.with_presence` on an accepted join:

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

The builder tracks this connection on the joined topic, then sends it a
Phoenix-compatible `presence_state` snapshot. Use an authenticated user ID as
the key to group that user's connections under one roster entry. Each
connection has its own metadata and tracking reference.

### Equivalent actions

`channel.with_presence(key: key, metadata: metadata)` adds exactly these actions:

```gleam
import beryl/presence/wire as presence_wire

channel.accept(state)
|> channel.with_actions([
  channel.presence_track(key, metadata),
  channel.push_presence("presence_state", presence_wire.encode_state),
])
```

Use the explicit actions when you need a custom snapshot event name or
encoder.

### Lifecycle and updates

The runtime sends the join acknowledgment first. Tracking emits a
`presence_diff`, which can arrive before the snapshot; Phoenix Presence
clients buffer these diffs until `presence_state`. The runtime removes this
connection's tracked entries when the topic closes or the socket disconnects.
No `on_terminate` callback is needed for presence cleanup.

To change metadata, return `channel.presence_track(key, new_meta)` from a
callback with the same key. To stop tracking while the channel stays joined,
return `channel.presence_untrack(key)`. State changes alone do not update
presence.

`with_presence` appends to existing join actions and leaves rejected joins
unchanged. Without a presence handle on the config, the runtime logs warnings
and skips tracking and the snapshot. It does not reserve capacity: a presence
count followed by a track is not an atomic room-limit check.

## React to presence changes in a channel

`channel.on_presence` gives a channel its topic's initial roster, then sends
joins, leaves, and metadata changes to the same callback. It runs in the
channel worker with the channel's private state, not in the shared presence
actor.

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

This example counts connections, not distinct users. It observes without
tracking itself. Add `with_presence` to track the connection as well; either
builder order works. Neither builder creates an extra process.

### Snapshot and change ordering

The actor registers the subscription and captures its snapshot in one turn.
The callback receives one `Snapshot`, even when the topic is empty, followed
by non-empty `Changed` events. Changes cannot fall between registration and
the snapshot. Ordinary message and info callbacks wait until the initial
callback's effects finish. The join reply and existing join actions keep
their wire order.

Events contain only this topic's entries, including changes from this
connection. When combined with `with_presence`, the connection's initial
track can be in the snapshot or a later change, depending on actor ordering.
It is not counted twice.

A metadata update is one change with the old entry in `leaves` and the new
entry in `joins`. Apply leaves before joins when maintaining a roster. A user
key can have several sessions, and each session keeps its own metadata.

The stream includes standalone presence mutations and committed remote
merges. It reflects the local replica, not a globally consistent cluster
roster or every intermediate mutation on a remote node. Separate calls to
`presence.list` can see a newer state than the current callback event.

:::caution[Avoid update loops]
A callback that returns `presence_track` can trigger another presence
callback. Change metadata only when needed; do not write it unconditionally
in response to every presence event.
:::

### Failure and cleanup

`on_presence` requires a configured presence handle. Without one, the join is
rejected. A source exit, subscription timeout, callback panic, or full pending
queue closes only the affected topic with `phx_error`. Rejoin to obtain a
fresh snapshot. A stable handle does not reconnect an existing observer to a
replacement presence actor.

The runtime allows one outstanding callback event and up to 64 pending change
batches per observer. It returns credit after the callback's effects finish,
including asynchronous presence effects. It does not silently drop changes
when the queue fills. This limit bounds batches, not bytes: applications must
still limit large rosters and metadata values.

Subscription startup has a five-second timeout. This is not a callback
execution timeout.

The runtime removes subscriptions on topic close and monitors workers to
clean up after abrupt exits. Events from an old join cannot reach a later
join. No `on_terminate` cleanup is needed for the subscription.

`on_presence` is separate from `presence.with_on_diff`. That callback runs in
the presence actor before read-model publication; `on_presence` receives
committed changes asynchronously in each observing worker.

## Use presence from raw dispatch

Attach the presence handle with `beryl.with_presence_handle`. In `update`,
return presence effects rather than calling the synchronous public mutation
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

The runtime sends each mutation asynchronously and suspends only that socket
until presence acknowledges that the CRDT and ETS read model are current. The
rest of the effect list then resumes in order, so the snapshot above sees the
track or untrack it follows. Other sockets, broadcasts, heartbeats, and
shutdown handling continue while one socket waits.

The channel actions `presence_track`, `presence_untrack`, `push_presence`, and
`broadcast_presence` convert to these same effects.

The runtime owns references created by `PresenceTrack` and removes any remaining
references when the topic closes. Repeating `PresenceTrack` for the same topic and
key replaces the runtime-owned metadata atomically.

## Track presence from other processes

Application actors and other code outside the socket runtime use the public
API. Do not call it from `init`, `update`, or a channel callback; return the
effects or actions above instead.

Entries tracked this way are not runtime-owned. The runtime does not broadcast
their diffs or remove them when a socket closes. Send their diffs from
[`with_on_diff`](#send-presence_diff-events), and untrack them yourself.

### Track a connection

```gleam
import gleam/json

let assert Ok(reference) = presence.track(
  presence_handle,
  "room:lobby",   // topic
  "user:alice",    // key (groups multiple connections)
  socket_id,       // session ID (unique per connection)
  json.object([    // metadata
    #("status", json.string("online")),
    #("joined_at", json.int(1234567890)),
  ]),
)
```

The **key** groups connections from one user. The **session ID** identifies one
connection and is usually the socket ID.

### Update metadata

Replace one presence entry's metadata without removing its key from the roster:

```gleam
let assert Ok(new_reference) =
  presence.update(
    presence_handle,
    reference,
    json.object([#("status", json.string("away"))]),
  )
```

`update` emits the old reference's leave and the new reference's join in one diff, while
leaving other references for the same key unchanged. Keep the returned reference for the
next `update` or `untrack`; the previous reference becomes stale. An unknown, removed,
or non-public reference returns `Error(presence.UnknownReference(reference))`.

### Remove entries

```gleam
// Remove a specific presence, using the reference returned by `track`
let assert Ok(Nil) = presence.untrack(presence_handle, new_reference)

// Remove all presences for a session ID / socket (e.g., on disconnect)
let assert Ok(Nil) = presence.untrack_all(presence_handle, socket_id)
```

`untrack` removes only entries created by public `track` or `update`. An
unknown, removed, or runtime-owned reference returns `Ok(Nil)` without changing
presence. A published `phx_ref` does not permit public removal of a live
socket's runtime-owned entry.

`untrack_all` clears all locally tracked entries for a session ID, including
runtime-owned entries. The `session_id` string identifies the logical session,
not a BEAM process.

### Read presence

```gleam
// Get all presences in a topic
let assert Ok(entries) = presence.list(presence_handle, "room:lobby")
// Returns: [PresenceEntry(session_id: "socket_1", key: "user:alice", metadata: ...)]

// Get presences for a specific key
let assert Ok(alice_sessions) =
  presence.get_by_key(presence_handle, "room:lobby", "user:alice")
// Returns: [#("socket_1", metadata), #("socket_2", metadata)]

// Count without materializing the entry list
let assert Ok(online_count) = presence.count(presence_handle, "room:lobby")
```

`list`, `get_by_key`, and `count` read a snapshot from an ETS table owned by the
actor. They do not wait in the actor mailbox. Synchronous changes update the
snapshot before replying, so the next read sees the change. `count` reads a
stored count in O(1).

Before the actor starts, after it stops, and while a supervisor starts its
replacement, these reads return `Error(Nil)` rather than an empty result.

## Use presence for online state, not ownership

Presence tracks who is online now. It does not lock anything. Do not use it as
an authorization source, a durable membership record, or an atomic capacity
limiter. A `count` read followed by `track` can race with another join.

If you need a hard room limit or another shared invariant, serialize that
decision in application-owned state. The
[`session_presence.track_if_below`](https://github.com/tylerbutler/beryl/blob/main/examples/example_helpers/src/example_helper/session_presence.gleam)
helper checks the count and inserts the session in one tracker call. The
showcase test
[`a_full_room_rejects_the_next_join_test`](https://github.com/tylerbutler/beryl/blob/main/examples/showcase/test/channels_test.gleam#L438-L465)
starts 21 concurrent joins and admits exactly 20.

Use the tracker, or another domain owner, only for invariants that must be
shared. Keep per-join data in channel state.

## Send `presence_diff` events

Runtime presence effects broadcast their own `presence_diff`. This covers
`channel.with_presence`, the channel presence actions, and the
`PresenceTrack` and `PresenceUntrack` effects. On a single node, an app that
tracks presence only through the runtime needs nothing more.

Two kinds of change reach clients only if you send them from
`presence.with_on_diff`:

- entries tracked with the public `presence.track` API;
- changes that arrive through replication, such as a remote node going away,
  a partition, or a replica returning.

If you run more than one node, configure `with_on_diff` on each presence node.
Without it, clients do not see sessions from another node leave when that
node goes away. The callback also receives the diffs of runtime presence
effects, so clients can receive the same change more than once.

### Handle presence changes with `on_diff`

The presence actor calls `on_diff` for each local change or remote merge that
produces a non-empty diff, so rapid changes do not lose diffs. It calls the
function before it publishes a local mutation's read-model snapshots and before
it replies to the source call. Remote merges and replica availability changes
publish their snapshots before the callback. If that publication fails, the actor
stops without calling `on_diff` or notifying observers, so supervision can rebuild
the read table. If the callback calls `list`, `get_by_key`, or `count` for an
affected topic, it reads the previous snapshot for a local mutation and the new
snapshot for a remote change. Read the change from the
`Diff` argument with `diff_topics`, `diff_joins`, and `diff_leaves`.

Keep the callback short and non-blocking. Enqueue a small message to an
application-owned worker with a queue limit and return. Do not make network calls or
synchronously mutate the same presence actor. A slow callback delays local snapshot
publication, the source call reply or runtime mutation acknowledgement, and
all later actor messages, including mutations for unrelated topics.

beryl catches and logs callback exceptions, exits, and throws. The callback is
a notification, not a veto: an otherwise successful local mutation or remote
merge still publishes its snapshot and replies or acknowledges. beryl does not
retry the callback and cannot roll back effects that completed before it
failed.

Presence queue snapshots and `[beryl, queue, occupancy]` telemetry show an
admitted local mutation while its callback runs. They do not set a callback
deadline. See [Observe capacity](/guides/overload/#observe-capacity).

### Send Phoenix-compatible `presence_diff` events

`beryl.broadcast_presence_diff` sends a `presence_diff` event to the sockets
on one topic. A diff can span several topics, so send it once for each topic
it touches:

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

Passing the full diff for each topic is safe: `broadcast_presence_diff`
encodes only the named topic's entries.

The payload matches Phoenix Presence's format, with joins and leaves grouped by
presence key:

```json
{
  "joins": { "user:alice": { "metas": [{ "status": "online" }] } },
  "leaves": { "user:bob": { "metas": [{ "status": "offline" }] } }
}
```

`beryl.broadcast_presence_diff` reads `presence.diff_scope(diff)` and delivers
the diff according to its source:

| Diff source | Scope | Socket delivery |
|---|---|---|
| Application mutations or `presence.diff(...)` | `Cluster` | Normal local and cross-node PubSub delivery |
| Remote snapshots, replica failure, and recovery | `LocalNode` | Local socket subscribers, including other local runtimes in the same PubSub scope |

A node's failure detector reports its own view, not a cluster-wide leave.
For example, node B can hide node A during a presence-scope outage while A
still has live sessions. B's local diff must not remove those sessions from
A's clients.

:::caution[Preserve the diff's scope]
Do not replace the helper with `beryl/presence/wire.encode_diff` followed by
`beryl.broadcast`, or rebuild a received diff through `presence.diff(...)`:
both discard its local scope. A custom publisher must check `diff_scope` and
publish `LocalNode` diffs only on the observing node. Publish application
changes at their source; do not use one receiver's callback as the sole
global publisher.
:::

## Replicate presence across nodes

When you configure PubSub, each presence actor asks its peers for full
snapshots at startup and every broadcast interval (1500 ms by default). It
merges what they send and calls `on_diff` for the changes. The interval is a
repair cadence, not a maximum convergence time. A non-positive interval
disables the periodic requests, but not the initial exchange or replies to
peers.

Remote entries disappear, with leave diffs, when beryl detects their actor
exit, node disconnection, or loss of sync-group membership. This also applies
to temporary partitions: your local sessions remain available, but peers can
show them as offline. A fresh snapshot after reconnect restores the source
actor's current entries.

Use one live actor per replica base. Remote visibility requires a direct node
connection, not a snapshot relayed by another peer. Applications should use
PubSub replication rather than constructing or merging raw presence state.
See [Presence](/architecture/presence/) for how beryl orders snapshots,
retains history, and retires old incarnations.

## Restarts and node limits

The `Presence` handle uses stable process and ETS names, so it reaches the
replacement actor and read model after a supervised restart. Entries and
tracking references are in memory and reset on restart; connected clients must
track their presence again.

Presence starts or attaches to its PubSub scope each time the actor starts. If
the PubSub membership registry is replaced, supervision restarts presence with
a fresh subscription. Keep the original handle, and track local entries again
after recovery.

The actor name and the ETS table are node-local. Keep a `Presence` handle on
the node where its child specification runs. From another BEAM node, mutations
return a call error and reads return `Error(Nil)`. Use PubSub replication to
share presence across nodes, not the handle.

## Next steps

- [PubSub guide](/guides/pubsub/): configure PubSub for cross-node presence replication
- [Client compatibility](/reference/#client-compatibility): clients that handle `presence_diff` events
- [Troubleshooting](/troubleshooting/#presence-is-stale-or-incorrect): diagnose stale entries, missing diffs, and cross-node synchronization failures
