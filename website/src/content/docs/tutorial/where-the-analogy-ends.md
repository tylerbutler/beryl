---
title: Where the analogy ends
description: Follow a frame through beryl and learn where frontend model-update ideas stop matching runtime behavior.
---

The model-update vocabulary from the last chapters helps you organize your
code, but it can mislead you about how beryl runs that code. beryl does not
render a view, and it does not bring socket state back after a crash. Each
socket has its own actor, one router forwards messages between them, and with
channel handlers each joined topic has its own worker.

This chapter covers the runtime behavior the analogy leaves out. The
[architecture pages](/architecture/overview/) go into more detail.

## Follow one frame

A frame is one WebSocket message. A text frame takes this path:

```text
transport connection
  -> configured wire codec
  -> beryl router actor
  -> socket actor
  -> app update, or the topic's channel worker
  -> returned effects or actions
  -> encoded WebSocket frame or broadcast to subscribers
```

1. The transport owns the WebSocket connection. It enforces the frame size and
   frame rate limits, then decodes each frame with your codec. Bad input never
   reaches your code.
2. The router forwards the decoded value to the socket's actor, which checks
   the protocol state and builds a `socket.Input`.
3. With raw dispatch, your `update` receives that input. With `beryl/channel`,
   the socket actor passes it to the topic's worker, which runs the callback
   and sends its actions back.
4. The socket actor runs the effects in list order. A reply or push becomes an
   encoded frame. A broadcast goes to the router, which sends it to local
   sockets and, if configured, to PubSub.

The client payload is the only `Dynamic` value on this path. See
[how beryl handles a message](/architecture/message-lifecycle/) for every
phase of a connection.

## One actor per socket, one worker per channel

Raw `init` runs once per socket and returns one `Model`, which the socket
actor stores. The socket actor handles its mailbox one message at a time, so
its view of the model, topics, and heartbeat time is always consistent,
without locks.

With channels, each accepted topic gets its own worker process. The worker
holds that channel's state and runs its callbacks. The socket actor still owns
the connection and writes every frame.

This changes what a slow callback blocks:

- A slow raw `update` holds up everything on its socket: later messages,
  effects, and heartbeat checks. Other sockets are not affected.
- A slow channel callback holds up only its own topic. The socket's other
  topics keep going.
- The socket actor still waits while a channel's `join` runs and while a
  closing worker finishes, for up to five seconds each.

So keep slow work out of callbacks, as
[chapter 3](/tutorial/typed-messages-from-your-gleam-system/#keep-slow-work-outside-socket-callbacks)
showed. The live poll keeps shared state in `store.Store`, runs delayed work in
`timer.Timer`, and makes only short calls from its callbacks.

## A callback crash closes the smallest affected part

In Erlang, "let it crash" means letting a process die so that its supervisor
restarts it. If beryl did that, one bad callback would close every topic on
its socket. Instead, beryl catches the crash and closes only what it affected:

| Crash in | Result |
|---|---|
| raw `init` | The socket is not registered. |
| raw `Join`, or channel `join` | The join is rejected. |
| raw `Message` or `Binary`, or channel `on_message`, `on_info`, or `on_presence` | That topic closes. |
| raw `Info` | The whole socket closes. |
| raw `Closed` | The crash is logged, and teardown continues. |
| channel `on_terminate` | The crash is logged, and the close finishes without its actions. |

A raw `Info` message carries no topic, so beryl cannot narrow its crash to one
topic. A channel's info message belongs to one channel, so an `on_info` crash
closes only that channel. This is one more reason to include the topic in your
raw `Info` messages.

When a channel callback crashes, its worker keeps the state from before the
callback, so `on_terminate` still runs. After `on_terminate`, the worker stops,
and the channel's sender delivers nothing more. Keep `on_terminate` small. If a
worker stops unexpectedly instead, the topic closes with `phx_error` and
`on_terminate` cannot run, because the worker held the channel's state.

Other sockets keep running in every case. See
[what closes after a callback crash](/architecture/runtime/#what-closes-after-a-callback-crash)
for the full rules.

## A restart restores the service, not socket state

If the router crashes, its supervisor restarts it under the same
`beryl.Sockets` handle. Every socket actor stops when the router dies, so
clients see their connections close, then reconnect and join again with new
models and channel state. If one socket actor crashes, only its connection
closes.

Keep state that must survive in storage your application owns, as the example
does with `store.Store`. [Chapter 6](/tutorial/supervising-beryl/) covers the
supervision tree, restart limits, and graceful shutdown.

## Heartbeats check that a connection is alive

Phoenix clients send a heartbeat frame on the `phoenix` topic at a regular
interval. Each socket actor answers heartbeats itself, so your code never sees
them. The actor records the time of the last heartbeat and runs its own timer
to check it. There is no global sweep.

When a socket misses its deadline, beryl closes the transport and delivers
`Closed(topic, HeartbeatTimeout)` for every joined topic. Raw dispatch can
remove the topic from its model. The channel layer runs `on_terminate` for each
channel.

The final checkpoint sets heartbeat and abuse-control limits:

```gleam title="step_05.gleam"
beryl.config(wire.phoenix_codec())
// Close a socket that sends no heartbeat for 45 seconds.
|> beryl.with_heartbeat(timeout_ms: 45_000)
// At most 500 connections to this system on this node, and 20 per client
// IP address.
|> beryl.with_max_connections(500)
|> beryl.with_max_connections_per_ip(20)
// Close a connection that sends a frame larger than 16 KiB.
|> beryl.with_max_inbound_frame_bytes(16_384)
// Rate limits: frames per connection at the transport, then decoded
// messages and joins per socket in the runtime.
|> beryl.with_frame_rate(per_second: 20, burst: 40)
|> beryl.with_message_rate(per_second: 10, burst: 20)
|> beryl.with_join_rate(per_second: 4, burst: 8)
// A separate message rate for topics that match `poll:*`.
|> beryl.with_topic_rate(pattern: "poll:*", per_second: 5, burst: 10)
```

These values are illustrative, not production-validated defaults. Choose your
limits from the traffic you expect and the capacity you have, then test them.

## PubSub and presence live outside your model

PubSub sends broadcasts between BEAM nodes using Erlang `pg`, the built-in
process group library. When the router receives a broadcast from another node,
it sends it to the local socket actors.

Presence tracks which clients are on a topic. It is an actor your application
starts and owns, and it stores a CRDT: a data structure that many nodes can
change and still agree on. A presence effect can pause the rest of one
socket's effect list while the presence actor applies the change. Other
sockets keep going, and the paused socket then resumes in order.

Neither is a hidden field in your socket `Model`:

- configure PubSub when broadcasts must cross nodes;
- start and supervise presence when clients need a shared member list;
- keep capacity or authorization state in a process your app owns when a check
  and a change must happen together.

## Rules to remember

- beryl has no `view`.
- Raw `init` runs once per socket.
- One actor runs each socket. With channels, one worker runs each joined
  topic. A separate router keeps the socket list and the subscribers.
- Client payload stays `Dynamic` until your code decodes it.
- `JoinReference` and `ReplyReference` are protocol tokens. Do not try to
  rebuild them.
- The order of your effect list is the order on the wire.
- Raw effects can act on any topic. Channel actions apply to their own topic,
  and fewer of them are allowed during close.
- beryl catches callback crashes and closes only the affected join, topic, or
  socket.
- A supervisor restart brings dispatch back. It does not bring socket state
  back.

Keep facts about one connection in raw models or channel state. Keep shared
state in processes your app owns. Return short, ordered effect lists. Let
supervision restore services, and let clients restore their subscriptions when
they reconnect.

## Sources and further reading

- [How beryl works](/architecture/overview/)
- [Socket processes & restarts](/architecture/runtime/)
- [How beryl handles a message](/architecture/message-lifecycle/)
- [Choose a beryl API](/choosing-an-api/)
- [`beryl` source](https://github.com/tylerbutler/beryl/blob/main/packages/beryl/src/beryl.gleam)
- [`beryl/socket` source](https://github.com/tylerbutler/beryl/blob/main/packages/beryl/src/beryl/socket.gleam)
- [`beryl/channel` source](https://github.com/tylerbutler/beryl/blob/main/packages/beryl/src/beryl/channel.gleam)

## Runnable checkpoint: step 05

```sh
cd examples/live_poll && gleam run -m live_poll/step_05
```

Open `http://localhost:8105`, join `demo`, vote from two tabs, and close the
poll now or wait 60 seconds. The behavior matches step 04, but the runtime now
uses the heartbeat and abuse-control settings shown above. In another shell,
run `curl http://localhost:8105/healthz`. The expected response is `ok`.

Next: [Supervising beryl](/tutorial/supervising-beryl/).
