---
title: Choose an API
description: Compare beryl's channel handlers, raw dispatch API, and portable protocol core.
---

beryl runs one BEAM socket runtime and gives you two ways to program it.

- **The channel layer (`beryl/channel`)**: Register one handler for each topic
  pattern. Each joined topic runs in its own worker process with private state
  and its own server-side message type, while the layer routes every event to
  the handler that owns the topic. **Use this API by default.**
- **Raw dispatch (`beryl` and `beryl/socket`)**: Define one `init` and `update`
  pair for each connected socket. Your `update` function pattern-matches every
  `socket.Input` inside the socket actor and returns an ordered list of
  `socket.Effect` values.

Both APIs share the same socket processes, wire codecs, presence system,
PubSub fan-out, connection limits, and rate limits, and they look identical to
clients on the wire. The choice comes down to routing, per-topic isolation,
and whether your app needs raw binary frames or cross-topic ordering.

## Choose by app structure

| If your app | Use |
|---|---|
| serves several topic namespaces on one socket | [Channel handlers](/guides/channels/) |
| follows a Phoenix Channels design | [Channel handlers](/guides/channels/) |
| needs isolated per-topic workers, callbacks, and state | [Channel handlers](/guides/channels/) |
| combines channel handlers from separate modules or packages | [Channel handlers](/guides/channels/) |
| serves one topic family with a single socket-wide model | [Raw dispatch](/guides/dispatch/) |
| needs strict wire ordering across multiple topics in one turn | [Raw dispatch](/guides/dispatch/) |
| handles undecoded raw binary frames (`socket.Binary`) | [Raw dispatch](/guides/dispatch/) |

## Compare the APIs

|  | Channel layer | Raw dispatch |
|---|---|---|
| Modules | `beryl/channel` | `beryl` and `beryl/socket` |
| Entry point | `channel.supervised(config, handlers:)` | `beryl.supervised(config, init:, update:)` |
| Routing | Handler table; the first matching pattern wins | Your `update`, pattern matching on topics |
| Concurrency and isolation | One supervised worker process per joined topic; sibling topics run concurrently | All topics on a socket run sequentially in the socket actor |
| Per-topic state | One private value per joined topic, pruned on close | Your own socket model; prune topic entries in `socket.Closed` |
| Server-side messages | One typed `info` type per channel (`on_info`) | One typed `msg` type per socket (`socket.Info`) |
| Client commands and presence | Built-in `on_decoded_message` and `on_presence` callbacks | Decode messages and read presence inside `update` |
| Side effects | Ordered `Action(Active)` and `Action(Closing)` lists scoped to the channel's topic (reply and discard actions follow the supplied `ReplyReference`) | Ordered `socket.Effect` lists targeting any topic |
| Raw binary frames | Not supported (decoded Phoenix V2 binary pushes arrive as `Message` events) | Supported via `socket.Binary(topic, data)` for codecs without a binary decoder |
| Cleanup | `on_terminate` runs when a live worker handles the close | `socket.Closed(topic, reason)` in `update` |
| Cross-topic publishing | External `beryl.Sockets` calls (such as `beryl.broadcast`) | Any topic in the returned `socket.Effect` list |
| Growth across topic families | Each new topic family adds one handler to the list | Each new topic family adds state, message variants, and router branches |

## Use channel handlers for separate topic features

Adding a topic family to raw dispatch means extending the socket model,
expanding the message union, and updating every routing branch. With
`beryl/channel`, you add one handler to the list instead. Each channel keeps
its own private state and server-side message type, so unrelated features never
need a shared `Model` or `Message`.

Running each joined topic in its own worker also isolates faults and slow work.
If one topic's callback takes longer than expected or crashes, sibling topics
on the same socket keep running, and action lists preserve wire order within
each topic.

## Use raw dispatch for socket-wide control

Raw dispatch gives one `update` function full visibility over every event on a
socket. Because all topics on that socket run in the same actor, a single turn
can update shared state and broadcast to two topics in one guaranteed wire
order. Channel actions target only their own topic, so cross-topic broadcasts
go through the `beryl.Sockets` handle instead.

Raw dispatch is also the path for codecs without a binary decoder that deliver
raw `socket.Binary` frames, since `beryl/channel` does not expose a raw binary
callback. If your app has one topic family and no need for a handler table,
raw dispatch keeps every routing rule in plain Gleam pattern matches.

## Use one API per socket endpoint

Pick one API for each `beryl.Sockets` endpoint. `channel.supervised` and
`beryl.supervised` select different dispatch modes on the runtime: the channel
layer spawns per-topic workers rather than driving a socket-wide `update`, so
you cannot mix channel handlers inside a hand-written `update` on the same
endpoint. Separate endpoints in the same application can use different APIs
and still share presence, PubSub, and group actors.

Switching from one API to the other later requires rewriting your server
handlers, not your clients. Both APIs speak the same wire format, join rules,
and presence payloads.

## Running outside the BEAM

Both APIs above target Erlang/OTP through the `beryl` package. If you are
hosting Phoenix-compatible channels in JavaScript, a Cloudflare Durable Object,
or another runtime where your host owns I/O and timers, use the pure
`beryl_protocol` state machine instead. See
[Portable channel hosts](/guides/portable-host/) for the host contract and
recovery rules.

## Next steps

- [Channel handlers](/guides/channels/): build handlers with private state, `on_decoded_message`, and `on_presence`
- [Raw dispatch](/guides/dispatch/): route socket events and raw binary frames in one `update` function
- [Build a live poll](/tutorial/): learn channel handlers, presence, and supervision through one runnable app
- [Coming from Phoenix](/guides/coming-from-phoenix/): map Phoenix Channels onto both APIs
- [Coming from Elm and Lustre](/guides/coming-from-elm-and-lustre/): map `Model`, `Msg`, `update`, and `Effect` onto both APIs
