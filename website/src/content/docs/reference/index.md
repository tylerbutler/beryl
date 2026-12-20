---
title: Reference
description: Find beryl modules, message-sending APIs, Phoenix frame formats, and compatible clients.
---

:::note[Stability]
beryl is pre-1.0. Minor releases can change the API. Review the
[stability policy](#versioning-before-10) before you adopt it.
:::

Browse the [API reference](/reference/api/) by module, or start with the two core APIs:

**[beryl](/reference/api/beryl/)** ·
**[beryl/channel](/reference/api/beryl-channel/)**

Use this page to find a module, choose how to send a message, inspect Phoenix
frames, or select a compatible client.

---

## Module map

| Module | What it does | When to use it |
|---|---|---|
| `beryl` | Start and stop raw-dispatch socket systems, configure them, and broadcast events | Building or stopping a beryl socket system |
| `beryl/channel` | Validate handlers, start them under a supervisor, and define typed callbacks, senders, and actions | Recommended programming model for apps with several topic features |
| `beryl/socket` | `Input`, `Next`, `Effect`, `ConnectInfo`, and `Sender` types | Writing your app's `init` and `update` functions |
| `beryl/topic` | Topic parsing, wildcard matching, segment extraction | Dynamic routing, multi-tenant patterns |
| `beryl/pubsub` | Distributed PubSub backed by Erlang `pg`, with typed subscribers and topic joins/leaves | Broadcasts across nodes and custom background subscribers |
| `beryl/presence` | OTP actor wrapping the presence CRDT, plus opaque `Diff` accessors | Tracking who is online |
| `beryl/presence/wire` | Phoenix-compatible presence state and diff encoders | Sending presence payloads to Phoenix clients |
| `beryl/group` | Named sets of topics for bulk broadcast | Rooms with multiple sub-topics |
| `beryl/overload` | Admission errors, call errors, queue limits, and occupancy | Handling send results and reading queue snapshots |
| `beryl/error` | Shared opaque error helpers | Handling beryl-owned startup errors |
| `beryl/snapshot` | Local runtime snapshots | Reporting connected sockets, memberships, and active topics |
| `beryl/wire` | Phoenix-compatible codec and Dynamic→JSON helpers | Phoenix clients, payload relays, protocol debugging |
| `beryl/wire/codec` | Pluggable codec contract for text and binary frames | Custom wire formats |
| `beryl/transport` | Public interface for socket setup, incoming messages, and rate limiting | Writing a custom transport package |
| `beryl/transport/origin` | Origin and Phoenix version checks | Validating WebSocket upgrades |
| `beryl/transport/server` | Shared connection and frame handling for any WebSocket server | Implementing a WebSocket transport |
| `beryl_ewe` | Ewe WebSocket transport integration (separate `beryl_ewe` package) | Wiring beryl to an Ewe HTTP server |
| `beryl_mist` | Mist WebSocket upgrade and request handler integration (separate `beryl_mist` package) | Wiring beryl to a Mist HTTP server |
| `beryl_wisp` | Experimental HTTP/1.1 WebSocket adapter for Wisp | Using Wisp middleware with Ewe or Mist |
| `beryl_protocol` | Pure channel protocol transitions for Erlang and JavaScript (separate `beryl_protocol` package) | [Hosting the channel protocol yourself](/guides/portable-host/) |
| `beryl_heirloom` | Typed ETS tables, heirs, and ownership transfers (installed with beryl) | Keeping an ETS table when its owner process exits |

---

## Choose how to send a message

| Goal | API | Notes |
|---|---|---|
| Accept a join | `socket.AcceptJoin(reference, reply)` from `socket.Join` | Sends the join `phx_reply` and subscribes the socket to the topic |
| Reject a join | `socket.RejectJoin(reference, reason)` from `socket.Join` | Fails the join immediately; unanswered joins are rejected automatically too |
| Reply to an incoming message | `socket.ReplyOk(reference, payload)` or `socket.ReplyError(reference, payload)` from `socket.Message(..., Some(reference))` | Sends `phx_reply`; replies use the message's reference, not its event name |
| Decline to reply to a message | `socket.DiscardReply(reference)`, or `socket.discard_reply(reference)` for the optional reference in `socket.Message` | Sends no `phx_reply`, so the client's push times out; releases the reference |
| Push to the current socket only | `socket.Push(topic, event, payload)` | Server-originated push on a topic this socket already joined |
| Send nothing | `socket.Next(model, [])` | Continue without outgoing frames or side effects; for a message with a reference, discard the reply instead |
| Broadcast to all sockets on a topic | `socket.Broadcast(topic, event, payload)` inside `update`, or `beryl.broadcast(sockets, topic, event, payload)` outside it | All subscribers, including the sender |
| Broadcast, excluding sender | `socket.BroadcastFrom(topic, event, payload)` inside `update`, or `beryl.broadcast_from(sockets, socket_id, topic, event, payload)` outside it | Excludes one socket ID; preserved across PubSub nodes |
| Send a typed server-side message to one socket | `socket.notify(sender, message)` | Store `ConnectInfo.self` from `init`; delivered later as `socket.Info(message)` |
| Send a typed server-side message to one joined channel | `channel.notify(sender, message)` | Store `JoinContext.self` from `join`; delivered to `on_info` for that join |
| Broadcast presence diff | `beryl.broadcast_presence_diff(sockets, topic, diff)` | `presence_diff` in Phoenix format; `Cluster` diffs reach every node, `LocalNode` diffs stay on the node that observed them |

The functions you call from outside `update` (`beryl.broadcast`,
`beryl.broadcast_from`, `beryl.broadcast_presence_diff`, `socket.notify`, and
`channel.notify`) return `Result(Nil, overload.AdmissionError)`. `Ok(Nil)`
means that beryl admitted the message, not that a client received it. See
[Handle send results](/guides/overload/#handle-send-results).

The channel layer provides topic-scoped versions through ordered
`channel.Action(Active)` lists. These actions include `push`, `broadcast`,
`broadcast_from`, `reply_ok`, `reply_error`, `discard_reply`, and the presence
actions. They use the same core effects.

---

## Phoenix frame format

With `wire.phoenix_codec()`, beryl uses the Phoenix Channels JSON array format.
Each frame has five elements:

```
[join_ref, ref, topic, event, payload]
```

| Field | Type | Description |
|---|---|---|
| `join_ref` | string or `null` | Reference from the original `phx_join` frame; `null` for server-initiated pushes |
| `ref` | string or `null` | Per-message reference echoed in the reply; `null` for pushes |
| `topic` | string | The channel topic, e.g. `"room:lobby"` |
| `event` | string | Event name |
| `payload` | any JSON value | Event data; Phoenix clients send an object |

### System events

| Event | Direction | Meaning |
|---|---|---|
| `phx_join` | client → server | Request to join a topic |
| `phx_leave` | client → server | Unsubscribe from a topic |
| `phx_reply` | server → client | Reply to a client message, including a join |
| `phx_error` | server → client | The channel crashed or closed abnormally; the client rejoins |
| `phx_close` | server → client | Channel closed by server |
| `heartbeat` | client → server | Keep-alive ping (topic `"phoenix"`) |

### Reply frame (`phx_reply`)

The server sends this frame in response to a client message. `socket.ReplyOk`
and `socket.ReplyError` use `phx_reply` with the original ref.

```json
[join_ref, original_ref, "topic:name", "phx_reply", {"status": "ok", "response": <your_payload>}]
```

A join reply uses the `join_ref` as both `join_ref` and `ref`:

```json
["1", "1", "room:lobby", "phx_reply", {"status": "ok", "response": {}}]
```

A rejected join gets a `phx_reply` with `"status": "error"` and the rejection
reason as `response`.

### Heartbeat frames

The client sends heartbeats on the `"phoenix"` topic; beryl replies immediately:

```json
// client →
[null, "ref", "phoenix", "heartbeat", {}]

// server →
[null, "ref", "phoenix", "phx_reply", {"status": "ok", "response": {}}]
```

### Presence diff (`presence_diff`)

beryl sends presence changes as a `presence_diff` event in the Phoenix presence
diff format. The `joins` and `leaves` objects use the presence key, usually the
user ID. Each value has a `metas` array, and beryl adds a `phx_ref` to each
object meta:

```json
{
  "joins": {
    "user:42": { "metas": [{ "phx_ref": "abc123", "online_at": 1234567890 }] }
  },
  "leaves": {
    "user:99": { "metas": [{ "phx_ref": "xyz789" }] }
  }
}
```

`channel.with_presence` sends the initial roster as a `presence_state` event.
Its payload has the same structure as one side of a diff.

---

## Client compatibility

With `wire.phoenix_codec()`, beryl uses the standard Phoenix wire format:

| Client | Notes |
|---|---|
| [`phoenix.js`](https://hexdocs.pm/phoenix/js/) | Official JS client; the examples and their browser tests use it |
| Other Phoenix clients | Not tested with beryl |
| Plain WebSocket | Use the JSON array format directly; no reconnect logic |

You must set the WebSocket upgrade path. Pass the path to
`beryl/transport/server.default_config(path)`. The Phoenix JS client adds
`/websocket` to the socket endpoint. If the client uses `"/socket"`, mount the
handler at `"/socket/websocket"`. See the
[WebSocket transport guide](/guides/websocket/).

---

## Versioning before 1.0

beryl follows [Semantic Versioning](https://semver.org/) but is **not yet 1.0**,
and it is not ready for production. Until the 1.0 release:

- **Minor version bumps** (`0.x → 0.x+1`) may include breaking changes to the public API.
- **Patch version bumps** (`0.x.y → 0.x.y+1`) fix bugs without intentional breakage.
- The public API is the exports of the modules in the
  [module map](#module-map).
- The other modules in the `beryl` package, such as `beryl/runtime`, are
  internal. Gleam hides them from downstream packages. Transports integrate
  through the public `beryl/transport` SPI.

Check [GitHub releases](https://github.com/tylerbutler/beryl/releases) before upgrading to a new minor version.
