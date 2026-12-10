---
title: Publish across nodes with PubSub
description: Publish typed messages to topic subscribers on one or more connected Erlang nodes.
---

beryl's PubSub API uses Erlang `pg` process groups so that publishers can send
messages to a topic and reach every subscribed process across connected nodes.

Most applications only need PubSub so that `beryl.broadcast`, channel actions,
and socket effects reach clients connected to other nodes. Start a PubSub scope
and pass it to `beryl.with_pubsub`; the rest of this guide covers subscribing
and publishing from your own application processes.

## Connect beryl to PubSub

Pass a PubSub handle to `beryl.with_pubsub` when configuring
`channel.supervised` (or `beryl.supervised` for raw dispatch):

```gleam
import beryl
import beryl/channel
import beryl/pubsub
import beryl/wire
import gleam/json

let assert Ok(socket_pubsub) = pubsub.start(pubsub.default_config())
let config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_pubsub(socket_pubsub)
let assert Ok(#(sockets, channel_specification)) =
  channel.supervised(config, handlers: [])
// Add `channel_specification` to your application supervisor before using
// `sockets`.

let assert Ok(Nil) =
  beryl.broadcast(
    sockets,
    "room:lobby",
    "event",
    json.object([#("body", json.string("hello"))]),
  )
```

Start the same scope name on every participating node. Presence replication
needs its own separate scope; see
[Start the presence actor](/guides/presence/#start-the-presence-actor).

## Start PubSub

```gleam
import beryl/pubsub

// Default scope ("beryl_pubsub")
let assert Ok(default_pubsub) = pubsub.start(pubsub.default_config())

// Custom scope (isolates process groups from other scopes)
let assert Ok(app_pubsub) =
  pubsub.start(pubsub.config_with_scope("my_app_pubsub"))
```

Each scope maps to a `pg` scope atom and runs in its own node-owned
supervision subtree, so repeated `start` calls share the same registry and the
service outlives its first caller. Handles are node-local: using a handle from
another node returns `Error(pubsub.MembershipCallFailed(error.CallUnavailable))`,
so start the scope on each node instead of passing handles across nodes. Startup
failures return `Error(pubsub.StartupFailed(reason))`, and beryl rejects any
scope name owned by an external `pg` process.

:::danger[Use a fixed scope name]
The scope name is converted to an Erlang atom, and atoms are never
garbage-collected; exhausting the BEAM atom table crashes the VM. Use a fixed
deployment or configuration constant, never a value derived from a request,
tenant, or database row.
:::

### Same-scope payload contract and native BEAM payloads

`Pubsub(payload)` sends native BEAM terms rather than JSON, so internal cluster
messages can use plain Gleam types with no serialization step. Use `json.Json`
only for scopes whose messages relay to WebSocket clients.

All handles and subscribers sharing one scope across a cluster must use the
same Gleam payload type, because neither repeated `start` calls nor separate
topic names isolate payload types inside one scope. Give each distinct payload
type its own fixed scope configured the same way on every node:

```gleam
pub type DomainEvent {
  OrderPaid(order_id: String, cents: Int)
}

let assert Ok(numbers): Result(pubsub.Pubsub(Int), pubsub.PubsubError) =
  pubsub.start(pubsub.config_with_scope("my_app_numbers"))
let assert Ok(text): Result(pubsub.Pubsub(String), pubsub.PubsubError) =
  pubsub.start(pubsub.config_with_scope("my_app_text"))
let assert Ok(events): Result(pubsub.Pubsub(DomainEvent), pubsub.PubsubError) =
  pubsub.start(pubsub.config_with_scope("my_app_orders"))
```

A type annotation does not register a runtime schema, so mismatched payload
types on the same scope can crash a subscriber. Because payloads travel as
native terms rather than self-describing JSON, changing a payload type's
structure is a wire change; add an explicit version field or variant when
evolving a payload during a rolling upgrade. For the same reason, keep
`presence.with_pubsub` (presence sync payloads) on a separate fixed scope from
`beryl.with_pubsub` (JSON broadcasts).

## Subscribe to topics

Create a typed subscriber in the process that owns the mailbox, join the topics
you want, and add PubSub delivery to the process selector:

```gleam
import beryl/pubsub
import gleam/erlang/process

pub type WorkerMessage {
  LocalWork(String)
  RemoteBroadcast(pubsub.Message(DomainEvent))
}

// Inside the receiving actor's initializer:
let app_subject = process.new_subject()
let subscriber = pubsub.subscriber(events)
let assert Ok(Nil) = pubsub.join(subscriber, "orders:global")

let selector =
  process.new_selector()
  |> process.select(app_subject)
  |> pubsub.selecting(subscriber, RemoteBroadcast)

// Later:
let assert Ok(Nil) = pubsub.leave(subscriber, "orders:global")
```

In the actor's message handler, pattern-match the wrapped
`pubsub.Message(topic:, event:, payload:, from:)` record to read the typed
payload and sender metadata:

```gleam
fn handle_worker_message(message: WorkerMessage) -> Nil {
  case message {
    LocalWork(_work) -> Nil
    RemoteBroadcast(pubsub.Message(topic: _, event:, payload:, from:)) ->
      case event, payload, from {
        "order_paid", OrderPaid(order_id: _, cents: _), _ -> Nil
        _, _, _ -> Nil
      }
  }
}
```

Joining the same topic more than once from the same owner process creates only
one membership, so the process receives each broadcast once and a single
`leave` removes it.

## Send broadcasts

```gleam
import gleam/erlang/process
import gleam/json

let sender_socket_id = "socket-1"

// Broadcast to all subscribers across all connected nodes
let assert Ok(Nil) = pubsub.broadcast(
  socket_pubsub,
  "room:lobby",
  "new_message",
  json.string("hello"),
)

// Broadcast to all subscribers except the sender process
let assert Ok(Nil) = pubsub.broadcast_from(
  socket_pubsub,
  process.self(),
  "room:lobby",
  "new_message",
  json.string("hello"),
)

// Broadcast to all subscribers except `from`, tagging a socket ID to exclude
let assert Ok(Nil) = pubsub.broadcast_from_socket(
  socket_pubsub,
  process.self(),   // sending runtime process (excluded by `pubsub`)
  sender_socket_id, // socket ID tagged in `FromSocket` for receivers to exclude
  "room:lobby",
  "new_message",
  json.string("hello"),
)

// Broadcast to subscribers on the local node only
let assert Ok(Nil) = pubsub.local_broadcast(
  socket_pubsub,
  "room:lobby",
  "new_message",
  json.string("hello"),
)
```

Subscribers receive typed `pubsub.Message(payload)` records with `topic`,
`event`, `payload`, and `from: pubsub.PubsubFrom` (`System`, `FromPid(Pid)`,
or `FromSocket(Pid, String)`). Compare the two exclusion helpers:

- `broadcast_from` filters out the sender `Pid` inside `pubsub` and sets
  `from` to `FromPid(pid)`.
- `broadcast_from_socket` also filters out the sender `Pid` inside `pubsub`,
  and tags `from` with `FromSocket(pid, socket_id)` without filtering by
  `socket_id` in `pubsub` itself. Receiving beryl runtimes (and custom
  subscribers) inspect `FromSocket(_, socket_id)` to exclude that socket
  locally, which is how `beryl.broadcast_from` skips the originating socket
  across nodes.

## List subscribers

```gleam
// All subscribers across all nodes
let assert Ok(pids) = pubsub.subscribers(socket_pubsub, "room:lobby")

// Count subscribers
let assert Ok(count) = pubsub.subscriber_count(socket_pubsub, "room:lobby")
```

## Use PubSub across Erlang nodes

Once your nodes connect over Erlang distribution, `pg` merges their process
groups and broadcasts flow across the cluster with no extra beryl
configuration. Check three prerequisites on every node:

1. **Connected Erlang distribution:** start each node with a node name and
   shared cookie, open distribution ports, and connect peers (via static peer
   lists, DNS discovery, or a clustering library).
2. **Matching fixed scopes started locally:** call `pubsub.start` with the same
   scope name on every participating node rather than sending handles across
   nodes.
3. **Trusted peers with compatible payload types:** every node sharing a scope
   must agree on the payload type representation, because `pg` forwards raw
   BEAM terms without runtime schema checks.

## Restarts and recovery

If the scope's `pg` process crashes, beryl restarts it and restores local
memberships while broadcasts and subscriber queries return
`Error(pubsub.ScopeRecovering)`. Every PubSub operation returns
`Result(value, pubsub.PubsubError)`:

| Variant | Meaning |
|---|---|
| `StartupFailed(error.OperationFailure)` | The node-owned scope failed to start or conflicted with an external `pg` process using the same name |
| `MembershipCallFailed(error.CallError)` | The call to the scope's membership registry failed (for example `CallTimedOut` after 5 s, registry exit, or calling a handle from another node with `CallUnavailable`) |
| `ScopeRecovering` | `pg` restarted and live local memberships are still replaying |
| `PgUnavailable(error.OperationFailure)` | The underlying `pg` operation failed |
| `OwnerNotLocal` | The subscriber's owner process belongs to another BEAM node |

Keep three operational rules in mind:

- **Match every `Result` and log with `pubsub.describe_error`:** broadcasts do
  not buffer or confirm delivery, and timed-out `join` or `leave` calls (5 s
  timeout) are safe to retry idempotently.
- **Recreate handles after registry loss:** if the scope's in-memory membership
  registry exits, old handles return `MembershipCallFailed` rather than
  running without subscriptions; call `pubsub.start` again, create fresh
  subscribers, and rejoin.
- **Presence recovers on its own:** supervised presence receives a
  `PubsubConfig` and restarts its own subscription after crashes.

See [PubSub & distribution](/architecture/pubsub-and-distribution/) for wire
tuple layout and `pg` supervision details.

## Next steps

- [Supervise beryl](/guides/supervision/): supervised startup and multi-node deployment
- [PubSub & distribution](/architecture/pubsub-and-distribution/): wire contract, `pg` scope supervision, and cluster trust boundaries
- [Troubleshooting](/troubleshooting/#broadcasts-fail-across-erlang-nodes): diagnose cluster broadcast failures and divergent presence state
