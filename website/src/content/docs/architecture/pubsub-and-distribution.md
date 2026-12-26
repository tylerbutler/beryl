---
title: Broadcasts across Erlang nodes
---

beryl's PubSub layer is built on Erlang
[`pg`](https://www.erlang.org/doc/man/pg.html) process groups. Each topic is a
`pg` group. A subscriber joins the group, and a broadcast sends the message to
every member of the group. `pg` works across connected cluster nodes, so a
process on one node receives broadcasts sent from another. You do not need a
separate message bus.

## Key terms

- **Scope**: an Erlang atom that identifies and isolates one PubSub instance.
  The default is `beryl_pubsub`. Create others with `config_with_scope/1`.
  Every handle for one scope must use the same payload type. Different scopes
  can safely deliver different payload types to the same process.
  The scope name `"DOWN"` is reserved for process monitor notifications.
  `pubsub.start(pubsub.config_with_scope("DOWN"))` returns
  `Error(pubsub.ReservedScope("DOWN"))`. Choose another fixed scope name.
- **Topic**: a `pg` group within a scope, such as `"room:lobby"`.
- **Subscriber**: a typed subscription owned by the process that created it.

## How a broadcast reaches another node

```mermaid
flowchart LR
  subgraph Node1
    A[socket A] --- C1[runtime]
  end
  subgraph Node2
    B[socket B] --- C2[runtime]
  end
  C1 -- pg broadcast --> PG((pg group: topic))
  C2 -- subscribe --> PG
  PG -- deliver --> C2
```

1. The runtime on Node 2 subscribes to the topic's `pg` group.
2. Socket A sends a message on Node 1. Its runtime calls `broadcast_from`.
3. `broadcast_from` looks up the group's members and sends the message to
   each one. Erlang distribution carries it to the members on Node 2.
4. The runtime on Node 2 delivers it to its local subscribers, such as
   socket B.

## Message format

`pg` delivers each broadcast as a five-element tuple: the scope atom, then the
four `Message(payload)` fields `topic`, `event`, `payload`, and `from`. This
tuple is a fixed format between nodes. If your payload type changes,
version it yourself, because nodes exchange payloads as native terms.

The `from` field records where the message came from:

```gleam
pub type PubsubFrom {
  System
  FromPid(Pid)
  FromSocket(Pid, String)
}
```

| Value | Meaning |
|---|---|
| `System` | No sending process |
| `FromPid(pid)` | Sent by a process |
| `FromSocket(pid, socket_id)` | Sent by a process on behalf of a socket that should not receive it |

### Exclude the sender

`broadcast_from` and `broadcast_from_socket` keep a broadcast from echoing back
to its source.

- `broadcast_from(ps, from, ...)` skips the process whose PID is `from`.
- `broadcast_from_socket(ps, from, except_socket_id, ...)` also skips `from`,
  and tags the message `FromSocket(from, except_socket_id)`. A runtime on
  another node can use the tag to skip a socket with that ID.

## Mailbox growth

PubSub messages are not limited before they reach a subscriber. They can grow
any subscriber's mailbox, including a beryl runtime or presence actor. When the
runtime fans a received message out to sockets, it still reserves capacity in
each destination socket. See
[overload boundaries](/guides/overload/#memory-boundaries).

## How beryl manages `pg`

- `beryl/pubsub_memberships` is a typed actor that records which topics local
  processes have joined and monitors those owners so their topics drop when
  they exit. If a scope's `pg` process crashes, the scope supervisor restarts
  it and the surviving membership registry restores the topics of live local
  subscribers without restarting sibling scopes.
- During local scope recovery, broadcasts and subscriber queries return
  `Error(ScopeRecovering)` until the registry restores local memberships.
  Membership calls wait up to five seconds on the registry; a failed or
  timed-out join or leave may have recorded its intent without rolling back,
  so retrying either call is idempotent. Because local recovery does not wait
  for cluster-wide convergence and beryl does not buffer or replay messages,
  a broadcast returns `Ok(Nil)` without confirming delivery.
- If the membership registry itself exits or exhausts its supervisor restart
  budget, existing handles become invalid and return errors instead of
  silently attaching to a replacement with no subscriptions. Callers must
  call `pubsub.start` again, create new subscribers, and rejoin.
- `beryl/pubsub_native` wraps `pg` member queries and raw sends in typed
  functions, while a small Erlang layer starts the node-owned supervision
  tree and converts failed `pg` changes into typed errors.

## Secure cluster connections

Before you enable Erlang distribution, configure network isolation and
mutually verified TLS. Do this even on a single node or in development, and
whether or not the node runs beryl.

Treat all distribution traffic as **trusted cluster input**. A connected peer
can run arbitrary code on your nodes. Erlang cookies prevent accidental
connections, but they do not authenticate peers securely. Network isolation
and mutual TLS are the security boundary.

Within beryl, a process on any peer node can:

- subscribe to any PubSub topic and receive all of its broadcasts,
- inject messages that runtimes process as trusted internal traffic, and
- inject presence sync traffic, sending false presence state to subscribers on
  every node.

WebSocket clients cannot reach these internal topics. Only cluster peers can.

App-level authorization, in the `Join` and `Message` arms of `update`, applies
only to inbound WebSocket frames. It does not check messages that arrive over
distribution.

See the [deployment hardening guide](/guides/production-hardening/#erlang-cluster-security-boundary)
for the full requirements: network isolation, mutually verified TLS
distribution, EPMD port restrictions, and cookie handling.

## API summary

See the [`beryl/pubsub` reference](/reference/api/beryl-pubsub/) for full
signatures.

| Function | Description |
|---|---|
| `start(config)` | Start a `pg` scope; safe to call more than once |
| `subscriber(ps)` | Create a typed subscriber owned by the calling process |
| `join(subscriber, topic)` | Join a topic |
| `leave(subscriber, topic)` | Leave a joined topic |
| `selecting(selector, subscriber, transform)` | Add PubSub messages for this subscriber to an actor selector |
| `broadcast(ps, topic, event, payload)` | Send to every subscriber on every node |
| `broadcast_from(ps, from, topic, event, payload)` | Send to every subscriber except the `from` process |
| `broadcast_from_socket(ps, from, except_socket_id, topic, event, payload)` | Send to every subscriber except `from`, tagged with a socket to skip |
| `local_broadcast(ps, topic, event, payload)` | Send to subscribers on this node only |
| `subscribers(ps, topic)` | Return subscriber PIDs on all nodes |
| `subscriber_count(ps, topic)` | Return the subscriber count on all nodes |

## Source files

| File | Role |
|---|---|
| `src/beryl/pubsub.gleam` | Public API: types, config, and broadcast functions |
| `src/beryl/pubsub_memberships.gleam` | Membership actor: local joins, owner monitors, and `pg` recovery |
| `src/beryl/pubsub_native.gleam` | Internal typed member-query and raw-send wrappers |
| `src/beryl_pubsub_supervisor.erl` | Node-owned root and per-scope OTP supervision |
| `src/beryl_pubsub_ffi.erl` | Startup, subject, and error-conversion adapters |
