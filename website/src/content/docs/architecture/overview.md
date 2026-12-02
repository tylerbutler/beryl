---
title: How beryl works
description: Follow data through beryl, find each process, and locate its source module.
---

beryl is a socket runtime built on OTP actors and Erlang `pg`.

- **Your app** plugs in either an `init` and `update` pair (raw dispatch,
  through `beryl.supervised`) or a typed table of channel handlers (through
  `channel.supervised`).
- **The runtime** dispatches each decoded message to your code and applies
  the effects it returns.
- **Codecs and transports** are pluggable. beryl includes a Phoenix-compatible
  codec and WebSocket transports for Mist and Ewe.
- **Presence and groups** run in their own actors.
- **PubSub** is the only part that sends data between nodes.

## Key terms

- **Runtime**: the router, the socket actors, and any channel workers,
  together. It is not a single process.
- **Topic worker**: a process for one socket's join of one topic. It is not
  shared by every subscriber of that topic.

## Choose a page

Each page covers one subsystem and lists its source files. If you are new to
the internals, start with socket processes, then follow a message.

- [How beryl handles a message](/architecture/message-lifecycle): how a frame travels from the WebSocket to your `update` and back
- [Socket processes & restarts](/architecture/runtime): the router, one process per socket, one worker per joined topic, ordering, limits, and restarts
- [Broadcasts across nodes](/architecture/pubsub-and-distribution): Erlang `pg` groups, sender exclusion, and cluster security
- [Presence](/architecture/presence): CRDT-backed presence tracking, diffs, and replication
- [WebSocket frames & transports](/architecture/wire-and-transport): codecs, Phoenix frames, and the Mist and Ewe adapters

## How data moves through beryl

```mermaid
flowchart TB
  T["WebSocket Transport<br/>beryl_mist · beryl_ewe"]
  W["Wire Protocol<br/>beryl/wire · beryl/wire/codec"]
  RT["Runtime<br/>router + one actor per socket<br/>+ one worker per channel<br/>beryl/runtime"]
  subgraph App["Your app"]
    C["channel handlers<br/>beryl/channel"]
    U["init / update<br/>beryl/socket"]
    C --> U
  end
  subgraph Domain["Domain actors"]
    P["Presence<br/>beryl/presence"]
    G["Groups<br/>beryl/group"]
  end
  PS["PubSub (Erlang pg)<br/>beryl/pubsub"]
  T --> W --> RT --> App
  RT --> Domain
  RT --> PS
```

1. The transport receives a WebSocket frame.
2. The codec decodes it.
3. The runtime routes it to the socket's actor, which calls your code.
4. The runtime applies the effects you return. They can reach presence,
   groups, and PubSub.

## Process ownership and restart behavior

```mermaid
flowchart TB
  S["beryl internal supervisor<br/>one-for-one, 3 restarts / 5s"]
  S --> SF["socket factory supervisor (Permanent)"]
  SF --> SA["socket actors<br/>one per connection, Temporary"]
  S --> RT["router actor (significant Transient)"]
  S -. optional .-> LS["limiter supervisor<br/>rest-for-one, 3 restarts / 5s"]
  LS --> CM["checkpoint manager (Permanent)"]
  LS --> CL["connection limiter (Permanent)<br/>private ETS checkpoint owner"]
  RT <-. "mutual monitors" .-> SA
  SA --> TS["topic worker supervisor<br/>channel layer, linked"]
  TS --> TW["topic workers<br/>one per socket/topic join, Temporary"]
  SA -. "ordered send requests" .-> T["transport connection process<br/>WebSocket writes"]
  PR["presence (app-started)"]
  GR["groups (app-started)"]
  SA -. "async mutation" .-> PR
```

`supervised` supervises the router and the socket factory. Each transport
connection asks the factory for a temporary socket actor.

| Process | Responsibility |
|---|---|
| Socket actor | Keeps protocol and effect order for one socket |
| Topic worker | Owns one topic's channel state and runs its callbacks |
| Transport connection process | Writes frames to the network |
| Connection limiter (optional) | Tracks connection admission in a private ETS checkpoint |
| Checkpoint manager | Holds the limiter's checkpoint while the limiter restarts |
| Presence and groups | Started and owned by your application |

What a fault closes:

- A socket actor fault closes that socket.
- A worker fault closes its topic.
- A router or factory fault closes the affected runtime's connections.
- A limiter fault keeps the checkpoint, because the manager holds it. A
  manager fault restarts the limiter with empty admission state. Router and
  factory restarts do not reset the checkpoint.

Temporary children are not restarted. Clients reconnect and rejoin instead of
resuming an old session. See the [Supervision guide](/guides/supervision/).

### Shared resources

Slow channel callbacks do not block sibling workers. Joins, ordered closes,
and presence work can still delay a socket's effects. The router and presence
actor are shared by all sockets, and transport queues can grow behind slow
readers.

See [queue limits and overload](/architecture/runtime/#queue-limits-and-overload)
and [performance evidence](/architecture/runtime/#performance-evidence) for
current limits. [#397](https://github.com/tylerbutler/beryl/issues/397) and
[#400](https://github.com/tylerbutler/beryl/issues/400) track the remaining
work.

## Module map

Core modules are in `packages/beryl/src/beryl/`. Transports are in
`packages/beryl_mist/` and `packages/beryl_ewe/`.

| Module | Responsibility | Page |
|---|---|---|
| `beryl` | Public entry point: `config/1`, `supervised/3`, `broadcast/4`, `broadcast_from/5`, `stop/1` | — |
| `beryl/channel` | Recommended channel layer: supervised startup, handler validation, typed per-topic state, join and close callbacks, senders, and ordered actions | [Channels](/guides/channels/) |
| `beryl/socket` | App-facing dispatch types: `Input`, `Next`, `Effect`, `JoinReference` and `ReplyReference`, `ConnectInfo` and `ConnectSeed`, and the typed `Sender` and `notify` | [Socket processes & restarts](/architecture/runtime) |
| `beryl/runtime` | Router, socket actors, and topic workers: subscriber index, per-socket models, per-topic channel processes, event delivery, effects, and heartbeats | [Socket processes & restarts](/architecture/runtime) |
| `beryl/pubsub` | Publish and subscribe across nodes through Erlang `pg` | [Broadcasts across nodes](/architecture/pubsub-and-distribution) |
| `beryl/presence` | OTP actor around an add-wins OR-set CRDT: track and untrack, replication, and scoped `on_diff` callbacks | [Presence](/architecture/presence) |
| `beryl/presence/wire` | Phoenix-compatible JSON for presence diffs (`joins` and `leaves` maps) | [Presence](/architecture/presence) |
| `beryl/wire` | Message encoding, including `phoenix_codec()` for `[join_ref, ref, topic, event, payload]` frames | [WebSocket frames & transports](/architecture/wire-and-transport) |
| `beryl/wire/codec` | `Codec` construction and functions such as `decode_text`, `decode_binary`, and `encode_*` | [WebSocket frames & transports](/architecture/wire-and-transport) |
| `beryl/transport` | Public interface for WebSocket transport packages | [WebSocket frames & transports](/architecture/wire-and-transport) |
| `beryl_mist` / `beryl_ewe` | WebSocket adapters: assign socket IDs, register send functions, decode frames, and route messages | [WebSocket frames & transports](/architecture/wire-and-transport) |
| `beryl/group` | Named collections of topics, managed by an OTP actor, with grouped broadcast | — |
| `beryl/topic` | Topic patterns: exact strings, `"ns:*"` prefix wildcards, and segment wildcards such as `"document:*:ops"` | — |
| `beryl/error` | Opaque `StartFailure` type that keeps OTP's `actor.StartError` out of public APIs | — |
| `beryl/rate_limit` | Internal token-bucket rate limiter, keyed per socket, per socket and topic, or per topic pattern | — |
| `beryl/log` | Internal named loggers with local thresholds over `palabres`; your application owns OTP Logger setup | — |
| `beryl/internal` | Internal shared utilities: logging config and crash rescue | — |
