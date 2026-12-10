---
title: Monitor beryl
description: Collect telemetry events, read runtime and queue counts, and export application metrics.
---

beryl exposes three monitoring surfaces:

- Optional `:telemetry` events for rates, outcomes, queue occupancy, and
  operation durations.
- `beryl/snapshot.get` for point-in-time socket and topic gauges.
- Non-blocking queue snapshots for admission capacity, high-water marks, and
  queue age.

beryl leaves metric aggregation and export (such as Prometheus or
OpenTelemetry) to your application so you control cardinality and dependencies.

## Configure logging

Your application owns OTP Logger configuration. beryl emits structured Palabres
reports through OTP Logger without installing handlers or modifying the primary
level, filters, metadata, or formatter on startup or restart.

`beryl.with_logging` sets a local minimum level for one socket system's runtime
and transport diagnostics (defaulting to `InfoLevel`), so two systems on the
same node can use different thresholds independently. Separately started
presence, PubSub, and support processes follow the host's OTP Logger policy.

Host level and handler filters can still restrict output: setting `DebugLevel`
in beryl will not emit debug entries while OTP Logger's primary level is `info`
or `notice`. Configure the host level in `sys.config` for releases:

```erlang
[{kernel, [{logger_level, info}]}].
```

Switch that to `debug` alongside `beryl.DebugLevel` when capturing debug
diagnostics. Calling `palabres.configure` is optional and changes node-wide
logger policy (including primary filters and default-handler formatting), so
review how it handles OTP crash and supervisor reports if you enable it.

### Log levels

Expected client rejections log at `debug` rather than flooding warnings on
every bad frame or rate-limit drop; that covers malformed frames, invalid
topics and events, stale joins, duplicate reply refs, and message, join,
channel, or topic-cap rejections. Lifecycle and configuration issues log as
warnings, while callback and internal failures log as errors.

Debug logs record frame decoding, join delivery, effect outcomes, send
outcomes, disconnects, heartbeat decisions, broadcasts, and rate limiting. When
either beryl's system level or OTP Logger's primary level disables debug, beryl
skips building rejection metadata altogether.

### Payload previews and field limits

Debug logs omit payload and frame previews by default to reduce the risk of
logging sensitive data. Turn them on explicitly during local investigation:

```gleam
import beryl
import beryl/wire

let logging =
  beryl.logging_config(level: beryl.DebugLevel, include_payloads: True)
  |> beryl.with_payload_preview_graphemes(graphemes: 100)

let config = beryl.config(wire.phoenix_codec()) |> beryl.with_logging(logging)
```

Ewe and Mist include `frame_preview` only for text frames that fail to decode
(never for successful frames, binary frames, authentication headers, or connect
metadata). Enable previews only where logging malformed client text cannot
expose secrets. `graphemes` counts grapheme clusters rather than bytes
(defaulting to 200; non-positive values produce an empty preview without a
marker).

Other diagnostic string fields (such as topic, event, ref, and codec error
text) are sanitized to replace control characters with `?` and truncated to 256
UTF-8 bytes; payload previews and callback crash descriptions follow their own
independent length caps.

## Enable telemetry events

Telemetry is disabled by default:

```gleam
let telemetry_config =
  beryl.config(wire.phoenix_codec())
  |> beryl.with_telemetry
```

Attach handlers before traffic begins. Erlang `:telemetry` runs handlers
**synchronously inside the emitting process**, so a slow handler stalls a
WebSocket connection process, socket actor, or router. Keep handlers limited to
updating fixed-size counters or histograms, or enqueuing a small message on a
capped receiver; avoid network calls, log formatting, or high-cardinality label
work inside the callback.

| Event | Measurements (numeric values) | Metadata (labels) |
|---|---|---|
| `[:beryl, :transport, :upgrade, :stop]` | `count`, `duration` | `transport`, `outcome` |
| `[:beryl, :transport, :frame, :stop]` | `count`, `duration`, `bytes` | `transport`, `frame_type`, `outcome` |
| `[:beryl, :socket, :connected]` | `count` | none |
| `[:beryl, :socket, :disconnected]` | `count`, `duration`, `joined_channels` | `reason` |
| `[:beryl, :channel, :join, :stop]` | `count`, `duration` | `outcome` |
| `[:beryl, :channel, :message, :stop]` | `count`, `duration` | `kind`, `outcome`, `callback_result` |
| `[:beryl, :broadcast, :stop]` | `count`, `duration`, `recipients` | `origin` |
| `[:beryl, :queue, :occupancy]` | `items`, `bytes`, `max_items`, `max_bytes`, `high_items`, `high_bytes`, `rejected`, `cancelled`, `oldest_age_milliseconds` | `boundary`, `outcome` |

Enable presence queue occupancy events separately with
`presence.with_telemetry(config)`. Note that `oldest_age_milliseconds` uses
monotonic **milliseconds**, whereas `duration` uses the BEAM's native monotonic
time unit and must be converted with
`erlang:convert_time_unit(Value, native, microsecond)` (or your target unit)
before export. Concurrent producers can emit `[:beryl, :queue, :occupancy]`
observations out of reservation order. Admission failures also report
`admission_rejected` across frame, join, message, callback, and disconnect
outcomes.

Join and message events share the `:channel` prefix across both APIs. For raw
`update`, `callback_result` captures the first response-like effect (`reply`,
`reply_error`, or `push`), `no_reply` when none is returned, or `stop` for a
socket stop.

All metadata values are atoms from fixed lists (omitting topics, socket IDs,
payloads, and arbitrary error text) so built-in metrics stay low-cardinality:

| Key | Values |
|---|---|
| `transport` | `ewe`, `mist`, `custom` |
| upgrade `outcome` | `success`, `origin_rejected`, `version_rejected`, `authentication_rejected`, `capacity_rejected`, `client_ip_unavailable`, `client_ip_extraction_failed`, `handshake_failed` |
| frame `outcome` | `routed`, `oversized`, `rate_limited`, `decode_failed` |
| join `outcome` | `accepted`, `handler_rejected`, `no_handler`, `invalid_topic`, `topic_limit`, `rate_limited`, `callback_error`, `socket_missing` |
| message `outcome` | `handled`, `unjoined`, `stale`, `invalid`, `rate_limited`, `callback_error`, `socket_missing` |
| `frame_type` | `text`, `binary` |
| message `kind` | `text`, `binary`, `info`, `presence`, `heartbeat` |
| `callback_result` | `not_applicable`, `no_reply`, `reply`, `reply_error`, `push`, `stop`, `failed` |
| disconnect `reason` | `normal`, `heartbeat_timeout`, `shutdown`, `callback_error`, `admission_rejected`, `socket_process_down`, `encoding_error` |
| broadcast `origin` | `local`, `remote` |
| queue `boundary` | `router_queue`, `socket_queue`, `worker_queue`, `presence_queue`, `callback_batch` |
| queue `outcome` | `changed`, `rejected` |

Map unrecognized values to `"unknown"` rather than crashing your handler.
Third-party transports report under the `custom` label; see
[Build your own transport](/architecture/wire-and-transport/#build-your-own-transport).

### Socket lifetimes

The router emits both socket lifecycle events: after `connected`, it emits one
`disconnected` event for orderly close, socket actor failure, or forced
shutdown drain, while failed or abandoned admission before `connected` emits
neither.

For orderly teardown, `duration` runs from admission through teardown
completion and `joined_channels` counts memberships at teardown start. For a
socket actor failure (`socket_process_down`) or forced drain (`shutdown`),
`duration` runs through the router's cleanup observation and `joined_channels`
reads the router's index at that point (which can lag in-flight index updates
or reflect partial teardown). Because node failures, router restarts, or a
crashing handler can drop lifecycle events, use snapshots rather than
`connected - disconnected` deltas for live connection gauges.

## Export metrics to Prometheus or Grafana

Keep metric aggregation and export inside your application:

1. Attach one handler with `telemetry:attach_many/4`.
2. Map each event onto application-owned counters or histograms using only the
   low-cardinality metadata keys above.
3. Convert native durations and update your metrics store, or forward to a
   supervised metrics actor with a fixed queue cap.
4. Expose the aggregator through your Prometheus HTTP endpoint, OpenTelemetry
   SDK, or hosted metrics client, and configure Prometheus and Grafana to
   scrape and chart those series.

An application FFI module can wire a single Erlang telemetry handler:

```erlang
-module(my_app_beryl_metrics).
-export([attach/1, detach/1]).

attach(AggregatorPid) ->
    Id = {?MODULE, AggregatorPid},
    Events = [
        [beryl, transport, upgrade, stop],
        [beryl, transport, frame, stop],
        [beryl, socket, connected],
        [beryl, socket, disconnected],
        [beryl, channel, join, stop],
        [beryl, channel, message, stop],
        [beryl, broadcast, stop]
    ],
    telemetry:attach_many(
        Id,
        Events,
        fun(Event, Measurements, Metadata, Pid) ->
            %% Keep this non-blocking and cap the receiver's mailbox.
            Pid ! {beryl_metric, Event, Measurements, Metadata}
        end,
        AggregatorPid
    ),
    Id.

detach(Id) ->
    telemetry:detach(Id).
```

Forwarding to a separate actor keeps formatting out of request processes, but
monitor and cap its mailbox so a stalled exporter cannot overload the node, and
detach the handler during shutdown. Useful alerts track sustained upgrade
rejection rates, frame decode and rate-limit drops, callback failures,
connection lifetimes, broadcast recipient counts, and tail latency rather than
individual spikes.

## Read runtime counts

`beryl/snapshot.get(sockets)` requests a point-in-time snapshot from one local
socket runtime:

```gleam
import beryl/snapshot

case snapshot.get(sockets) {
  Ok(current) -> {
    let connected = snapshot.connected_sockets(current)
    let joined_pairs = snapshot.joined_socket_topic_pairs(current)
    let topics = snapshot.active_topics(current)
    // Publish these gauges through the application's metrics system.
  }
  Error(snapshot.RuntimeUnavailable) -> {
    // Supervisor restart or shutdown: report the scrape/poll as unavailable.
  }
  Error(snapshot.RequestTimedOut) -> {
    // The request was not serviced in approximately one second.
  }
  Error(snapshot.AdmissionRejected(reason)) -> {
    // Report the scrape/poll as rejected and record the admission reason.
  }
}
```

When a full queue rejects a scrape (`AdmissionRejected(reason)`) or a poll
times out, record the error and retain the last successful snapshot alongside
its age rather than reporting zero counts or retrying immediately.

Each snapshot describes one socket runtime on one BEAM node rather than a
cluster-wide view, so aggregate gauges across nodes in your monitoring system.
`joined_socket_topic_pairs` counts active memberships (one socket joined to two
topics contributes two). Poll at once per second or slower from a single
application-owned poller per node with jitter and cached results so many
scrapers do not hammer the router.

For a runnable JSON endpoint combining beryl and BEAM runtime gauges, see the
benchmark server's [`/stats` reference](https://github.com/tylerbutler/beryl/blob/main/examples/load_test/README.md#health-and-stats)
and
[`http.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/load_test/src/load_test/http.gleam)
(a benchmark fixture rather than a bundled exporter).

### Observe queue capacity

To inspect admission queues without waiting for an actor turn, call:

- `snapshot.queue(sockets)` for the router queue
- `socket.queue_snapshot(sender)` for one raw socket
- `channel.queue_snapshot(sender)` for one channel worker
- `presence.queue_snapshot(handle)` for a presence actor

Each snapshot reports current `items` and `bytes`, configured limits,
high-water marks, `rejected` and `cancelled` totals, and
`oldest_age_milliseconds` (measured in monotonic milliseconds, excluding idle
presence cleanup reservations). Poll at a modest rate because snapshots still
read shared queue data; see [Memory boundaries](/guides/overload/#memory-boundaries)
for what accounted bytes include and exclude.

## Measure capacity

Correlate telemetry and snapshots with BEAM process and port counts, memory,
run queue, host CPU, open file descriptors, TCP statistics, and proxy or NAT
utilization. See the repository's
[load-testing guide](https://github.com/tylerbutler/beryl/blob/main/load/README.md)
for profiles, repeatable baselines, and tuning methodology.
