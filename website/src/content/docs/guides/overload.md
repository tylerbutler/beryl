---
title: Handle overload
description: Configure local work limits, tune outbound budgets, and handle rejected sends and presence mutations.
---

beryl reserves capacity before admitting local work across its runtime,
presence, and transport boundaries, rejecting new items once a queue is full.
Moving accepted work from a queue into a callback or a suspended effect list
keeps its reservation active until processing finishes.

## Default limits

| Boundary | Outstanding items | Accounted bytes |
|---|---:|---:|
| Router | 4096 | 32 MiB |
| Each socket | 1024 | 8 MiB |
| Each topic worker | 256 | 8 MiB |
| Each presence actor | 4096 | 32 MiB |
| Each callback result | 256 effects | 8 MiB |
| Connection limiter | 256 | 8 MiB |
| Outbound transport (per connection) | 256 frames | 1 MiB |

A socket's budget covers inbound items, pending worker reports, active effect
lists, and unanswered reply references. Because reply references never expire
and callback completion does not release an unanswered reference, call
`channel.discard_reply` or `socket.DiscardReply` whenever you skip a reply;
replying, discarding, closing the topic, or closing the socket releases that
capacity. Once the socket budget fills, the runtime rejects new work and closes
client input it cannot retain safely.

Each topic worker holds at most one normal report waiting on its socket, and
its input stays charged until the socket applies or cancels that report and its
continuation. Join and termination results also draw from socket capacity, and
the runtime validates an entire callback result before applying its first
effect (though your callback allocates the list before beryl can reject it).

Every socket owner using runtime presence also reserves one dedicated cleanup
item alongside its mutation work, ensuring socket close or owner exit can clean
up presence entries even when the presence queue is full. That idle cleanup
reservation remains charged until the session ends and uses the owner's process
identity so an old socket can never disturb a replacement's reservation.

The supervisor admits one stop request at a time so repeated disconnects never
pile up duplicate control work, and a timeout or caller exit cleans up any
uncommitted connection initializer. The connection limiter tracks its own
pending-work budget where an acquire reserves two items (request plus
completion or cancellation) and a bind reserves one, keeping reserved cleanup
available under saturation.

## Configure limits

Validate positive item and byte limits with `overload.limits` (zero is rejected
rather than meaning unlimited):

```gleam
import beryl
import beryl/overload
import beryl/wire

let assert Ok(router_limit) =
  overload.limits(items: 4096, bytes: 32 * 1024 * 1024)
let assert Ok(socket_limit) =
  overload.limits(items: 1024, bytes: 8 * 1024 * 1024)
let assert Ok(worker_limit) =
  overload.limits(items: 256, bytes: 8 * 1024 * 1024)

let config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_router_queue_limits(router_limit)
  |> beryl.with_socket_queue_limits(socket_limit)
  |> beryl.with_worker_queue_limits(worker_limit)
  |> beryl.with_effect_limits(worker_limit)
  |> beryl.with_connection_queue_limits(worker_limit)
```

Use `presence.with_queue_limits(config, limit)` to tune a presence actor. Treat
all defaults as safety ceilings rather than measured throughput targets, and
leave concurrent headroom for input, results, reply references, and cleanup.

Connection queue limits apply only when a connection ceiling or per-IP
connection rate is enabled, and require at least two items to admit an acquire.
Full, oversized, or timed-out acquires fail before publication:
`transport.acquire_connection_slot` returns `Error(Nil)` and Ewe and Mist reply
with HTTP 429, while a failed bind cancels its permit and closes the
connection. See
[Connection limiter accounting](/architecture/runtime/#connection-limiter-accounting)
for limiter timeout and holder-sweep internals.

## Outbound transport budget

Each WebSocket connection enforces a separate outbound budget before a frame
enters the connection mailbox (defaulting to 256 frames and 1 MiB). Tune both
caps on the transport configuration:

```gleam
import beryl/transport/server

let assert Ok(websocket_config) =
  server.default_config("/socket/websocket")
  |> server.with_outbound_limits(max_frames: 256, max_bytes: 1_048_576)
```

For both text and binary codec output, beryl charges the referenced BEAM binary
backing size rather than only the logical slice length, so a 128-byte slice of
an 8 MiB binary consumes 8 MiB of the budget, and each frame is charged
independently without copying even if frames share a backing binary.

An `Ok` return from the runtime send callback confirms only that the frame was
enqueued, not that the transport wrote it or that the peer received it.
Releasing a runtime work reservation does not release the transport
reservation; successful writes release their own frame and byte charges, while
write errors and connection close release all remaining reservations. If a slow
client exceeds either cap, beryl closes the connection so the client can
reconnect and resynchronize rather than receiving a stream with silently
dropped frames.

Set the byte budget above the largest legitimate encoded frame's referenced
binary size (or copy small slices in custom codecs to avoid pinning large
backing binaries), and size the frame budget for brief write stalls rather than
extended client outages. Process heaps, WebSocket framing overhead, and kernel
socket buffers remain outside this budget.

## Handle send results

`socket.notify`, `channel.notify`, `beryl.broadcast`, `beryl.broadcast_from`,
and `beryl.broadcast_presence_diff` all return
`Result(Nil, overload.AdmissionError)`. Returning `Ok(Nil)` confirms local
admission only, not callback completion, delivery to every subscriber, a
transport write, or peer receipt.

| Error | Meaning |
|---|---|
| `Overloaded(boundary)` | Outstanding work already uses the available capacity. |
| `ItemTooLarge(boundary)` | This item or callback result exceeds the boundary's limit. |
| `Closed` | This owner has stopped accepting work. |
| `Unavailable` | The owner or its queue no longer exists. |

Handle rejection explicitly at the call site without building an unlimited
retry queue:

```gleam
import beryl
import beryl/overload
import gleam/io
import gleam/json

case beryl.broadcast(sockets, "room:lobby", "refresh", json.null()) {
  Ok(Nil) -> Nil
  Error(error) ->
    io.println_error("Refresh rejected: " <> overload.describe(error))
}
```

A rejected server notification never closes a healthy target, and a stale
sender cannot deliver to a replacement socket or join. A `Sockets` handle
automatically resolves a restarted router once startup finishes, returning an
error only during the restart window.

After router admission, a broadcast can succeed for healthy recipients while
failing for saturated ones: the router closes saturated destination sockets and
continues fanning out to the rest. A socket-originated broadcast reserves
router capacity before sending its own copy. For multi-topic fan-out,
`group.broadcast` reports partial rejection as `BroadcastRejected` with the
admitted, rejected, and remaining topics so you can retry only the unfinished
portion; see
[Send an event to every topic in a group](/guides/groups/#send-an-event-to-every-topic-in-a-group).

## Client and callback overload

Ewe and Mist close the connection whenever the shared frame pipeline cannot
admit a text or binary frame. Rejecting worker input or a callback result
closes only the affected topic with `phx_error`, whereas rejecting socket
input, a worker report, a reply reference, or an index update closes the whole
socket. An oversized join result is rejected cleanly without sending join
success or applying a prefix of its actions.

Previously accepted reports keep their order ahead of terminal frames whenever
teardown can finish within shutdown deadlines. A blocked worker never stalls
another topic's worker, though a socket-wide presence wait or ordered close can
still pause that socket's other topics.

## Presence calls and timeouts

Presence mutations wait up to 5 seconds for the actor by default (override with
`presence.with_call_timeout`). `presence.track` returns
`Result(String, presence.PresenceTrackError)` (`TrackRequestFailed(call_error)`
or `TrackInvalidCrdtState` on a CRDT clock-lookup failure); `untrack` and
`untrack_all` return `Result(Nil, overload.CallError)`; and `update` returns
the replacement ref or `UnknownReference(ref)`, `RequestFailed(call_error)`, or
`UpdateInvalidCrdtState`. Clock-lookup failures leave the entry and read model
unchanged.

- `AdmissionRejected(error)` means the mutation never entered the queue (an
  already-stopped actor returns `AdmissionRejected(Unavailable)`).
- `RequestTimedOut` cancels work that is still queued, but already-running work
  stays charged and may still complete; reply aliases discard late answers once
  the caller stops waiting.
- `OwnerUnavailable` means the presence actor exited while handling the call.

Reads query the ETS snapshot directly without waiting on the mutation queue.
When a runtime presence mutation fails, beryl closes the affected scope without
running subsequent effects while keeping reserved session cleanup available.

## Memory boundaries

Accounted bytes inspect visible term structure (lists, tuples, maps, and binary
backing allocations), so a small sub-binary costs as much as its underlying
backing binary. Because this is not a BEAM heap or RSS measurement, closures,
sealed channel messages, and arbitrary application models have no retained-heap
byte guarantee.

Admission limits cover beryl's supported local APIs and do not cap raw
PID/`Subject` sends, generic PubSub delivery before receipt, remote presence
sync, inbound transport buffering before frame assembly, application-owned
bridge queues, OTP supervisor RPC mailboxes, or retained presence and group
state. Keep work inside callbacks, logging, and telemetry handlers short, and
avoid inferring a limit on an externally suspended socket factory from the
router's budget.

Per-owner runtime and outbound limits also depend on finite connection and
topic ceilings before they support a node-wide memory estimate; see
[Evaluate deployment hardening](/guides/production-hardening/). To inspect live
queue occupancy and `[beryl, queue, occupancy]` telemetry, see
[Observe queue capacity](/guides/observability/#observe-queue-capacity).
