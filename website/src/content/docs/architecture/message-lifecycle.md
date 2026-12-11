---
title: How beryl handles a message
---

This page follows messages between a client and your app, one phase at a
time:

1. [Connect](#connect-and-initialize-a-socket): the client opens a WebSocket
   and your `init` runs.
2. [Join](#join-a-topic): the client asks to join a topic and your `update`
   accepts or rejects it.
3. [Send events](#handle-a-client-event): the client sends events on a joined
   topic.
4. [Broadcast](#send-one-event-to-many-sockets): one event goes to every
   socket on a topic, on every node.
5. [Heartbeat](#detect-an-inactive-connection): beryl closes connections that
   stop responding.
6. [Disconnect](#disconnect-a-socket): the connection closes and your app
   cleans up.

The diagrams use raw dispatch (`init` and `update`). The
[last section](#how-channel-handlers-use-this-path) shows how channel
handlers fit into the same path.

## Connect and initialize a socket

```mermaid
sequenceDiagram
  participant Client
  participant Transport as WebSocket adapter
  participant Router as router
  participant Socket as socket actor
  participant App as your init
  Client->>Transport: WebSocket upgrade
  Transport->>Transport: generate socket id, build ConnectSeed
  Transport->>Socket: start one actor
  Transport->>Router: admit_socket(actor, owner, ...)
  Router->>Socket: admission accepted
  Socket->>App: init(ConnectInfo)
  App-->>Socket: #(model, effects)
```

1. The client requests a WebSocket upgrade.
2. The transport generates a unique socket ID and builds a `ConnectSeed` from
   the request's path, query, and headers.
3. The transport starts a socket actor and registers it, with its send
   functions, with the router.
4. The socket actor calls your `init` with a `ConnectInfo`. It contains the
   socket ID, the seed, and a typed `Sender` for server-side messages.
5. The actor stores the model that `init` returns.

## Join a topic

```mermaid
sequenceDiagram
  participant Client
  participant Transport as WebSocket adapter
  participant Wire as wire/codec
  participant Router as router
  participant Socket as socket actor
  participant App as your update
  Client->>Transport: text frame [join_ref, ref, topic, "phx_join", payload]
  Transport->>Wire: decode_text
  Wire-->>Router: route_decoded(join)
  Router->>Socket: forward decoded join
  Socket->>Socket: validate topic (length, reserved names, rate, cap)
  Socket->>App: update(model, Join(topic, payload, reference))
  App-->>Socket: Next(model, [AcceptJoin(reference, reply)]) / [RejectJoin(reference, reason)]
  Socket->>Router: index subscription (on accept)
  Socket-->>Client: phx_reply (ok/error)
```

1. The client sends a `phx_join` frame.
2. The connection process decodes the frame, and the router forwards it to
   the socket actor.
3. The socket actor validates the topic: its length, reserved names, the join
   rate, and the topic cap.
4. Your `update` receives a `Join` input and returns an `AcceptJoin` or
   `RejectJoin` effect.
5. On accept, the router adds the socket to the topic's subscribers. The
   client receives a `phx_reply` with an `ok` or `error` status.

If `update` does not answer a `Join`, the runtime rejects it.

## Handle a client event

```mermaid
sequenceDiagram
  participant Client
  participant Router as router
  participant Socket as socket actor
  participant App as your update
  Client->>Router: decoded frame [.., topic, event, payload]
  Router->>Socket: forward frame
  Socket->>App: update(model, Message(topic, event, payload, reference))
  App-->>Socket: Next(model, effects)
  Socket-->>Client: apply effects in order (ReplyOk, Push, ...)
```

After a successful join, each frame on that topic reaches `update` as a
`Message` input. The returned effects can reply, push, broadcast, or change
presence. The socket actor applies them in order. An empty list sends nothing.

## Send one event to many sockets

```mermaid
sequenceDiagram
  participant Origin as origin update/app
  participant Socket as origin socket actor
  participant Router as router
  participant PS as pubsub (pg)
  participant Subs as subscriber socket actors
  Origin->>Socket: Broadcast(topic, event, payload)
  Socket->>Router: broadcast
  Router-->>Subs: send to local subscribers
  Router->>PS: broadcast_from (send to other nodes)
  PS-->>Router: deliver to each remote router
```

A broadcast sends one event to every socket on a topic.

| Includes the source socket | Excludes the source socket |
|---|---|
| `Broadcast` effect, `beryl.broadcast` | `BroadcastFrom` effect, `beryl.broadcast_from` |

The router sends the event to local subscribers. With PubSub configured, it
also sends the event through Erlang `pg` to the routers on other nodes, and
each one delivers it to its own local subscribers.

## Detect an inactive connection

```mermaid
sequenceDiagram
  participant Client
  participant Socket as socket actor
  Client->>Socket: [.., "phoenix", "heartbeat", {}]
  Socket-->>Client: heartbeat_reply
  Note over Socket: recurring timer checks last-seen
  Socket->>Socket: close after deadline (Closed(HeartbeatTimeout) to app)
```

Clients send a `heartbeat` frame on the `"phoenix"` topic at a regular
interval. The socket actor replies and records the time. Your app never sees
heartbeat frames.

Each socket actor runs its own timer. When the deadline passes without a
heartbeat, the actor closes the socket and sends
`Closed(topic, HeartbeatTimeout)` to `update` for each joined topic.

## Disconnect a socket

```mermaid
sequenceDiagram
  participant Client
  participant Transport as WebSocket adapter
  participant Router as router
  participant Socket as socket actor
  participant App as your update
  Client->>Transport: socket close
  Transport->>Router: socket_disconnected(id)
  Router->>Socket: disconnect
  Socket->>App: update(model, Closed(topic, reason)) per joined topic
  Socket->>Router: remove subscriptions and actor entry
```

1. The client closes the WebSocket, and the transport notifies the router.
2. The router forwards the close to the socket actor.
3. The actor sends `Closed(topic, reason)` to `update` for each joined topic.
4. The actor removes its socket state and asks the router to remove its
   subscriptions.

Client leaves, heartbeat timeouts, `KickTopic`, and a graceful `beryl.stop`
all use this same `Closed` path.

## Message order

Each socket actor handles its mailbox in order, one message at a time. The
router handles subscription changes and broadcasts in its own mailbox. See
[order of replies, pushes, and broadcasts](/architecture/runtime/#order-of-replies-pushes-and-broadcasts)
for the details.

## How channel handlers use this path

With `beryl/channel`, each accepted topic gets its own worker process. The
socket actor still owns the connection and writes every frame. The worker
runs the channel's callbacks and sends their actions back to the socket actor.

| Runtime input | What the channel layer does |
|---|---|
| `Join(topic, payload, reference)` | The first matching handler wins. Its `join` runs while the worker starts, and the socket actor waits for the result. Accepting emits `AcceptJoin` followed by the join's actions; refusing emits `RejectJoin`. A topic with no matching handler is refused with `{"reason": "unmatched topic"}` before any worker starts. |
| `Message(topic, ..)` | The socket actor passes it to the topic's worker, which runs `on_message`. |
| `Binary(topic, ..)` | Ignored. |
| `channel.notify` message | Goes straight to the join's worker. A message for a join that has ended reaches no process. |
| `Closed(topic, reason)` | The socket actor passes it to the worker, which runs `on_terminate`. The socket actor applies any earlier results, then the termination actions, then sends the terminal frame. |

If `on_terminate` panics, beryl logs it and finishes the close without its
actions. The worker stops either way, so its sender delivers nothing
afterwards. See [what closes after a callback crash](/architecture/runtime/#what-closes-after-a-callback-crash).

Each channel action maps to one core effect, and the runtime keeps their
order. An asynchronous presence effect can pause one socket while other
sockets continue.

## Source files

- `packages/beryl_ewe/src/beryl_ewe.gleam` and `packages/beryl_mist/src/beryl_mist.gleam`: connect, close, decode, and route frames
- `src/beryl/runtime.gleam`: event dispatch, effect application, heartbeat timer
- `src/beryl/wire.gleam`, `src/beryl/wire/codec.gleam`: decode and encode frames
- `src/beryl/pubsub.gleam`: send broadcasts to subscribers
