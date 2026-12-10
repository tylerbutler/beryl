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
returned handle to your `beryl.Config`. For a single node, pass
`presence.default_config` directly:

```gleam
import beryl
import beryl/presence
import beryl/wire
import gleam/otp/static_supervisor

let #(presence_handle, presence_specification) =
  presence.supervised(presence.default_config("node1"))

let beryl_config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_presence_handle(presence_handle)

let assert Ok(_root) =
  static_supervisor.new(static_supervisor.OneForOne)
  |> static_supervisor.add(presence_specification)
  |> static_supervisor.start()
```

For multi-node replication, attach a dedicated PubSub scope and a sync
interval:

```gleam
import beryl/pubsub

let replication = pubsub.config_with_scope("my_app_presence")
let clustered_config =
  presence.default_config("node1")
  |> presence.with_pubsub(replication)
  |> presence.with_broadcast_interval(1500)
let #(_clustered_handle, _clustered_specification) =
  presence.supervised(clustered_config)
```

Pass `presence.with_pubsub` a `pubsub.PubsubConfig` rather than a running
PubSub handle so presence can rejoin its own scope after a restart. Reserve a
dedicated fixed scope for presence instead of sharing the JSON broadcast scope
passed to `beryl.with_pubsub`.

Synchronous presence mutations time out after 5 seconds by default; change the
limit with `presence.with_call_timeout`. See
[Track presence from other processes](#track-presence-from-other-processes)
below and [Presence calls and timeouts](/guides/overload/#presence-calls-and-timeouts)
for mutation error handling.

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
`channel.presence_untrack(key)`. When you pass a JSON object as metadata, beryl
injects a unique `"phx_ref"` string field automatically so Phoenix clients can
match individual leaves and updates, and it rejects object metadata nested
deeper than 64 containers. When the topic closes or the socket disconnects, the
runtime removes all tracked entries for that join automatically without needing
an `on_terminate` callback.

## React to presence changes in a channel

`channel.on_presence` delivers the topic's initial `presence.Snapshot` followed
by topic-scoped `presence.Changed(joins, leaves)` updates inside the channel
worker, where the callback can update private state and return normal channel
actions. Every list holds `presence.PresenceEntry(session_id:, key:, metadata:)`
records:

```gleam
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
- **Expect either arrival order for your own join:** when you combine
  `with_presence` and `on_presence`, this connection's initial track may appear
  inside `Snapshot` or arrive in a following `Changed` event depending on actor
  scheduling, so key your local state by `session_id` rather than assuming one
  order.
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
in a single diff and returns a replacement reference. `presence.untrack`
removes only public references and returns `Ok(Nil)` without modifying
runtime-owned entries.

Handle validation and call failures on `presence.track` (`PresenceTrackError`)
and `presence.update` (`PresenceUpdateError`):

- `TrackInvalidMetadata` / `UpdateInvalidMetadata`: metadata is invalid JSON or
  an object field exceeds 64 nested containers. Nothing changes and an existing
  reference stays valid.
- `TrackInvalidCrdtState` / `UpdateInvalidCrdtState`: the internal CRDT clock
  could not be read after joining. Nothing changes.
- `UnknownReference(reference)` (`update` only): the reference was already
  removed, is unknown, or belongs to the socket runtime rather than the public
  API.
- `TrackRequestFailed(overload.CallError)` / `RequestFailed(overload.CallError)`:
  the presence actor was unavailable, rejected queue admission, timed out, or
  received an invalid timeout. See
  [Presence calls and timeouts](/guides/overload/#presence-calls-and-timeouts).

### Read presence

`presence.list` returns `List(presence.PresenceEntry)`, where each record has
`session_id: String`, `key: String`, and `metadata: json.Json` (including the
injected `"phx_ref"` string on JSON object metadata):

```gleam
// All entries in a topic
let assert Ok(entries) = presence.list(presence_handle, "room:lobby")
let _roster =
  list.map(entries, fn(entry) {
    let presence.PresenceEntry(session_id:, key:, metadata:) = entry
    #(key, session_id, metadata)
  })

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

How you configure `presence.with_on_diff` depends on whether presence entries
come from runtime actions (`channel.with_presence`, `channel.presence_track`,
`socket.PresenceTrack`) or from the public `presence.track` API:

- **Single node, runtime tracking only:** you do not need `with_on_diff`. The
  runtime already broadcasts a `presence_diff` frame for every runtime track,
  update, untrack, and close cleanup.
- **Multiple nodes, runtime tracking only:** configure `with_on_diff`, but
  forward **only `presence.LocalNode` diffs**. Runtime actions already
  broadcast local tracks and untracks across PubSub, while the presence actor
  also passes those mutations to `on_diff` with `Cluster` scope. Forwarding
  `Cluster` diffs would broadcast every runtime track and untrack twice, while
  forwarding `LocalNode` diffs delivers remote node disconnects, partitions,
  and snapshot merges to local clients.
- **Public `presence.track` / `update` / `untrack` API (single or multi-node):**
  the runtime does not broadcast diffs for public-API mutations, so forward
  every diff to `beryl.broadcast_presence_diff`. Avoid mixing runtime tracking
  and public `presence.track` on the same unconditional `on_diff` broadcaster,
  because `Diff` does not distinguish runtime-originated `Cluster` diffs from
  public-API `Cluster` diffs.

Because `on_diff` runs inside the shared presence actor, keep it short and
non-blocking: send the `Diff` to a separate publisher actor rather than calling
`presence.list` or doing I/O in the callback. Using a publisher actor also
breaks the startup cycle between `presence.supervised` (which needs the
`on_diff` callback first) and `channel.supervised` / `beryl.supervised` (which
needs `presence_handle` before returning `sockets`). See
[Presence architecture](/architecture/presence/#on_diff-publication-order-and-isolation)
for snapshot publication ordering and callback error isolation.

### Wire a non-blocking `presence_diff` publisher

Start a small publisher actor first, pass its subject to `presence.with_on_diff`,
and bind `sockets` once `channel.supervised` or `beryl.supervised` returns it.
Pass the original `Diff` to `beryl.broadcast_presence_diff` so the helper
encodes each topic in Phoenix Presence format and applies its delivery scope:

```gleam
import beryl/overload
import gleam/erlang/process
import gleam/io
import gleam/option
import gleam/otp/actor

type DiffPublisherMsg {
  BindSockets(beryl.Sockets)
  PublishDiff(presence.Diff)
}

fn start_diff_publisher(
  forward_cluster_diffs: Bool,
) -> Result(actor.Started(process.Subject(DiffPublisherMsg)), actor.StartError) {
  actor.new(option.None)
  |> actor.on_message(fn(maybe_sockets, msg) {
    case msg {
      BindSockets(sockets) -> actor.continue(option.Some(sockets))
      PublishDiff(diff) -> {
        let should_publish = case presence.diff_scope(diff) {
          presence.LocalNode -> True
          presence.Cluster -> forward_cluster_diffs
        }
        case maybe_sockets, should_publish {
          option.Some(sockets), True ->
            diff
            |> presence.diff_topics
            |> list.each(fn(topic) {
              // Pass the original diff so the helper keeps its delivery scope.
              case beryl.broadcast_presence_diff(sockets, topic, diff) {
                Ok(Nil) -> Nil
                Error(reason) -> io.println(overload.describe(reason))
              }
            })
          _, _ -> Nil
        }
        actor.continue(maybe_sockets)
      }
    }
  })
  |> actor.start
}

// 1. Start the publisher first. Pass `False` when using runtime presence
//    tracking (`channel.with_presence` / `PresenceTrack`) so `Cluster` diffs
//    are not broadcast twice; pass `True` when tracking via `presence.track`.
let assert Ok(publisher) = start_diff_publisher(False)

// 2. Wire `with_on_diff` to send asynchronously, then create presence.
let synced_presence_config =
  presence.default_config("node1")
  |> presence.with_pubsub(replication)
  |> presence.with_on_diff(fn(diff) {
    process.send(publisher.data, PublishDiff(diff))
  })
let #(synced_presence, _synced_spec) =
  presence.supervised(synced_presence_config)

// 3. Build beryl with `synced_presence`, then bind the returned `sockets`.
let assert Ok(#(sockets, _beryl_spec)) =
  channel.supervised(
    beryl.config(wire.phoenix_codec())
      |> beryl.with_presence_handle(synced_presence),
    handlers: [room()],
  )
process.send(publisher.data, BindSockets(sockets))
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
