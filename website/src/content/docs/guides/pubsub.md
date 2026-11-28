---
title: Publish across nodes with PubSub
description: Publish typed messages to topic subscribers on one or more connected Erlang nodes.
---

beryl's PubSub API uses Erlang `pg` process groups. Publishers send messages
to a topic, and each process subscribed to that topic receives them, on every
connected node.

Most applications need PubSub only so that `beryl.broadcast` reaches sockets
on other nodes. For that, start a scope and pass it to `beryl.with_pubsub`.
The rest of this guide covers the PubSub API for your own processes.

## Connect beryl to PubSub

Pass a PubSub handle to `beryl.with_pubsub`. Broadcasts through the `Sockets`
handle, and broadcasts from socket effects and channel actions, then reach
subscribed sockets on every node:

```gleam
import beryl
import beryl/pubsub
import beryl/wire

let assert Ok(pubsub_handle) = pubsub.start(pubsub.default_config())
let config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_pubsub(pubsub_handle)
let assert Ok(#(sockets, runtime_specification)) =
  beryl.child_spec(config, init: init, update: update)
// Add `runtime_specification` to your application supervisor before using
// `sockets`.

let assert Ok(Nil) = beryl.broadcast(sockets, "room:lobby", "event", payload)
```

Start the same scope on every node. Presence replication needs its own scope;
see [Start the presence actor](/guides/presence/#start-the-presence-actor).

## Start PubSub

```gleam
import beryl/pubsub

// Default scope ("beryl_pubsub")
let assert Ok(pubsub_handle) = pubsub.start(pubsub.default_config())

// Custom scope (isolates process groups)
let assert Ok(pubsub_handle) =
  pubsub.start(pubsub.config_with_scope("my_app_pubsub"))
```

The scope maps to a `pg` scope atom and identifies the PubSub instance.
Different scopes are isolated and cannot communicate.

beryl starts a node-owned supervisor with a separate subtree for each scope.
The subtree owns a membership registry and the `pg` process. Repeated `start`
calls share that registry; the service outlives its first caller. Start the
scope on each participating node rather than sending a handle between nodes.

Startup errors return `Error(StartupFailed(reason))`. beryl rejects a scope
name already owned by an external `pg` process; it does not adopt or stop that
process.

:::danger[Use a fixed scope name]
The scope name is converted to an Erlang atom. Atoms are never
garbage-collected; exhausting the BEAM atom table crashes the VM. The scope
must be a fixed deployment or configuration value. Never use a value from a
request, tenant, database row, or any other source that can create unlimited
names. A deployment-controlled value is safe only when you validate it or
select it from a fixed set.
:::

### Same-scope payload contract

Payload compatibility is a **caller obligation**, not a runtime-enforced
guarantee. All handles and subscribers for one scope on all connected nodes
must use the same payload type and compatible native term representation.
Repeated `start` calls for one scope do not create isolated instances.
Different topics in that scope do not provide type isolation.

Give each payload type its own fixed scope, configured the same on every
participating node. One process can subscribe in several scopes with
different payload types:

```gleam
let assert Ok(numbers): Result(pubsub.PubSub(Int), pubsub.PubSubError) =
  pubsub.start(pubsub.config_with_scope("my_app_numbers"))
let assert Ok(text): Result(pubsub.PubSub(String), pubsub.PubSubError) =
  pubsub.start(pubsub.config_with_scope("my_app_text"))
```

These names are fixed deployment constants. A type annotation does not
register a schema or check other handles. An incompatible same-scope handle
can deliver a value of the wrong type or crash a subscriber. Only trusted
BEAM peers may participate.

For the same reason, use a separate fixed scope for presence replication:
`presence.with_pubsub` carries presence sync payloads, while
`beryl.with_pubsub` carries JSON broadcasts.

## Subscribe to topics

Create one typed subscriber in the process that owns the mailbox. Join the
required topics. Add PubSub delivery to the process selector:

```gleam
let subscriber = pubsub.subscriber(pubsub_handle)
let assert Ok(Nil) = pubsub.join(subscriber, "room:lobby")

let selector =
  process.new_selector()
  |> process.select(app_subject)
  |> pubsub.selecting(subscriber, RemoteBroadcast)

// Later:
let assert Ok(Nil) = pubsub.leave(subscriber, "room:lobby")
```

PubSub records arrive as raw BEAM messages. `selecting` checks only the scope
tag and tuple arity, not the topic, event, sender, or payload field types.
Malformed outer tuples do not match the selector and remain in the mailbox.

Repeated or concurrent joins to the same topic create one membership per
owner process and scope, even when you use multiple subscriber handles.
The owner receives each broadcast once and counts as one subscriber.
One `leave` removes that membership; further leaves are harmless. Leaving
does not affect other owners, scopes, or topics.

## Send broadcasts

```gleam
import gleam/json

// Broadcast to all subscribers (all nodes)
let assert Ok(Nil) = pubsub.broadcast(
  pubsub_handle,
  "room:lobby",
  "new_message",
  json.string("hello"),
)

// Broadcast to all except the sender process
let assert Ok(Nil) = pubsub.broadcast_from(
  pubsub_handle,
  process.self(),
  "room:lobby",
  "new_message",
  json.string("hello"),
)

// Broadcast to all except a specific socket ID (clustered "broadcast except this socket")
let assert Ok(Nil) = pubsub.broadcast_from_socket(
  pubsub_handle,
  process.self(),   // sending runtime process
  socket_id,        // socket ID to exclude on receiving runtimes
  "room:lobby",
  "new_message",
  json.string("hello"),
)

// Broadcast to local node only
let assert Ok(Nil) = pubsub.local_broadcast(
  pubsub_handle,
  "room:lobby",
  "new_message",
  json.string("hello"),
)
```

Use `broadcast_from_socket` to send to all cluster subscribers except one
socket. The socket can be on another node. `beryl.broadcast_from` calls this
function.

## Message format

Subscribers receive typed `Message(payload)` records:

```gleam
pub type Message(payload) {
  Message(
    topic: String,
    event: String,
    payload: payload,
    from: PubSubFrom,
  )
}

pub type PubSubFrom {
  System                    // Broadcast with no sender
  FromPid(Pid)              // Broadcast from a specific process
  FromSocket(Pid, String)   // Broadcast from a process, excluding a socket ID
}
```

On the wire, the PubSub scope atom replaces the public record tag and is
followed by these four fields in order.

`FromSocket` contains the sender PID and a socket ID to exclude. Receiving
runtimes do not send the message to that socket. Thus,
`beryl.broadcast_from` excludes the sender across cluster nodes.

## List subscribers

```gleam
// All subscribers across all nodes
let assert Ok(pids) = pubsub.subscribers(pubsub_handle, "room:lobby")

// Count subscribers
let assert Ok(count) = pubsub.subscriber_count(pubsub_handle, "room:lobby")
```

## Use PubSub across Erlang nodes

Erlang `pg` works across connected nodes. After your application establishes
Erlang distribution between the nodes, `pg` merges their process groups and
sends messages to subscribers across the cluster. beryl PubSub needs no
additional configuration, but it does not connect the nodes for you.

## Scope recovery

After a `pg` process crash, the scope supervisor restarts it. The surviving
membership registry restores the topics of live local subscriber owners.
Your handles keep working. New joins and repeated joins use the same
registry, and one leave removes the owner's membership and recovery intent.
The registry monitors subscriber owners and drops their topics when they exit.
An ordinary `pg` crash does not restart another scope.

During local scope recovery, broadcasts and subscriber queries return
`Error(ScopeRecovering)` until the registry restores local memberships.
After local recovery, the node can still have a partial cluster membership
view. A broadcast returns `Ok(Nil)` without confirming delivery. beryl does
not buffer or replay broadcasts, and local recovery does not wait for
cluster-wide convergence.

Startup, joins, and leaves return typed errors during recovery or service
failure. Membership calls use a five-second registry timeout.
A failed or timed-out join or leave may have recorded its intent; failure does
not roll it back. Retrying the operation is idempotent. Match the `Result`
at the call site; use `pubsub.describe_error` for diagnostics.

The registry is in-memory state. If the registry itself is lost, including
when repeated failures exhaust the supervisor's restart budget, old handles
become invalid. Their membership, broadcast, and subscriber-query calls return errors
instead of silently using a replacement with no subscriptions. Call `start`
again, create new subscribers, and rejoin. Selector-only receivers do not get a
separate recovery notification. Service and node failures do not preserve
subscriptions.

Supervised presence handles this step itself: it takes the scope's
`PubSubConfig` and starts the scope again when its actor restarts. Keep the
`Presence` handle, and track local entries again after a restart.

## Next steps

- [Supervise beryl](/guides/supervision/): supervised startup and multi-node deployment
- [Architecture overview](/architecture/overview/): PubSub's place in beryl
- [Troubleshooting](/troubleshooting/#broadcasts-fail-across-erlang-nodes): diagnose cluster broadcast failures and different presence state across nodes
