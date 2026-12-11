---
title: Supervise beryl
description: Add beryl processes to an OTP supervisor and understand restart and shutdown behavior.
---

beryl has no unsupervised mode. Both `channel.supervised` and
`beryl.supervised` return a stable `Sockets` handle alongside an OTP child
specification to place under your application's supervisor. With
`channel.supervised`, each socket actor runs per-topic channel workers from
your handler table; with `beryl.supervised`, the child specification captures
your raw `init` and `update` functions directly.

## Construct once and reuse

Every successful `channel.supervised` or `beryl.supervised` call allocates
three Erlang atoms for registered names before the supervisor starts (plus two
more when you enable the connection limiter). Because Erlang atoms persist for
the lifetime of the BEAM node, construct a child specification once per
long-lived system and reuse that specification across supervised restarts so
restarts reuse the existing names without allocating new atoms.

Never construct child specifications per request or call `supervised` repeatedly
as a config check. To validate core settings without allocating registered
names or starting processes, call `beryl.validate_config(config)`. Note that
`validate_config` checks core runtime settings only; `channel.supervised`
validates handler pattern syntax and duplicate registrations before checking
core configuration.

## Processes in the child specification

The **beryl internal supervisor** uses a one-for-one strategy. It supervises
these processes:

- **Socket factory supervisor** (`Permanent`)
  - **Socket actor** (`Temporary`): one per WebSocket connection.
    - **Topic worker supervisor**: linked to the socket actor when you use `beryl/channel`.
      - **Topic worker** (`Temporary`): one per accepted topic join on that socket.
- **Router actor** (`Transient`, significant)
- **Limiter supervisor** (`Permanent`, optional): uses rest-for-one, with a limit of 3 restarts in 5 seconds.
  - **Checkpoint manager** (`Permanent`)
  - **Connection limiter** (`Permanent`)

The **transport connection process** runs outside this tree. It owns the
WebSocket and writes frames.

### What happens on restart

- **Router actor (`Transient`, significant):** maintains the socket table and
  topic subscriber index behind a stable registered name. After a router
  restart, the existing `Sockets` handle accepts new work while active
  connections close (sends during the brief restart window return an
  `overload.AdmissionError`). A graceful `beryl.stop` shuts down the entire
  subtree without restarting.
- **Socket factory and socket actors:** the factory starts one
  socket actor per WebSocket connection and registers it with the router before
  `init` runs, so a slow `init` never stalls other connections. If the factory
  crashes, active sockets close and the replacement factory accepts new
  connections without restarting the router.
- **Topic workers (`Temporary`, channel layer only):** each socket actor runs a
  linked supervisor with one worker per accepted join. Stopped workers are not
  restarted and exit alongside their socket actor.
- **Connection limiter (`Permanent`, optional):** preserves per-IP rate buckets
  and held connection reservations across limiter-worker restarts. See
  [Restart behavior](/architecture/runtime/#restart-behavior)
  for child-spec details and ETS checkpoint manager recovery.

After **3 restarts in 5 seconds**, the internal supervisor gives up and
propagates the failure up your application's supervision tree.

`Temporary` supervision owns process cleanup rather than session recovery:
stopped socket actors and topic workers are never restarted automatically, so
clients reconnect or rejoin and any durable state must live outside socket and
channel memory.

## Runtime restarts close connections

A router restart clears all **per-socket state** (models, joined topics, and
pending joins). Because transports monitor the runtime that admitted each
connection, active WebSockets close cleanly and clients reconnect and rejoin.

A panic inside `init`, `update`, or a channel callback does **not** restart the
runtime; beryl catches it and closes only the affected join, topic, or socket.
See [When callbacks panic](/guides/error-handling/#when-callbacks-panic). Other
faults inside a socket actor close only that socket, whereas a router fault
escalates to the supervisor and closes every connection; see
[What closes after a callback crash](/architecture/runtime/#what-closes-after-a-callback-crash).

Use typed results and actions for expected errors. Crash boundaries allow beryl
to send protocol error replies and run cleanup after an unexpected exception,
but they cannot roll back database writes or external side effects completed
before the panic.

## Slow callbacks and transport writes

Socket actors execute returned effects in list order and enqueue frames for the
transport connection process rather than writing directly to the socket, so an
enqueued send does not confirm client receipt.

A slow raw-dispatch callback stalls its entire socket. With `beryl/channel`,
message and info callbacks run independently in topic workers, though joins,
ordered closes, and presence mutations still pause the affected socket's
ordered action sequence. A slow shared presence actor can delay mutations
across many sockets, and router ingress and fan-out remain shared work.

Process isolation alone does not cap queues or guarantee latency for healthy
clients; see [Queue limits and overload](/architecture/runtime/#queue-limits-and-overload)
and [Handle overload](/guides/overload/) for the supported admission controls.

## Supervise presence and groups

`presence.supervised` and `group.supervised` follow the same pattern as the
socket runtime, returning stable name-backed handles and OTP child
specifications to register alongside beryl under your application supervisor:

```gleam
import beryl
import beryl/channel
import beryl/group
import beryl/presence
import beryl/wire
import gleam/otp/static_supervisor

pub fn main() -> Nil {
  let #(presence_actor, presence_specification) =
    presence.supervised(presence.default_config("node1"))
  let #(groups, groups_specification) = group.supervised()

  let assert Ok(#(sockets, beryl_specification)) =
    channel.supervised(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_presence_handle(presence_actor),
      [room_channel()],
    )
  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(presence_specification)
    |> static_supervisor.add(groups_specification)
    |> static_supervisor.add(beryl_specification)
    |> static_supervisor.start()

  // ... pass `sockets` and `groups` to your transport and keep running
  let _ = #(sockets, groups)
  Nil
}
```

Raw dispatch works identically with `beryl.supervised`.

Because presence runs as a separate application-owned actor, socket and channel
callbacks should trigger mutations through channel actions (`presence_track`,
`presence_untrack`) or raw `socket.Effect` values rather than calling the
synchronous public `presence` API directly. Both `presence` and `group` handles
remain valid after a supervised restart, though their in-memory entries,
tracking refs, and group memberships reset when their actor restarts.

:::note[PubSub has separate supervision]
`beryl/pubsub` starts a node-owned supervisor with a membership registry and
`pg` process for each scope. A `pg` restart restores live local subscriptions
from that registry; if the registry itself exits, start the scope again and
rejoin. Attach the PubSub handle to your runtime with `beryl.with_pubsub`.
:::

## Startup errors

Both `channel.supervised` and `beryl.supervised` validate configuration before
allocating registered names or starting processes, so an `Error` leaves nothing
to supervise. See
[Startup configuration errors](/guides/error-handling/#startup-configuration-errors)
for every variant and how to match it.

## Stop the runtime

Calling `beryl.stop(sockets)` delivers a `Closed` event to every joined topic,
closes transport connections, and stops the runtime without triggering a
supervisor restart. A second call returns `Error(NotRunning)`, and any
subsequent broadcasts or notifications return an `overload.AdmissionError`.
