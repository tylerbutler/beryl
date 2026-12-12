---
title: Evaluate deployment hardening
description: Configure traffic limits, authentication, and Erlang distribution security.
---

beryl disables rate and connection limits by default because every deployment
needs different thresholds, and logs a startup warning whenever all traffic
controls are off. While those defaults are convenient during development, a
hostile or faulty client can quickly degrade an unprotected server. This guide
covers defensive controls and testable starting points rather than
production-validated capacity settings.

:::caution[Validate these settings]
beryl is a new project, so the numbers on this page are illustrative starting
points rather than production-proven defaults. Measure your workload, test
failure and recovery paths, and tune limits for your own infrastructure.
:::

## Controls enabled by default

Even without custom limits, beryl enforces:

- **Local work admission**: finite router, socket, worker, and presence budgets
  plus callback-result caps; see [Handle overload](/guides/overload/).
- **Outbound queue budget**: each connection may reserve at most 256 frames and
  1 MiB while writes are pending, closing slow connections instead of dropping
  frames; see [Outbound transport budget](/guides/overload/#outbound-transport-budget).
- **Post-receipt frame size**: once the transport has assembled a complete
  inbound WebSocket frame, beryl closes the connection if it exceeds 1 MiB
  (`with_max_inbound_frame_bytes` to adjust).
- **Topic and event lengths**: topics over 256 bytes and event names over 64
  bytes are rejected before reaching your app (`with_max_topic_length`,
  `with_max_event_length`).
- **Joined-topic cap**: each socket may join at most 1000 topics
  (`with_max_joined_topics_per_socket`).
- **Protocol checks**: reserved `phx_*` events, reserved `beryl:*` topics, and
  messages with a stale `join_ref` are dropped.
- **Heartbeat eviction**: sockets that stop sending heartbeats are evicted and
  their connections closed (60 s window by default, `with_heartbeat`).
- **Compression declined**: Mist and Ewe decline `permessage-deflate` offers
  unless you add `server.with_compression` to the transport configuration.
  Clients can complete the handshake without compression.

## Limit frame size at an edge proxy

beryl checks size after the transport assembles and, if enabled, decompresses
the message. This check caps decoding and routing work, not transport memory.
Mist has no pre-buffer size cap: even without compression, a large payload
sent slowly or accumulated fragments can exhaust node memory before beryl
receives the message.

Rate limits cannot stop this because `with_frame_rate` and `with_message_rate`
run only after frame assembly, and per-IP connection limits do not cap memory
inside an already-accepted connection. Place an edge proxy or load balancer
(such as nginx, HAProxy, Envoy, or a cloud load balancer) in front of beryl and
configure both:

- A maximum WebSocket frame or message size at or below
  `with_max_inbound_frame_bytes`.
- A matching request or body size limit for the HTTP upgrade request.

That way the proxy rejects oversized payloads before the BEAM node buffers
them, leaving beryl's check as a second safeguard on message processing cost.

### Accept compression risk only when needed

Keep the default compression policy unless your application needs compression.
To allow negotiation when a client offers `permessage-deflate`, use:

```gleam
let websocket_config =
  server.default_config("/socket/websocket")
  |> server.with_compression
```

:::caution[Opt-in accepts inflation risk]
Mist 6.0.3 / gramps 6.0.1 inflate payloads without an output cap. A client can
force large allocations before beryl's post-assembly inbound size check runs.
That check limits decoding and routing work, not decompressed transport memory.

Ewe 9.0.0 / websocks 4.0.1 have dependency-level defaults of 16 MiB per frame
and 64 MiB per message, with limited inflation. These limits are separate from
beryl's configured inbound limit and are not a total-memory guarantee.
:::

Check whether your proxy enforces limits on decompressed messages as well as
wire bytes. A wire-byte cap alone does not bound inflation. Keep limits for
uncompressed streamed and fragmented messages even when compression is off.
See [WebSocket compression](/guides/websocket/#websocket-compression) for
adapter behavior and the Ewe compatibility constraint.

## Choose initial limits

```gleam
import beryl
import beryl/wire

let config =
  beryl.config(wire.phoenix_codec())
  // Drop over-rate complete frames before decoding them.
  |> beryl.with_frame_rate(per_second: 150, burst: 300)
  // Example only. Measure your busiest legitimate client and tune this value.
  |> beryl.with_message_rate(per_second: 100, burst: 200)
  // Example only. Tune this for your reconnect and rejoin behavior.
  |> beryl.with_join_rate(per_second: 10, burst: 20)
  // Cap connection attempts per client IP across disconnects and router restarts.
  |> beryl.with_connection_rate_per_ip(per_second: 5, burst: 10)
  // Concurrent connections per client IP; size for shared-NAT worst cases.
  |> beryl.with_max_connections_per_ip(max_connections: 100)
  // Per-system ceiling on this node across all IPs.
  |> beryl.with_max_connections(max_connections: 10_000)
```

| Builder | Applies to | Enforced at |
|---|---|---|
| `with_frame_rate` | Each connection, every complete frame | Transport, before decode |
| `with_message_rate` | Each socket, decoded non-join traffic | Runtime |
| `with_join_rate` | Each socket, joins | Runtime |
| `with_channel_rate` | Each socket and topic | Runtime |
| `with_topic_rate` | Topics matching a pattern; the first match overrides `with_channel_rate` | Runtime |
| `with_connection_rate_per_ip` | Connection attempts from each client IP | Transport, before upgrade |
| `with_max_connections_per_ip` | Concurrent connections from each client IP | Transport, before upgrade |
| `with_max_connections` | Concurrent connections to this system on this node | Transport, before upgrade |

Over-rate frames and messages are dropped without an error, over-rate joins
receive an error reply with `reason: "rate_limited"`, and connection limits
reject the upgrade with `429 Too Many Requests`.

`with_frame_rate` and `with_message_rate` are independent: joins consume frame
and join quota (not message quota), while leaves and heartbeats consume frame
and message quota. Configure both limits with extra frame headroom for protocol
traffic and malformed frames, and size every rate and burst allowance for
legitimate client traffic **plus heartbeats**. If a rate limiter drops a
heartbeat, the runtime does not refresh the deadline and continued traffic will
eventually evict an otherwise healthy client.

For tuning per-connection pending write frames and bytes
(`server.with_outbound_limits`), see
[Outbound transport budget](/guides/overload/#outbound-transport-budget).

Optionally, `with_channel_rate` adds a per-socket-per-topic limit on top of the
per-socket message rate so one busy topic cannot starve the others, and
`with_topic_rate` overrides it for specific patterns such as high-frequency
cursors:

```gleam
let channel_limited_config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_channel_rate(per_second: 50, burst: 100)
  |> beryl.with_topic_rate(pattern: "cursor:*", per_second: 200, burst: 400)
```

A non-positive `per_second` makes matching topics unlimited (even when a
channel rate is active) without allocating a per-topic bucket.

### Combine per-IP rate and connection limits

`with_connection_rate_per_ip` slows how rapidly a single peer can open
connections, limiting how often reconnects can refresh per-connection frame and
message bursts. Per-IP buckets survive disconnects, router restarts, and
limiter-worker restarts until their allowance refills or the limiter supervisor
restarts cleanly; see
[Restart behavior](/architecture/runtime/#restart-behavior)
for the checkpoint heir details.

`with_max_connections_per_ip` caps a single peer's concurrent connections,
while `with_max_connections` caps concurrent connections across all IP
addresses for one beryl system on one BEAM node. A handshake must satisfy every
configured rate and concurrency limit; otherwise the transport rejects it with
`429` **before** allocating any long-lived socket or runtime state, and
reclaims capacity on normal close, transport failure, heartbeat eviction,
crash, or setup failure.

Per-IP limits alone cannot stop a distributed botnet or a client rotating IPv6
addresses across many source IPs, so pair them with `with_max_connections` to
protect total node capacity. Because each `Sockets` system owns an independent
limiter, a cluster of N nodes running one system per node has an effective
ceiling near `max_connections × N` (if a single node hosts multiple systems,
size their combined caps together). Use your load balancer's global controls
when you need a single cluster-wide ceiling.

### Limits behind proxies and shared IP addresses

Both per-IP controls default to the **TCP peer address** because Ewe and Mist
ignore forgeable forwarded headers such as `X-Forwarded-For` and `Forwarded`.

- Behind a reverse proxy or load balancer, every connection appears to originate
  from the proxy's IP, which would throttle all users under one bucket unless
  you enforce per-client limits at the proxy or install a trusted-proxy
  extractor.
- Users behind carrier-grade NAT or a corporate gateway share one IP, so size
  `with_max_connections_per_ip` for your worst legitimate shared-IP case or
  leave it off and rely on rate limits.

To extract the real client address from a trusted proxy, attach an extractor to
the transport configuration:

```gleam
import beryl/transport/server

let websocket_config =
  server.default_config("/socket/websocket")
  |> server.with_client_ip_extractor(my_trusted_proxy_extractor)
```

`my_trusted_proxy_extractor` has the type
`fn(Request(body), Result(String, Nil)) -> Result(String, server.ClientIpError)`,
receiving the real TCP peer lookup result as its second argument and running
once after origin and version checks, before admission and authentication:

- Verify the immediate peer against your trusted-proxy list before reading any
  forwarded header; for an untrusted peer, ignore forwarded headers and return
  the peer address or reject the request.
- Walk the forwarded chain from the nearest hop through trusted proxies to the
  first untrusted hop rather than blindly taking the first value.
- Reject malformed, duplicate, or ambiguous headers according to your proxy's
  exact format (including IPv6 notation and ports).

Return `Ok(ip)` with a canonical numeric IP address,
`Error(server.ClientIpUnavailable)` when no trustworthy address is available,
or `Error(server.ClientIpExtractionFailed)` when parsing fails (empty strings
and `"unknown"` also count as extraction failures). Return a `Result` instead
of raising an exception; beryl does not parse proxy headers or validate
arbitrary strings for you.

The extracted address keys concurrent connections and per-IP connection rate
buckets without affecting frame, message, join, or channel limits. Whenever
either per-IP control is enabled, an unavailable or failed extraction rejects
the upgrade with **403** before authentication, capacity reservation, or rate
consumption (emitting `client_ip_unavailable` or `client_ip_extraction_failed`
telemetry) with no fallback to the proxy IP or an `"unknown"` bucket. When
neither per-IP control is enabled, address lookup failures do not block
upgrades (including non-TCP peers such as Ewe Unix sockets) while total
connection ceilings still apply.

### Reconnects reset per-connection limits

Transports store frame-rate buckets per connection and socket actors store
message and join buckets, so reconnecting grants a fresh per-connection
allowance. These limits cap damage from a single live connection rather than
tracking quotas across reconnects. Pair them with
`with_connection_rate_per_ip` to throttle reconnect loops, and rely on load
balancer or WAF controls for limits that must survive full beryl restarts or
source-IP rotation.

## Check origins and authenticate

- **Origin policy:** `server.default_config` enforces same-authority matching
  by default; set `server.with_allowed_origins` whenever you authenticate
  browser sessions with cookies. See
  [Block cross-site WebSocket hijacking (CSWSH)](/guides/authentication/#block-cross-site-websocket-hijacking-cswsh).
- **Pre-upgrade authentication:** validate tokens or sessions once in
  `server.with_on_connect` so unauthenticated clients receive HTTP 403 before
  upgrade, then check per-topic authorization inside `join`. See
  [Authenticate connections and joins](/guides/authentication/).

<a id="erlang-cluster-security-boundary"></a>

## Trust between cluster nodes

beryl PubSub and presence replication rely on Erlang distribution, where every
connected BEAM peer is fully trusted and can execute arbitrary code across the
cluster; WebSocket controls and channel authorization do not protect against a
compromised cluster peer.

| Source | Trust level | Protected by |
|---|---|---|
| WebSocket clients | Untrusted | `with_on_connect` authentication, join authorization, and the client controls on this page |
| Erlang distribution peers | Fully trusted | Your deployment; beryl has no setting for it |

Keeping untrusted nodes off the Erlang cluster is your deployment's
responsibility; see
[SECURITY.md](https://github.com/tylerbutler/beryl/blob/main/SECURITY.md#trust-boundary)
for the threat model.

## Runtime capacity

- Each beryl system uses one router actor, one socket actor per connection, and
  (with `beryl/channel`) one worker per joined topic, always running under a
  supervisor capped at 3 restarts in 5 seconds; see
  [Supervise beryl](/guides/supervision/). Fan-out-heavy systems can shard
  across multiple `Sockets` instances by topic family so one router does not
  serve every subscriber.
- Rate limits do not cap internal router, socket, worker, presence, or outbound
  queues; see [Handle overload](/guides/overload/) and
  [Queue limits and overload](/architecture/runtime/#queue-limits-and-overload)
  for admission budgets and non-guarantees.
