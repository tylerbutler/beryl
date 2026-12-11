---
title: Socket processes & restarts
---

The runtime is a small set of processes. One shared router forwards messages.
Each connected socket gets its own actor, where your `init` and `update` run.
With the channel layer, each joined topic also gets a worker, where the
channel's callbacks run.

## Processes at a glance

| Process | How many | Owns | Runs |
|---|---|---|---|
| Router | One per beryl system | Admission, the topic subscriber index, the PubSub subscription, stats, and the socket actor table | Matching and forwarding only; no app callbacks |
| Socket actor | One per connection | The app model, send functions, joined topics, heartbeat time, and rate-limit buckets | `init` and `update` |
| Topic worker | One per socket/topic join (channel layer only) | The channel's private state | `join`, `on_message`, `on_info`, `on_presence`, and `on_terminate` |
| Transport connection process | One per connection | WebSocket state, frame limits, and decoding | WebSocket writes |

The application starts and owns presence and groups as separate supervised
children. PubSub wraps Erlang `pg` and is not a runtime child.

## How the processes divide the work

### Socket actors

A socket actor handles its mailbox one message at a time. This serializes the
socket's `update` calls and protocol effects without locks. Each event uses
the model returned by the previous `update`. A slow raw callback delays only
its own socket.

The socket actor also owns that socket's rate-limit buckets for decoded
messages, joins, and channels.

### Topic workers

With the channel layer, the socket actor starts a linked supervisor for its
topic workers.

- A worker runs `join` while it starts, and the socket actor waits for the
  result.
- The worker runs `on_message`, `on_info`, and `on_presence` (when
  registered), then sends the resulting effects to the socket actor.
- The socket actor applies effects in arrival order and queues each frame for
  the transport. Effects for one topic keep their order; effects for different
  topics can interleave.
- When a topic closes, the socket actor tells the worker to close before it
  drops the topic's reply references. A push or reply the worker computed
  before the leave can still be delivered.

### What can still block a socket

Callbacks on different topics can run at the same time, but the isolation is
not complete:

- Worker startup during a join and ordered worker shutdown make the socket
  actor wait. Each has a 5-second timeout.
- A slow raw callback blocks every topic on its socket.
- A pending presence change pauses ordered work for its socket.
- The presence actor is shared, so a slow presence actor can delay changes
  from many sockets.

### Router and transports

The router only matches and forwards messages. Transport connection processes
manage WebSocket state, enforce frame limits, and decode frames before
anything reaches the router.

## Data stored for each socket

Each socket actor keeps:

- **The app model**: the value `init` returns, passed through every `update`.
- **Socket tracking**: the text and binary send functions, the closer, and
  the set of joined topics, including joins still waiting for `AcceptJoin` or
  `RejectJoin`.
- **Heartbeat last-seen**: a monotonic timestamp, updated on each heartbeat
  and checked by the actor's own timer.

The router keeps:

- **Topic subscribers**: for each active topic, the IDs of the sockets joined
  to it. Socket actors update this map when they join and leave.
- **The actor table**: socket ID to socket actor, with a monitor on each actor
  so a crashed actor's entries are removed instead of leaked.

## How beryl preserves app types

The router and socket actors work with your app's `model` and `msg` types.
`beryl.supervised` captures your typed functions in closures. The public
`Sockets` handle and the transport interface therefore need no type
parameters, but the runtime still keeps typed state. It uses no unchecked
casts and never converts your state to `Dynamic`. PubSub validates each raw mailbox message
before converting its payload.

Server-side messages work the same way. `init` receives a typed `Sender(msg)`
that captures your message type. `socket.notify` sends a message that arrives
in `update` as `Info(msg)`.

`channel.supervised` uses the same approach. Its router captures each
handler's state and message types in closures. Each socket-level message also
records its topic and join generation, and the runtime checks both before
delivery. A message meant for an earlier join of a topic cannot reach a later
join.

## How incoming frames reach your app

1. **Decode in the connection process.** The transport decodes each raw frame
   with the configured codec, so malformed input never reaches the runtime.
   See [WebSocket frames & transports](/architecture/wire-and-transport).
2. **Route to `update`.** The connection process sends the decoded message to
   the router, which forwards it to the socket's actor. The actor turns it
   into an `Input`:

| Frame | Result |
|---|---|
| `phx_join` | The actor validates the topic (length, control characters, the reserved `beryl:` prefix, the join rate, and the topic cap), then delivers `Join(topic, payload, reference)`. The join stays pending until an effect answers it. An unanswered join is rejected. |
| Any other event on a joined topic | `Message(topic, event, payload, reference)` |
| `heartbeat` | Answered by the socket actor. Your app never sees it. |
| `phx_leave` | The actor acknowledges the leave, then delivers `Closed(topic, Normal)`. |
| Binary frame | Decoded by the codec's binary decoder when it has one, and routed as a binary message. Otherwise delivered raw as `Binary(topic, data)` to each joined topic. |

## Order of replies, pushes, and broadcasts

The socket actor applies effects in list order and calls its send functions
in that order.

- With Mist and Ewe, each send function queues a `SendText` or `SendBinary`
  request for the transport connection process, which writes the frame. The
  socket actor owns the order; the connection process owns the writes.
- An `AcceptJoin` is therefore queued before a later `Push`, and the frames
  reach the wire in that order.
- A successful send result means the frame was queued. It does not mean the
  write completed or the client received it.
- A `Broadcast` goes through the router, which sends a copy to each recipient
  actor. The source socket queues its own copy at the broadcast's position in
  the effect list.
- `KickTopic` closes its topic at the end of the effect list. On a joined
  topic, `[KickTopic(topic), Push(topic, "last", payload)]` sends the push
  before the `Closed` input and the terminal close frame.

### Presence changes pause the socket

Most effect lists are applied in one actor turn. `PresenceTrack` and
`PresenceUntrack` are the exception, because the presence actor applies them.

1. The runtime pauses the rest of the socket's effect list and queues later
   input for that socket.
2. When the presence actor responds, the runtime resumes at the next effect.

The socket's effect order is preserved. Other sockets, broadcasts, heartbeat
checks, and shutdown work continue meanwhile, so an unrelated broadcast can
arrive between two effects from the paused socket.

## Input order when a client disconnects

The router applies at most 16 queued disconnects per turn, then returns to its
mailbox, so a burst of disconnects cannot monopolize it. Data and disconnects
keep their first-in, first-out order.

### Draining admitted input

A disconnect does not discard frames that arrived before it.

1. The router forwards frames it admitted before the disconnect, then closes
   the socket's input queue.
2. The socket actor processes that admitted input and applies the resulting
   effects.
3. The socket actor then delivers `Closed(topic, Normal)`. Channel handlers
   see this work before `on_terminate`.

Replies and pushes produced during the drain can fail because the client has
already gone. Draining does not confirm network delivery.

### Capacity during the drain

- Disconnect requests merge into one lifecycle control per registered socket,
  even when the router's data queue is full. These controls use no data
  capacity.
- Input, reply references, worker reports, and effects still count against
  their item and byte limits during the drain.

### What ends the drain early

- Overload rejection, a callback failure, heartbeat expiry, owner death, or
  shutdown.
- A fatal admission failure while applying admitted work. It aborts later
  effects, even after the input queue closed normally. Rejecting new input
  because the queue is already closed does not abort the drain.
- On shutdown, socket actors get two seconds to drain, then blocked actors are
  killed.

A disconnect cannot interrupt a blocked raw callback.

### Stale disconnects

Socket targets are stored outside the queue's compare-and-swap ledger.
Registry epochs keep a stale disconnect from closing a newer socket that
reuses the same ID.

## What closes after a callback crash

The runtime catches crashes in app callbacks and closes only what the crash
affected, so other sockets keep running. Before logging, beryl formats each
crash description into a UTF-8 binary of at most 512 Unicode code points
(2048 bytes) and does not re-raise the exception. Each description preserves
the exception class (`error`, `exit`, or `throw`), a depth-limited reason,
and up to three call sites with module, function, arity, and available file
and line metadata while omitting stack arguments. Half of the text budget is
reserved for call sites (capped at 80 code points per frame) so a large
reason cannot push stack locations out of the log, though the reason can
still hold application data, so keep secrets out of exceptions.

| Raw dispatch callback | Result |
|---|---|
| `init` | The socket is not registered. |
| `update` with `Join` | The join is rejected. |
| `update` with `Message` or `Binary` | That topic closes. |
| `update` with `Info` | The socket closes, because the message has no topic. |
| `update` with `Closed` | The crash is logged and teardown continues. |

| Channel callback | Result |
|---|---|
| `join` | The join is rejected. |
| `on_message`, `on_info`, or `on_presence` | That topic closes. The worker keeps its previous state, so `on_terminate` still runs. |
| `on_terminate` | Its actions are discarded and the worker stops. |
| Worker stops unexpectedly | The topic closes with `phx_error`. `on_terminate` cannot run, because the worker held the channel state. Closing continues for sibling channels. |

This differs from OTP's usual "let it crash" model. If a callback crash
stopped the socket actor, one topic's error would close every topic on that
socket. beryl instead discards the failed callback's result and closes only
the affected join, topic, or socket. It never continues with a partial
result.

Faults outside callbacks can still stop the socket actor, which closes that
socket. A router fault goes to supervision.

## Detect inactive sockets

Each socket actor checks its own heartbeat every half of the `with_heartbeat` timeout.
There is no global sweep. When the time since the last heartbeat exceeds the
timeout, the actor:

1. sends `Closed(topic, HeartbeatTimeout)` for each joined topic,
2. calls the transport's closer, and
3. removes all of the socket's state.

`supervised` rejects timeouts below 2, because integer division would make the
check interval zero.

## Restart behavior

`supervised` always runs the runtime under supervision. The router and a
shared socket factory start under an internal one-for-one supervisor that
tolerates **3 restarts in 5 seconds**.

```mermaid
flowchart TB
  APP["application supervisor"]
  APP --> SUP["beryl internal supervisor<br/>one-for-one, 3 restarts / 5s"]
  SUP --> FACTORY["socket factory supervisor (Permanent)"]
  FACTORY --> SA1["socket actor (one per connection, Temporary)<br/>model, heartbeat, protocol effects"]
  SUP --> RT["router actor (significant Transient)<br/>init/update captured in child spec"]
  SUP -. optional .-> LS["limiter supervisor<br/>rest-for-one, 3 restarts / 5s"]
  LS --> CM["checkpoint manager (Permanent)"]
  LS --> LIMITER["connection limiter (Permanent)<br/>private ETS checkpoint owner"]
  RT <-. "mutual monitors" .-> SA1
  SA1 --> WS["topic worker supervisor<br/>(channel layer, linked)"]
  WS --> W["topic workers (one per socket/topic join, Temporary)<br/>channel state and callbacks"]
  SA1 -. "ordered send requests" .-> TRANSPORT["transport connection process<br/>WebSocket frame writes"]
  TRANSPORT -. "monitors" .-> RT
```

Socket actors are `Temporary` children of the factory. The transport requests
a child, and the router registers it before your `init` runs. The router and
each socket actor monitor each other.

The child specification holds your `init` and `update` closures, so a
restarted router resumes dispatch without a registration step. The router
also uses a stable registered name, so the `Sockets` handle keeps working
after a restart. Sends during the restart window return an admission error.

| What fails | What happens |
|---|---|
| Router | All socket actors stop. Transports also monitor the router and close their connections. The new router starts with no sockets, so clients must reconnect and rejoin. |
| Socket factory | All of its socket actors stop. The router removes their routing and presence state and closes their transports. The router keeps its generation. The `Permanent` factory restarts under its stable name and accepts new connections. |
| Socket actor | Only its connection and topics close. |
| Topic worker | Only its topic closes. |
| Connection limiter | The checkpoint manager keeps its checkpoint. The replacement takes over the same private table and recovers counts, reservations, and rate buckets. |
| Checkpoint manager | The limiter restarts with empty admission state. The router and factory keep running. The limiter supervisor uses `RestForOne` with the manager first. |

Socket actors and topic workers are `Temporary`. Supervision does not restart
them or rebuild models, references, or memberships. Recovery takes a new
connection and new joins, or just a rejoin if only a topic's worker stopped.

The router is significant and `Transient`, so a graceful `beryl.stop` is
final. A stop first completes in-flight presence work, then stops the socket
actors, killing any that stay blocked in an app callback. The router drains
before the factory shuts down, and the factory terminates any surviving
children.

PubSub is **not** part of this tree; Erlang `pg` starts and stops it.
Presence and groups provide child specifications for your own supervision
tree. See the [Supervision guide](/guides/supervision/).

## Queue limits and overload

beryl limits each local queue. A reservation covers queued, running, and
deferred work until it completes or is cancelled. These limits do not add up
to an end-to-end or node-wide memory bound. See
[overload handling](/guides/overload/) for configuration and the `Result`
APIs.

| Boundary | Limit and overload behavior |
|---|---|
| Connection admission | Optional per-IP attempt-rate and concurrent-connection limits, plus a per-system concurrent-connection limit on each node. All are off by default. Each beryl system owns its limiter. A rejected upgrade receives HTTP `429`. |
| Complete inbound frames | Frames over 1 MiB (the default), measured after assembly, close the connection. Optional frame-rate limiting drops over-rate frames before decoding. Neither limits buffers before assembly or router queues. |
| Decoded socket input | Optional per-socket message, join, and channel/topic rate buckets, off by default. Over-rate messages are dropped; over-rate joins get an error reply. These are not worker queue limits. |
| Topic-worker input | 256 outstanding inputs and 8 MiB per worker. Rejected client input closes the topic; rejected server notifications return errors. |
| Worker reports and action batches | One normal report per worker, charged to the socket. Each callback result is limited to 256 effects and 8 MiB. A rejected batch applies none of its effects. |
| Socket work and deferred presence work | 1024 items and 8 MiB, including active effects, reports, and unanswered references. A paused presence change keeps its capacity. |
| Shared router ingress and fan-out | 4096 items and 32 MiB, reserved before local publication and connection-child startup. Fan-out reserves capacity at each destination and continues past saturated recipients. |
| Presence mutations | 4096 items and 32 MiB, including reserved cleanup for runtime sessions. A pending call that times out is cancelled; a running one keeps its capacity. |
| Generic PubSub and remote presence sync | Not limited before receipt. Fan-out to local sockets still needs admission. |
| Outbound connection queue | Each transport connection has a configurable budget of frames and referenced binary bytes, held until the write completes or the connection closes. A connection whose writer falls behind closes when it reaches the budget. Inbound buffering before a frame arrives is not counted. |

Counted bytes cover inspectable structure and binary allocations, not closure
environments or arbitrary app state. Queue snapshots and
`[beryl, queue, occupancy]` telemetry report occupancy, rejections, and age.

- When an owner dies, its reservations become invalid.
- Recovery reclaims unpublished work from dead producers.
- Published work stays counted until it is consumed or cancelled.

### Connection limiter accounting

When you enable a connection ceiling or per-IP connection rate, the
connection limiter enforces its own pending-work budget (256 items and 8 MiB
by default). Each acquire reserves two items (one for the request and one for
its completion or cancellation) while each bind reserves one item, so
saturation cannot stop callers or the limiter from running reserved cleanup.

After publishing an acquire request, the caller waits up to 100 ms; timed-out
queued requests cannot acquire a slot later, and cleanup reclaims any slot
the limiter had already started granting. Every 100 ms, the limiter sweeps
holder tokens to reclaim cancelled permits even when a failed-bind caller
exits before sending its release notice. Before rejecting an acquire at a
connection ceiling, it runs that same token sweep so released capacity can
be reused immediately, taking time proportional to the number of live
holders. After a limiter worker restart, acknowledged live holders survive
through the ETS checkpoint, whereas pending requests and unacknowledged
grants do not. The pending-work queue does not limit live-holder state or
per-IP rate history.

Outbound budgets limit the damage from slow clients, but they are not an
end-to-end memory cap, and heartbeat checks cannot interrupt a blocked
callback. Keep connection and topic counts finite, add deployment-level
limits, and measure your own workload.

## Performance evidence

[#371](https://github.com/tylerbutler/beryl/pull/371) is a protocol smoke
test, not a capacity comparison.

The [ADR 0005 measurements](https://github.com/tylerbutler/beryl/blob/main/docs/adr/0005-socket-actor-supervision.md#results)
compare direct and factory startup at a requested 2,000 connections per
second, with Mist on Erlang 27.2.1 and 12 schedulers, three runs per design.
They support that narrow start-rate comparison only. They are not a
throughput, latency, memory, or recovery guarantee.

[#400](https://github.com/tylerbutler/beryl/issues/400) tracks broader
workload baselines: slow readers, hot workers, presence delays, combined
router load, and crash and reconnect recovery.

## Source files

- `src/beryl/runtime.gleam`: socket and model tracking, event delivery, effects, heartbeat timers, crash handling, admission, and shutdown
- `src/beryl.gleam`: `supervised`, the supervised child specification, and the typed functions that start the runtime and socket actors
- `src/beryl/transport/server.gleam`: connection admission and the ordered outbound send requests that Mist and Ewe consume
