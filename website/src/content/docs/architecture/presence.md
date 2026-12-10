---
title: Presence
---

Each node runs one presence actor. The actor owns the entries tracked on its
node and publishes them to an ETS read model. With PubSub configured, it also
exchanges snapshots with the presence actors on other nodes.

State is stored in an **add-wins, observed-remove conflict-free replicated
data type (CRDT)** from
[`lattice_presence/presence_state`](https://hex.pm/packages/lattice_presence).
Causal merge handles snapshots that arrive twice or out of order.

## Key terms

- **Replica**: one node's presence state. Set its name with the `replica`
  argument to `default_config`. The CRDT uses this name to identify remote
  state, so give each cluster node a unique name. The code also calls this
  name the replica *base*.
- **Incarnation**: one run of a replica's actor. Every actor start creates a
  new incarnation with empty state. The incarnation identity keeps CRDT clocks
  apart, but it does not show which incarnation is newer.
- **Read model**: the ETS tables the actor publishes after each change.
  Queries read these tables directly instead of messaging the actor.
- **Diff**: the joins and leaves produced by one change. Each diff has a
  `Cluster` or `LocalNode` scope.

## How the pieces fit

```mermaid
sequenceDiagram
  participant App as app update
  participant Runtime as runtime
  participant Pres as presence actor
  participant Read as ETS read model
  participant PS as pubsub
  participant Remote as remote replica
  App->>Runtime: PresenceTrack / PresenceUntrack / PushPresence / BroadcastPresence
  Runtime->>Pres: track / untrack (async, acknowledged)
  Pres->>Read: publish touched topics
  Pres-->>Runtime: mutation ack
  Runtime->>Read: list / count (direct read)
  loop every broadcast_interval
    Pres->>PS: request snapshots from current members
    PS-->>Remote: snapshot request
    Remote-->>Pres: requested owner snapshot
  end
  Pres->>Pres: merge -> diff
  Pres-->>App: on_diff(diff)
```

The application starts the actor with `presence.supervised`, adds it to its
supervision tree, and passes the handle to `beryl.Config` with
`with_presence_handle`. See the [presence guide](/guides/presence/) for setup.

## Local changes

### Changes from socket effects

Raw dispatch changes presence with the `PresenceTrack`, `PresenceUntrack`,
`PushPresence`, and `BroadcastPresence` effects.

1. The runtime sends the mutation to the presence actor.
2. The actor updates the CRDT and the read model, then acknowledges.
3. Until the acknowledgement arrives, the runtime holds later effects and
   inputs for that socket. Other sockets, broadcasts, heartbeats, and shutdown
   work continue.

Some guarantees follow from this design:

- Snapshot effects read the read model directly, so they never wait on the
  actor's mailbox.
- Re-tracking a key that the runtime owns is one atomic leave-plus-join.
- Closing a topic removes the socket's remaining runtime references in one batch.
- Each tracking reference points to an exact CRDT tag. A late acknowledgement
  therefore cannot remove a separate `presence.track` entry that has the same
  session, topic, and key.

### Changes from the public API

`track`, `untrack`, and `untrack_all` are synchronous. Use them from
application actors and other code outside the socket runtime.

`list`, `get_by_key`, and `count` read the read model directly. A read made
after a successful mutation sees that mutation.

### `on_diff` publication order and isolation

The presence actor invokes `with_on_diff` for each local change or remote
merge that produces a non-empty diff so rapid updates do not drop diffs. For
a local mutation, the actor runs `on_diff` before publishing the updated ETS
read-model snapshot and replying to the caller, which means calling `list`,
`get_by_key`, or `count` inside `on_diff` reads the prior snapshot. Remote
merges and replica availability changes publish their ETS snapshots before
calling `on_diff`; if that publication fails, the actor exits without running
`on_diff` or notifying observers so supervision can rebuild the read table.

Because `on_diff` runs inside the presence actor, beryl catches and logs any
exception, exit, or throw from the callback without vetoing the committed
mutation or rolling back effects that already ran. Queue snapshots and
`[beryl, queue, occupancy]` telemetry keep the local mutation counted while
its callback runs, though they do not enforce a callback deadline.

### Queue limits

- Local mutations share a fixed budget of items and bytes.
- Each runtime-owned session holds a cleanup reservation until it ends.
- A call that times out while still queued is cancelled. A call that is
  already running can still complete.
- Sync messages from peers are not limited before the actor receives them.

See [overload handling](/guides/overload/).

## Channel observers

`channel.on_presence` subscribes a topic's existing worker to the presence
actor. The actor registers the worker and sends the initial snapshot in the
same actor turn. After that, it sends each committed change once the read
model is updated. This delivery is separate from the `with_on_diff` callback.

A remote merge or replica pruning sends one net change for each affected
topic, after processing succeeds.

### Lifecycle

- The socket actor monitors the presence actor's incarnation.
- The presence actor monitors the worker.
- Closing the topic removes the subscription. If the worker dies, its monitor
  removes the subscription.
- If the presence actor restarts, observing topics close. They are not
  silently attached to the new, empty actor.

### Backpressure

- Each subscription has at most one event in flight and queues up to 64
  pending change batches.
- The next event is sent when the callback's effects finish.
- On overflow, the presence actor tells the socket actor directly, so the
  socket actor can close the topic even if the worker is blocked.

Observers add no extra process and no JSON encoding round trip.

## Sync between nodes

A successful local mutation updates the actor's CRDT and read model before
it returns. Remote entries are an eventually consistent view of the other
actors' state. A local read is not a cluster-wide snapshot, and it does not
prove that a remote session is still alive. Replicas converge once mutations
stop, as long as they keep exchanging snapshots over direct connections.

### Snapshot exchange

With `with_pubsub` configured, the actor requests snapshots once at startup,
then on every interval tick. The default interval is 1500 ms.

1. The actor reads the current `pg` members of `"beryl:presence:sync"` and
   sends each other member a request with a unique reference and a reply subject.
   It keeps one outstanding request per member and retries unanswered ones,
   so a slow reply can span several ticks.
2. Each member replies with its own entries and causal context, even when
   nothing has changed.
3. The requester accepts a reply only if it answers its current request to
   that member. It drops state the member forwarded from other replicas,
   merges the member's own snapshot, and updates the read model.
4. If the merge changes membership, the actor calls `on_diff` with the
   resulting `Diff`. It calls `on_diff` once per merge, so rapid merges do
   not lose diffs.

A request can trigger one request back to the sender, so a replica with its
periodic timer disabled still receives updates. That return request does not
trigger another.

### What sync repairs

Periodic exchange repairs late joins, missed deliveries, and restored `pg`
membership, without waiting for an application change.

- The interval is a retry cadence, not a deadline. Membership changes,
  network delivery, and actor work can take longer.
- Repair continues only while exchanges succeed.
- Replicas see each other only through a direct Erlang distribution
  connection and shared `pg` membership. A third node cannot relay
  visibility across a partition.

`with_broadcast_interval(0)` turns off periodic requests. The startup request
and replies to peers still run, but recovery without new changes is no longer
guaranteed. Without PubSub, the interval is unused.

## Replica availability

After the first successful exchange with a replica, the actor links that
replica to the sending actor's PID and monitors the process.

The actor hides a replica's entries, and emits leave diffs for them, when:

- the remote actor exits,
- the Erlang distribution connection drops, or
- a repair or retention tick finds the replica missing from `pg`. This can
  hide an actor that is still running, for example during scope recovery.

Hiding uses the CRDT's `replica_down`. The actor keeps the hidden entries and
their causal context for the [retention window](#incarnation-freshness-and-retirement).
Snapshots from other peers cannot make a hidden or unconfirmed replica
visible again. Diffs compare what was visible before and after the whole
transition, so removing a hidden entry later does not emit a second leave.

### Diff scope

| Scope | Produced by | Delivery by `beryl.broadcast_presence_diff` |
|---|---|---|
| `LocalNode` | Remote merges, failure detection, and reconnects, even when the same commit also changes causal data | Stays on the observing node |
| `Cluster` | Application mutations and diffs built with `presence.diff` | Published to the cluster |

This keeps one node's decision that a replica is unavailable from reaching
healthy peers. Both scopes go through the runtime's queue and the
same per-socket encoding. `LocalNode` diffs are forwarded only to other
runtimes on the same node in the application's PubSub scope. Both scopes use
the same Phoenix frames and PubSub wire tuple.

Custom `on_diff` callbacks must preserve `diff_scope`. See
[sending presence diffs](/guides/presence/#send-phoenix-compatible-presence_diff-events).

### Partitions

During a temporary partition, a remote session can look offline here while
its own node still lists it. Local tracking and local reads keep working.

Restored membership alone does not make the replica visible again. The same
actor must first answer a fresh snapshot request. That snapshot
includes changes made during the partition, and its current entries return
with join diffs. This design favors local availability over a single
cluster-wide answer to who is online.

### Actor restarts

A restart starts a new incarnation with empty local state and new tracking
references, so clients must re-track their presence. The handle from `supervised`
keeps working on the same node because the actor and its ETS tables use
stable names. The handle works only on the node that started it.

Failure detection depends on Erlang process and distribution signals and on
the actor making progress. The repair interval does not limit how long
detection takes.

## Incarnation freshness and retirement

Run one live actor per replica name in each scope. Two live actors with the
same name break the rules below.

### Confirming a replacement

Each receiver orders its own snapshot requests and keeps one confirmed owner
per replica name. A different incarnation replaces that owner only by
answering a newer request than the one that confirmed the current owner.
Arrival order does not matter.

- An old process cannot answer a request issued after its replacement
  started.
- A late answer to an older request cannot displace a confirmed replacement,
  even if the receiver never confirmed the old process.

### Retiring old state

beryl uses the CRDT's `supersede`, `replica_down`, and `remove_down_replica`
operations:

1. **Replaced owner.** A confirmed replacement retires the previous
   incarnation's entries. The CRDT keeps that incarnation's high-water clock,
   which rejects any later replay of its history. The receiver also drops its
   monitor and pending request for the old owner.
2. **Unavailable owner.** Without a replacement, beryl keeps an unavailable
   owner's state for **60 seconds**. A separate **one-second** tick checks
   this, even with periodic requests turned off. Unanswered requests to
   missing members also expire after 60 seconds. Busy actor work can delay
   the check.
3. **Forgetting an owner.** Before it forgets an unavailable owner, beryl
   cancels **every outstanding snapshot request**. A returning owner must
   answer a new request with its full current snapshot. Replies to requests
   from before the cleanup no longer match and are ignored.

### Why forgetting is safe

The 60-second window alone would not make it safe to forget causal history.
Two more rules close the gap:

- beryl rejects snapshots it did not request.
- beryl drops entries and clocks that a peer forwarded from other replicas.

A lagging third peer therefore cannot bring retired state back. A long
partition can outlast the retained history. That is fine: the source still
owns its current entries and clocks and sends them in a fresh exchange after
reconnecting.

### Memory use

- At most one confirmed incarnation per replica name is kept.
- History for an unavailable owner is kept only for the retention window plus
  the next check.
- Each retired incarnation leaves one high-water clock, so clock storage grows
  with the number of retired incarnations.
- There is no global bound on peer count, entry count, metadata size, or work
  blocked in callbacks.
- Each reply copies the source's own entries and scans its retained state.

## API summary

See the [`beryl/presence` reference](/reference/api/beryl-presence/) for full
signatures.

| Function | Description |
|---|---|
| `supervised(config)` | Return a stable presence handle and its supervised child specification |
| `default_config(replica)` | Create a config with no PubSub and a 1500 ms interval, unused until PubSub is attached |
| `with_pubsub(config, pubsub_config)` | Set the PubSub scope the actor joins on each start |
| `with_broadcast_interval(config, ms)` | Set the snapshot repair interval in ms; `0` turns off periodic requests |
| `with_on_diff(config, callback)` | Call `callback` whenever a local change or merge produces a non-empty diff |
| `with_queue_limits(config, limits)` | Set positive local mutation and cleanup budgets |
| `with_telemetry(config)` | Enable queue occupancy events |
| `track(presence, topic, key, session_id, metadata)` | Add an entry; returns a tracking reference for `untrack` |
| `untrack(presence, reference)` | Remove the entry for a tracking reference |
| `untrack_all(presence, session_id)` | Remove every entry for a session |
| `list(presence, topic)` | Return every `PresenceEntry` for a topic |
| `get_by_key(presence, topic, key)` | Return `{session_id, metadata}` pairs for one key in a topic |
| `count(presence, topic)` | Return the number of entries for a topic |

`on_diff` callbacks receive an opaque `Diff`:

| Function | Description |
|---|---|
| `diff(joins, leaves)` | Build a `Cluster` diff from join and leave lists grouped by topic |
| `diff_scope(diff)` | Return the `Cluster` or `LocalNode` scope |
| `diff_topics(diff)` | List every topic in the diff |
| `diff_joins(diff, topic)` | Return the joined entries for a topic |
| `diff_leaves(diff, topic)` | Return the departed entries for a topic |

## Source files

| File | Role |
|---|---|
| `packages/beryl/src/beryl/presence.gleam` | OTP actor, public API, CRDT wiring, PubSub subscription and broadcast |
| `packages/beryl/src/beryl/presence/wire.gleam` | Encode and decode presence diffs for the channel protocol |
