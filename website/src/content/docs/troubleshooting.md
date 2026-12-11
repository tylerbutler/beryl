---
title: Troubleshooting
description: Diagnose connection, join, message, broadcast, presence, and restart problems by symptom.
---

Find the symptom that matches your problem. Perform its checks in order.

## Turn on debug logs

Most checks below are easier with debug diagnostics. Enable them for the
socket system you need to inspect:

```gleam
let config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_logging(beryl.logging_config(
    level: beryl.DebugLevel,
    include_payloads: False,
  ))
```

OTP Logger must also allow debug events. Debug logs cover frame decoding, join
delivery, effect outcomes, replies and pushes, disconnects, heartbeats,
broadcasts, and rate limiting. Expected client rejections, such as malformed
frames and over-rate messages, are logged at debug, not as warnings. See
[Configure logging](/guides/observability/#configure-logging) for the host
setup, payload previews, and field limits.

---

## Clients cannot connect at all

**Symptoms:** The browser reports a WebSocket error or
`net::ERR_CONNECTION_REFUSED`. The connection can also close before a Phoenix
message arrives.

**Checks:**

1. **Check that the HTTP server is listening.** Confirm that `ewe.start`
   (or `mist.start` with Mist) returned `Ok(_)`. Handle the `Error` case.

2. **Match the WebSocket path.** The Phoenix JS client appends `/websocket` to
   the socket path you pass:
   ```js
   new Socket("/socket", ...)  // → connects to /socket/websocket
   ```
   Your transport config must match:
   ```gleam
   server.default_config("/socket/websocket")
   ```
   Other WebSocket clients connect to the path exactly as given.

3. **Check `on_connect`.** If `with_on_connect` returns
   `Error(server.ConnectRejected)`, the server sends HTTP 403 before the
   upgrade. Check the authentication logic and request headers.

4. **Check the reverse proxy headers.** See
   [Reverse proxy / nginx](#reverse-proxy--nginx).

---

## Client connects but joins are never acknowledged

**Symptoms:** The Phoenix JS client stays in the `connecting` or `joining`
state. It does not receive `phx_reply`.

**Checks:**

1. **Check that `update` answers the join.** Return `AcceptJoin` or
   `RejectJoin` for each `Join` event. The runtime rejects an unanswered join
   and logs `Join not acknowledged by update; rejecting`. Confirm that a match
   branch covers the client topic:
   ```gleam
   // "room:" <> _ matches "room:lobby", "room:42", etc.
   socket.Join("room:" <> _, payload, reference) ->
     socket.Next(model, [socket.AcceptJoin(reference, option.None)])
   ```
   With `beryl/channel`, confirm that a handler pattern matches the topic. The
   layer rejects an unclaimed topic with `{"reason": "unmatched topic"}`.

2. **Pass the `Sockets` handle to the transport.** Pass the `sockets` value
   from `beryl.supervised` or `channel.supervised` to the transport after its
   child specification starts:
   ```gleam
   beryl_ewe.handler(sockets, config, http_fallback)
   ```

3. **Check for a crash in the join.** A crash in `update` or `join` while
   handling a join rejects that join but keeps the socket open. Find the crash
   description in the logs and fix the panic.

4. **Check the topic string.** Confirm that the prefix or pattern matches the
   exact client topic. `"room:" <> _` does not match `"rooms:lobby"`. For
   multiple segments, use `topic.extract_wildcards` with
   `topic.parse_pattern("document:*:*")`.

---

## Messages sent from the client are not received

**Symptoms:** `update` or `on_message` does not receive the message. The client
does not receive a reply or push.

**Checks:**

1. **Confirm that the join succeeded.** beryl delivers messages only after a
   successful `phx_join`. Messages to a topic the socket has not joined get an
   `unmatched topic` error reply when they carry a ref, and are dropped
   otherwise.

2. **Check rate limits.** Over-rate frames and messages are dropped without a
   reply. See [Rate limits drop valid traffic](#rate-limits-drop-valid-traffic).

3. **Check the event name.** `Message` contains the event string from the
   client. Confirm that it matches the string in `update`.

4. **Wait for the reply before closing.** beryl processes frames admitted
   before a disconnect before delivering `Closed`, including frames still in
   the router queue. It cannot deliver a reply to a closed client. If the
   client needs confirmation, wait for the reply before closing. Overload,
   callback failure, heartbeat expiry, owner death, or shutdown can interrupt
   the drain. See
   [Disconnect input order](/architecture/runtime/#input-order-when-a-client-disconnects).

---

## Channel handler problems

### `supervised` returns a handler error

- `InvalidPattern(pattern, reason)` means the pattern is not valid
  `beryl/topic` syntax. `reason` is the nested `TopicError` (`EmptyTopic` or
  `InvalidFormat(detail)`). Match both variants explicitly.
- `DuplicatePattern(pattern)` means the same pattern string appears twice.
  Overlapping but different patterns are valid; the first match wins.

### `channel.notify` never reaches `on_info`

Check the result of `channel.notify`. An error means that the worker for that
join is closed, unavailable, or full. Each sender belongs to one accepted
join, so after the channel closes or the client joins again, the old sender
returns an error. Capture `context.self` from each new join, and install
`channel.on_info`.

### A termination action does not compile

`on_terminate` returns `Action(Closing)`. Use `broadcast`, `broadcast_from`,
`presence_untrack`, or `broadcast_presence`. The type checker rejects pushes,
replies, and presence tracking, which need an active channel.

If `on_terminate` panics, the runtime discards its actions. It still closes
the topic and runs the termination actions of sibling channels.

### A channel closes with `phx_error`

A callback panicked or the worker stopped. A panic in `on_message`,
`on_decoded_message`, `on_info`, or `on_presence` closes only that topic;
other topics on the socket continue. A panic in `join` rejects that join. Find
the crash description in the logs. See
[When callbacks panic](/guides/error-handling/#when-callbacks-panic).

---

## Broadcasts are not received by clients

**Symptoms:** Server code calls `beryl.broadcast`, but connected clients do not
receive the event.

**Checks:**

1. **Check the send result.** `beryl.broadcast` returns
   `Result(Nil, overload.AdmissionError)`. `Error(Unavailable)` or
   `Error(Closed)` means that the runtime is not running, is restarting, or
   was stopped. `Error(Overloaded(_))` means that its queue is full. See
   [Handle send results](/guides/overload/#handle-send-results).

2. **Check the exact topic string.**
   `beryl.broadcast(sockets, "room:lobby", ...)` sends only to sockets on
   `"room:lobby"`. Wildcard patterns route incoming messages. They do not
   select broadcast targets.

3. **Confirm that the client joined the topic.** A socket receives broadcasts
   on a topic only after its `phx_join` for that topic succeeds.

4. **Configure PubSub for more than one node.** Without PubSub, broadcasts stay
   on the node that sends them:
   ```gleam
   let assert Ok(pubsub_handle) = pubsub.start(pubsub.default_config())
   let config =
     beryl.config(wire.phoenix_codec())
     |> beryl.with_pubsub(pubsub_handle)
   ```

5. **Check the excluded socket ID.** `beryl.broadcast_from` skips the socket
   whose ID you pass, on every node. Confirm that the ID belongs to the sender.

---

## Presence is stale or incorrect

**Symptoms:** `presence.list` includes disconnected users. Clients do not see
recent joins or leaves.

**Checks:**

1. **Untrack entries that you track with the public API.** The runtime removes
   entries from presence effects and channel presence actions when their topic
   closes. Entries from `presence.track` stay until your code calls
   `presence.untrack` or `presence.untrack_all`.

2. **Configure `with_on_diff` on each presence node.** Runtime presence effects
   send their own `presence_diff`. Changes from other nodes and entries from
   the public API reach clients only through `presence.with_on_diff` and
   `beryl.broadcast_presence_diff`. Without it, clients do not see sessions on
   another node leave. See
   [Send `presence_diff` events](/guides/presence/#send-presence_diff-events).

3. **Pass the original diff.** If healthy clients receive false leaves, pass
   the diff from `on_diff` to `beryl.broadcast_presence_diff` unchanged.
   Encoding it and calling `beryl.broadcast` loses its scope: `LocalNode`
   diffs must stay on the node that observed them.

4. **Check PubSub and replica IDs.** Presence actors on different nodes merge
   state over PubSub. Use the same PubSub scope on every node and a unique
   replica ID for each presence actor. Without PubSub, each node has its own
   state.

5. **Track again after a presence restart.** Presence entries are in memory. A
   restarted presence actor starts empty, so connected clients must track
   their presence again.

---

## Authentication failures

**Symptoms:** All connections receive HTTP 403, or all joins are rejected.

**Checks:**

1. **Log token extraction in `on_connect`.** Confirm that the callback reads
   the token from the expected header or query parameter.

2. **Reject bad tokens without panicking.** Return
   `Error(server.ConnectRejected)` for an expired or malformed token.

3. **Check how the join decodes its payload.** Log the join payload and
   confirm its fields. The transport decodes the frame, but the payload is still
   `Dynamic` in `socket.Join` and in `JoinContext`. Run your decoder on it.

---

## Heartbeat disconnects

**Symptoms:** Clients disconnect after inactivity. `update` receives
`Closed(topic, HeartbeatTimeout)`.

**Checks:**

1. **Compare the client interval with the server timeout.** The Phoenix JS
   client sends heartbeats every 30 s by default. The beryl server timeout is
   60 s by default, which leaves time for a delayed heartbeat. If you lower it
   with `beryl.with_heartbeat`, keep the client interval at or below half the
   server timeout.

2. **Raise the load balancer idle timeout.** Some load balancers, such as AWS
   ALB and nginx, have their own WebSocket idle timeouts. Set them longer than
   the client heartbeat interval, or configure load-balancer keepalives.

3. **Expect reconnects after network loss.** Mobile clients behind NAT can lose
   the connection without a TCP close. The Phoenix JS client detects missed
   heartbeat replies and reconnects.

---

## Broadcasts fail across Erlang nodes

**Symptoms:** Broadcasts do not reach other Erlang nodes. Presence state differs
between nodes.

**Checks:**

1. **Confirm that the nodes are connected.** beryl PubSub uses Erlang `pg`,
   which requires Erlang distribution. `nodes().` in the Erlang shell should
   list the other nodes.

2. **Use the same `pg` scope on every node.** `pubsub.default_config()` uses
   the default scope. If you change it, use the same value on every node.

3. **Check presence separately.** For presence differences, see
   [Presence is stale or incorrect](#presence-is-stale-or-incorrect).

---

## Rate limits drop valid traffic

**Symptoms:** The server does not receive some client messages, or joins fail
with `reason: "rate_limited"`.

**Checks:**

1. **Find the limit that dropped the traffic.** Debug logs report each drop,
   such as `Message rate limited` or `Channel rate limited`. Each limit counts
   different traffic; see the builder table in
   [Choose initial limits](/guides/production-hardening/#choose-initial-limits).

2. **Raise the burst for legitimate bursts.** `burst` sets the token bucket
   capacity. A burst that is too small drops normal spikes, such as the
   messages a client sends after it reconnects.

3. **Tell the client when you drop traffic.** beryl drops over-rate frames
   and messages without a reply (only over-rate joins receive a `rate_limited`
   reply). See [Choose initial limits](/guides/production-hardening/#choose-initial-limits).

---

## Reverse proxy / nginx

WebSocket upgrades require the `Upgrade` and `Connection` headers. Use this
minimal nginx configuration:

```nginx
location /socket/websocket {
    proxy_pass http://localhost:4000;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_read_timeout 86400s;  # Long timeout for persistent connections
}
```

Without HTTP/1.1 and the upgrade headers, nginx uses HTTP/1.0 and the WebSocket
handshake fails. Set `proxy_read_timeout` above the client heartbeat interval
to prevent idle disconnects at the proxy. If you limit traffic per client IP,
see [Limits behind proxies and shared IP addresses](/guides/production-hardening/#limits-behind-proxies-and-shared-ip-addresses).

---

## All socket messages stop

**Symptoms:** All WebSocket operations stop. The runtime does not respond.

**Checks:**

1. **Check the restart budget.** beryl's supervisor restarts the runtime after
   a crash. After 3 restarts in 5 seconds, it exits, and your application's
   supervisor handles the failure under its own restart policy. Check the logs
   for the first crash.

2. **Check the failure scope.** beryl catches crashes in `init`, `update`, and
   channel callbacks and limits them to one socket or topic. If every
   connection closes, inspect the router and supervisor logs for the first
   fault.

3. **Check for overload.** When queues fill, beryl closes the affected topics
   or connections and sends return `Error(Overloaded(_))`. Clients that
   reconnect into the same load can appear to stop. See
   [Handle overload](/guides/overload/).

4. **Rejoin after a restart.** A restarted runtime has no socket state.
   Transports close their connections when the router stops. The Phoenix JS
   client reconnects and rejoins after the replacement router starts.
