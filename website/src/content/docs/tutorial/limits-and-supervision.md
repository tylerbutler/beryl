---
title: 5. Limits and supervision
description: Protect your live poll with heartbeats, connection caps, and rate limits, and supervise every process in a RestForOne OTP tree.
---

Steps 1 through 4 focused on application behavior: joining channels, sharing
votes, tracking live viewers with presence, expiring polls on a timer, and
composing multiple channels on one socket. Before deploying a real-time server,
two operational concerns remain: bounding abusive traffic so one client cannot
starve the node, and supervising *every* process so crashes recover cleanly and
shutdown drains connections in order.

Step 5 finishes the live poll by adding heartbeat and rate limits, exposing a
`/healthz` endpoint, and placing `presence`, `store`, `timer`, `beryl`, and
`ewe` into a single five-child `RestForOne` supervision tree.

## Configure heartbeats, connection caps, and rate limits

`step_05.gleam` layers transport and runtime protections onto `beryl.config`
before passing it to `channel.supervised`:

```gleam file="examples/live_poll/src/live_poll/step_05.gleam#config"
```

Each setting enforces a specific boundary:

- **Heartbeats (`with_heartbeat`)**: Phoenix clients send periodic heartbeats on
  the `"phoenix"` topic. Each socket actor answers heartbeats itself and runs
  its own deadline timer; if a client goes silent for 45 seconds, beryl closes
  the connection and invokes `on_terminate` on every joined channel.
- **Connection caps (`with_max_connections`, `with_max_connections_per_ip`)**:
  Reject new upgrades with HTTP `429 Too Many Requests` once either limit is
  reached.
- **Frame size (`with_max_inbound_frame_bytes`)**: Close any connection that
  sends a frame larger than 16 KiB before decoding it.
- **Rate limits (`with_frame_rate`, `with_message_rate`, `with_join_rate`,
  `with_topic_rate`)**: Bound raw frames at the transport layer and decoded
  messages or joins in the runtime. Here, `with_topic_rate` caps `poll:*`
  messages at 5 per second with a burst of 10. Over-rate messages are dropped
  silently without a reply, while over-rate joins receive an error reply with
  `reason: "rate_limited"`.

Treat these numbers as tutorial examples rather than universal defaults; choose
production values from measured traffic and load tests. See
[Production hardening](/guides/production-hardening/) and
[Overload handling](/guides/overload/) for the full set of controls.

## Supervise your own actors with registered names

In Steps 2 through 4, `store.start()` and `timer.start()` returned raw
`process.Subject` values tied to a single process ID. Simply handing such an
actor to an OTP supervisor is not enough: if the supervisor restarts the actor,
the replacement gets a new PID, leaving every channel closure holding a dead
`Subject`.

`beryl.Sockets` and `presence.Handle` solve this by routing through registered
process names instead of raw PIDs. In Step 5, `store.supervised()` and
`timer.supervised()` apply the exact same OTP pattern using
`process.new_name`, `actor.named`, and `process.named_subject`:

```gleam file="examples/live_poll/src/live_poll/store.gleam#supervised"
```

Now every handle—`presence_handle`, `polls`, `clock`, and `sockets`—remains
valid across supervisor restarts.

## Build the five-child `RestForOne` supervision tree

With name-backed child specifications for every component, `step_05.gleam`
creates the `beryl` and `ewe` specifications and starts all five children under
one `RestForOne` root supervisor:

```gleam file="examples/live_poll/src/live_poll/step_05.gleam#child-spec,supervise"
```

```text
root supervisor (RestForOne)
├── 1. presence.supervised   (beryl/presence CRDT actor)
├── 2. store.supervised      (live_poll/store actor)
├── 3. timer.supervised      (live_poll/timer actor)
├── 4. channel.supervised    (beryl subtree: socket factory, topic workers, router, limiter)
└── 5. ewe.supervised        (HTTP & WebSocket listener on localhost:8105)
```

Putting these five children in a `RestForOne` supervisor in this exact order
handles three lifecycle events cleanly:

1. **Ordered startup**: `presence`, `store`, and `timer` are all running before
   `beryl` starts, and `beryl` is ready to admit sockets before `ewe` opens
   port `8105`.
2. **Consistent crash recovery**: If `store` crashes, `RestForOne` restarts
   `store`, `timer`, `beryl`, and `ewe` downstream. Because `store` starts
   empty, restarting `beryl` forces connected clients to reconnect and re-join
   their rooms cleanly instead of keeping stale joins against an empty store.
   Meanwhile, if beryl's own internal router crashes, beryl's subtree
   supervisor restarts it (up to 3 restarts in 5 seconds) without touching
   `presence`, `store`, or `timer`.
3. **Graceful reverse-order shutdown**: When the supervisor stops, OTP shuts
   children down in reverse order. `ewe` stops accepting new connections and
   closes active WebSockets with code `1001` (going away) while `beryl`,
   `store`, and `timer` are still alive to cancel timers and run `on_terminate`
   callbacks. Because `beryl_specification` is marked
   `supervision.significant(True)` with `auto_shutdown(AnySignificant)`, calling
   `beryl.stop(sockets)` also shuts down the supervisor and listener cleanly
   instead of leaving `ewe` accepting upgrades against a stopped runtime. And
   `/healthz` checks `beryl/snapshot.queue(sockets)` so it returns `200 ok`
   while the runtime is alive and `503 unavailable` once stopped.

## What happens when a callback crashes or restarts

beryl's channel layer isolates failures tightly:

- Each connected socket runs in its own socket actor, and each joined topic
  runs in its own worker process beneath that socket actor.
- If a channel callback panics in `join`, only that join is rejected. If a
  callback panics in `on_message`, `on_info`, or `on_presence`, beryl catches
  the panic, closes only that topic, and leaves other topics on the same socket
  and every other connected client untouched.
- A router restart restores the service under the same `beryl.Sockets` handle,
  while active socket actors and in-memory channel state are dropped so
  Phoenix clients reconnect and rejoin cleanly.

For the full supervision subtree, limiter ETS checkpointing, and crash matrix,
see [Supervision](/guides/supervision/) and
[Socket processes & restarts](/architecture/runtime/).

## Try checkpoint 5

Stop Step 4 with Ctrl-C, then start the fully supervised Step 5 server:

```sh
cd examples/live_poll && gleam run -m live_poll/step_05
```

Open `http://localhost:8105` in two tabs, join `demo`, and verify that voting,
**Viewers online**, the `guide` welcome tip, and **Close poll now** all work
together.

Next, test the `poll:*` topic rate limit. Join a fresh room (such as `burst`)
in one tab, open the browser's developer console, and fire 20 votes at once
through the page's exposed helper:

```js
for (let i = 0; i < 20; i++) window.livePoll.push('vote', { option: 'gleam' })
```

The Gleam vote count stops around 10 (the burst ceiling configured in
`with_topic_rate`), because beryl drops the over-rate messages without sending
a reply. About 10 seconds later, when the dropped pushes time out on the
client, the status line changes to `No reply to vote`.

Finally, verify the health endpoint from another terminal:

```sh
curl http://localhost:8105/healthz
```

The server responds with `ok`.

## Where to go next

- [Channel handlers](/guides/channels/): binary messages, deferred replies, and
  custom error handling in `beryl/channel`.
- [Presence](/guides/presence/) and [PubSub](/guides/pubsub/): replicate
  broadcasts and viewer rosters across a multi-node BEAM cluster.
- [Supervision](/guides/supervision/) and
  [Production hardening](/guides/production-hardening/): tune restart budgets,
  graceful shutdown, telemetry, and origin checks.
- [Coming from Elm and Lustre](/guides/coming-from-elm-and-lustre/): see how
  beryl's lower-level raw dispatch (`beryl.supervised`) maps onto `Model`,
  `Msg`, `init`, `update`, and `Effect`.
