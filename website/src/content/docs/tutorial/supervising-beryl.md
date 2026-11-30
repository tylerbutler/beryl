---
title: Supervising beryl
description: Start beryl under an OTP supervisor and control restarts, shutdown, and process ownership.
---

This chapter adds no new code. It explains how the chapter 5 checkpoint
starts beryl under a supervisor, what restarts after a crash, and where the
poll's store and timer fit.

`beryl.child_spec` does not start anything. It returns two values. The first is
a `beryl.Sockets` handle. The second is a child specification. A child
specification tells an OTP supervisor how to start and restart a process. Your
application adds it to its own supervisor. `channel.child_spec` returns the same
two values. It builds the raw router from your handlers first.

This split controls three things: what starts first, what happens after a crash,
and what happens at shutdown. The handle names one socket system. It stays valid
when the runtime restarts. The child specification holds the code and
configuration the supervisor needs to build that system again.

## Put the child specification in your application tree

The live-poll example builds the child specification in its step module:

```gleam file="examples/live_poll/src/live_poll/step_05.gleam#child-spec"
```

Then the server starts it under a root supervisor, before the Ewe listener:

```gleam file="examples/live_poll/src/live_poll/server.gleam#supervisor"
```

The server then passes `sockets` to `beryl_ewe.upgrade`, with the poll page and
health endpoint as the HTTP fallback.

The order matters. You get the handle when `child_spec` returns. But no runtime
process exists until a supervisor starts `child_specification`. Before that,
beryl refuses new connections. Calls through the handle, such as a broadcast,
return an `overload.AdmissionError`. They do not crash because the process is
missing.

`child_spec` checks the configuration and the handler list before it returns
`child_specification`. If it returns an error, there is nothing to add to the
supervisor.

## Processes started by beryl

The child specification adds a beryl subtree to your application:

```text
application supervisor
└── beryl subtree (Transient; OneForOne, 3 restarts in 5 seconds)
    ├── socket factory supervisor (Permanent)
    │   └── socket actor (one per connection, Temporary)
    │       └── topic worker supervisor (channel layer, linked)
    │           └── topic worker (one per joined topic, Temporary)
    ├── router actor (Transient, significant)
    └── limiter supervisor (optional, Permanent; RestForOne)
        ├── checkpoint manager (Permanent)
        └── connection limiter (Permanent)
```

The beryl subtree has its own `OneForOne` supervisor, which allows 3 restarts
in 5 seconds.

- The **socket factory** starts one socket actor for each connection when the
  transport asks for it. Socket actors are `Temporary`: when one stops, it is
  not restarted.
- The **router** keeps the list of socket actors and the subscribers for each
  topic. It monitors every socket actor.
- Each **socket actor** keeps one model, its joined topics, and its pending
  reply references.
- With channel handlers, each **topic worker** holds one channel's state and
  runs its callbacks.
- If you enable connection limits, the **limiter supervisor** runs next to the
  router.

The router is marked as *significant*. When
the router stops normally, the beryl supervisor stops the rest of the subtree,
including the limiter. Your application supervisor and its other children keep
running.

The `Transient` restart policy tells a crash and a normal stop apart. If the
router crashes, the supervisor restarts it. If `beryl.stop` succeeds, the
subtree ends and the parent supervisor does not restart it.

## The handle survives a restart. Socket state does not.

`beryl.Sockets` holds registered process names, not a process id. A restarted
router registers the same names. Your code can keep the same handle. The child
specification still holds your typed `init` and `update` functions, or the
channel router built from your handlers. The new router runs the same code.

The new router does not get the old state back. A restart discards:

- connected socket records and their models;
- channels and their private state;
- joined topics, pending joins, and reply references;
- local subscriber maps and heartbeat timestamps.

Socket actors and transport connections monitor the router that admitted them.
If that router dies, the socket actors stop and the transports close their
WebSockets. Clients must reconnect and join again. The new router then gets
fresh socket actors, models, and channel state. Phoenix clients already know
how to reconnect and rejoin.

If state must survive a restart, keep it outside the beryl runtime, and do not
tie it to who is connected. The live poll's `store.Store` runs outside beryl,
but it deletes each room when its last member leaves, so a router restart
resets every poll.
[Chapter 5](/tutorial/where-the-analogy-ends/#a-restart-restores-the-service-not-socket-state)
explains why. A database, or a store that keeps rooms after their members
leave, keeps the totals.

## Calls can fail while the router restarts

The stable handle means you never hold a dead process id. It does not make a
restart invisible. Between the old runtime exiting and the new one registering:

- transports refuse new connections;
- broadcasts through the handle return an `overload.AdmissionError`, and so do
  notifications through socket or channel senders;
- `beryl.stop` can return `Error(beryl.NotRunning)`.

When a broadcast or notification returns `Ok`, that does not mean the message
arrived. If an event must survive a restart, store it in a durable queue or a
domain process. Send it again after the socket reconnects. A best-effort
broadcast is not a durable message.

`OneForOne` restarts only the child that failed. A router restart keeps the
same socket factory and, if you enabled connection limits, the same limiter.

The limiter owns a private ETS checkpoint. Its supervised manager inherits the
table when the limiter exits, then gives it to the replacement. Counts, held
reservations, and per-IP rate buckets survive that restart. The limiter
supervisor uses `RestForOne`, with the manager first. A manager failure restarts
both with empty admission state, without restarting the router. The limiter
subtree also allows 3 restarts in 5 seconds.

## Repeated router failures stop the beryl subtree

The beryl supervisor allows 3 restarts in 5 seconds. A fourth failure in that
window uses up the budget. The whole beryl subtree then exits with an
error. Your application supervisor decides what to do next. It may restart the
subtree, or it may give up.

If the parent restarts the subtree, the router, the socket factory, and the
optional limiter all get new processes. The original `Sockets` handle still works. The subtree registers
the same names again.

This rule stops the beryl supervisor from retrying the same fault forever. Your
own supervision strategy gets a say. To find the cause, read the logs from the
first router failure.

## A callback crash usually does not reach the supervisor

Chapter 5 described how beryl catches panics in callbacks. A panic in raw
`update` or in a channel callback has a small effect. It rejects the join, or
it closes the topic or socket that caused it. When only a join or a topic is
affected, the socket actor keeps running. A fault outside that catch stops the socket actor, and
the router removes it. The supervisor acts only when the router itself exits.

This keeps one bad callback from restarting every connection. Repeated callback
panics do not use the router's restart budget. You see them as repeated small
failures in logs and in client behavior.

## Graceful shutdown drains the runtime

Use `beryl.stop(sockets)` when your application must stop only beryl:

```gleam
case beryl.stop(sockets) {
  Ok(Nil) -> Nil
  Error(beryl.NotRunning) -> Nil
  Error(beryl.StopTimeout) -> panic as "beryl did not stop in time"
}
```

First, the router asks each socket actor to clean up. In raw dispatch, each
joined topic gets `Closed`. In `beryl/channel`, each channel runs
`on_terminate`. Then the router closes the transport connections. `stop` waits
for the socket actors, the router, and the optional limiter to end. It does not
stop your application supervisor or its other children.

`NotRunning` means one of three things: the supervisor never started this
handle, the system already stopped, or the call happened during a restart
window. `StopTimeout` means the router did not confirm the drain, or the
subtree did not end before the deadline.

beryl does not stop processes your application owns. In the live poll, the
store and the timer belong to `main`, which started them. In your own app, a
presence or group actor belongs to whatever started it in the same way. When
your root supervisor shuts down, it stops beryl with the rest of the tree.

## What the example leaves unsupervised

The example supervises only beryl. `server.run` puts beryl's child
specification under one root supervisor. Everything else is linked to `main`:

- `main` starts the store and the timer with `actor.start`, which links each
  actor to `main`.
- `server.run` starts the Ewe listener with `ewe.start`, which also links it
  to `main`.
- The root supervisor is linked to `main` as well.

So in the example, each kind of failure has this result:

| Failure | Result |
|---|---|
| A callback crash | beryl closes the affected join, topic, or socket, as chapter 5 described. |
| A router crash | beryl's supervisor restarts the router. Clients reconnect and rejoin, and every poll starts at zero. |
| Repeated router crashes | beryl's subtree exits, and the root supervisor starts it again. If the root supervisor gives up too, the program exits. |
| A store, timer, or Ewe listener crash | The link stops `main`, and the program exits. Every connection drops, the port closes, and nothing restarts the server. Run the checkpoint again. |
| Ctrl-C | The BEAM halts at once and skips graceful shutdown. |

This keeps the tutorial's startup code short. A deployed server should put
these processes under supervision too.

Supervising them takes more than adding them to a supervisor. `store.Store`
wraps a `Subject`, and a `Subject` belongs to one process. A restarted store is
a new process, so the handlers would still hold the old, dead `Subject`.
`beryl.Sockets` avoids this by holding registered names, as
[the restart section](#the-handle-survives-a-restart-socket-state-does-not)
described. To supervise the store, do the same: create a name with
`process.new_name`, start the actor with `actor.named`, and give the handlers
`process.named_subject(name)`. A restarted store still starts empty, so its
totals reset.

## Start processes before the WebSocket listener

Start things in this order:

1. Start your domain actors from a long-lived application process, or under
   their own supervisor.
2. Build beryl's handle and child specification.
3. Add beryl's specification to your application supervisor and start it.
4. Start the HTTP/WebSocket listener with the running `Sockets` handle.

The live poll follows this order. `step_05` starts the store and timer first,
because `channel_handler.handlers(polls, clock, 60_000)` needs them. If a
domain actor needs the `Sockets` handle instead, for example to broadcast,
build the handle first. The handle is valid before the runtime starts, and
calls through it return an error until then.

For a deployed Ewe server, add `ewe.supervised` **after** beryl in a supervisor
owned by an OTP application. OTP stops children in reverse order: Ewe closes
its WebSockets with code `1001` (going away) while beryl can still run channel
callbacks. Starting Ewe from `main` alone does not give it this shutdown path.
The [showcase deployment](https://github.com/tylerbutler/beryl/tree/main/examples/showcase#startup-and-shutdown)
does this without starting the listeners of the demos it imports.

The live poll takes the shortcut and starts Ewe with `ewe.start`, as
[the previous section](#what-the-example-leaves-unsupervised) described. Use
the showcase deployment as the model for a real server.

## Sources and further reading

- [beryl supervision guide](/guides/supervision/)
- [`beryl.child_spec` and `beryl.stop`](https://github.com/tylerbutler/beryl/blob/main/packages/beryl/src/beryl.gleam)
- [beryl runtime architecture](/architecture/runtime/)
- [Error handling](/guides/error-handling/)

## Runnable checkpoint: step 05

```sh
cd examples/live_poll && gleam run -m live_poll/step_05
```

The checkpoint creates the `Sockets` handle and specification, starts the
supervision tree, and then starts Ewe on `http://localhost:8105`. Stop it with
Ctrl-C. That halts the BEAM at once and skips the graceful shutdown described
above.

Back to the [tutorial overview](/tutorial/).
