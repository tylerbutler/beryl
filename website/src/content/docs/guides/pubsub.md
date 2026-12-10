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

let assert Ok(pubsub_handle) = pubsub.start(pubsub.default_config())
let config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_pubsub(pubsub_handle)
let assert Ok(#(sockets, channel_specification)) =
  channel.supervised(config, handlers: handlers())
// Add `channel_specification` to your application supervisor before using
// `sockets`.

let assert Ok(Nil) = beryl.broadcast(sockets, "room:lobby", "event", payload)
```

Start the same scope name on every participating node. Presence replication
needs its own separate scope; see
[Start the presence actor](/guides/presence/#start-the-presence-actor).

## Start PubSub

```gleam
import beryl/pubsub

// Default scope ("beryl_pubsub")
let assert Ok(pubsub_handle) = pubsub.start(pubsub.default_config())

// Custom scope (isolates process groups)
let assert Ok(pubsub_handle) =
  pubsub.start(pubsub.config_with_scope("my_app_pubsub"))
```

Each scope maps to a `pg` scope atom and runs in its own node-owned
supervision subtree, so repeated `start` calls share the same registry and the
service outlives its first caller. Start the scope on each node instead of
sending a handle across nodes. Startup failures return
`Error(StartupFailed(reason))`, and beryl rejects any scope name already owned
by an external `pg` process.

:::danger[Use a fixed scope name]
The scope name is converted to an Erlang atom, and atoms are never
garbage-collected; exhausting the BEAM atom table crashes the VM. Always use a
fixed deployment or configuration constant, never a value derived from a
request, tenant, or database row.
:::

### Same-scope payload contract

All handles and subscribers sharing one scope across a cluster must use the
same Gleam payload type, because neither repeated `start` calls nor separate
topic names isolate payload types inside one scope. Give each distinct payload
type its own fixed scope configured identically on every node:

```gleam
let assert Ok(numbers): Result(pubsub.Pubsub(Int), pubsub.PubsubError) =
  pubsub.start(pubsub.config_with_scope("my_app_numbers"))
let assert Ok(text): Result(pubsub.Pubsub(String), pubsub.PubsubError) =
  pubsub.start(pubsub.config_with_scope("my_app_text"))
```

A type annotation does not register a runtime schema, so mismatched payload
types on the same scope can crash a subscriber. For the same reason, keep
`presence.with_pubsub` (presence sync payloads) on a separate fixed scope from
`beryl.with_pubsub` (JSON broadcasts).

## Subscribe to topics

Create a typed subscriber in the process that owns the mailbox, join the topics
you want, and add PubSub delivery to the process selector:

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

Joining the same topic more than once from the same owner process creates only
one membership, so the process receives each broadcast once and a single
`leave` removes it.

## Send broadcasts

```gleam
import gleam/json

// Broadcast to all subscribers across all connected nodes
let assert Ok(Nil) = pubsub.broadcast(
  pubsub_handle,
  "room:lobby",
  "new_message",
  json.string("hello"),
)

// Broadcast to all subscribers except the sender process
let assert Ok(Nil) = pubsub.broadcast_from(
  pubsub_handle,
  process.self(),
  "room:lobby",
  "new_message",
  json.string("hello"),
)

// Broadcast to all subscribers except one socket ID (even across nodes)
let assert Ok(Nil) = pubsub.broadcast_from_socket(
  pubsub_handle,
  process.self(),   // sending runtime process
  socket_id,        // socket ID to exclude on receiving runtimes
  "room:lobby",
  "new_message",
  json.string("hello"),
)

// Broadcast to subscribers on the local node only
let assert Ok(Nil) = pubsub.local_broadcast(
  pubsub_handle,
  "room:lobby",
  "new_message",
  json.string("hello"),
)
```

Subscribers receive typed `pubsub.Message(payload)` records with `topic`,
`event`, `payload`, and `from: pubsub.PubsubFrom` (`System`, `FromPid(Pid)`,
or `FromSocket(Pid, String)`). `beryl.broadcast_from` uses
`broadcast_from_socket` so receiving runtimes can exclude the originating
socket across the cluster.

## List subscribers

```gleam
// All subscribers across all nodes
let assert Ok(pids) = pubsub.subscribers(pubsub_handle, "room:lobby")

// Count subscribers
let assert Ok(count) = pubsub.subscriber_count(pubsub_handle, "room:lobby")
```

## Use PubSub across Erlang nodes

Once your application connects its Erlang nodes via distribution, `pg` merges
their process groups automatically and broadcasts flow across the cluster with
no extra beryl configuration.

## Restarts and recovery

If the scope's `pg` process crashes, beryl restarts it and restores local
memberships automatically while broadcasts and subscriber queries return
`Error(ScopeRecovering)`. Keep three operational rules in mind:

- **Match every `Result` and log with `pubsub.describe_error`:** broadcasts do
  not buffer or confirm delivery, and timed-out `join` or `leave` calls (5 s
  timeout) are safe to retry idempotently.
- **Recreate handles after registry loss:** if the scope's in-memory membership
  registry itself exits, old handles return errors rather than silently running
  without subscriptions; call `pubsub.start` again, create fresh subscribers,
  and rejoin.
- **Presence recovers on its own:** supervised presence receives a
  `PubsubConfig` and restarts its own subscription automatically.

See [PubSub & distribution](/architecture/pubsub-and-distribution/) for wire
tuple layout and `pg` supervision details.

## Next steps

- [Supervise beryl](/guides/supervision/): supervised startup and multi-node deployment
- [PubSub & distribution](/architecture/pubsub-and-distribution/): wire contract, `pg` scope supervision, and cluster trust boundaries
- [Troubleshooting](/troubleshooting/#broadcasts-fail-across-erlang-nodes): diagnose cluster broadcast failures and divergent presence state
