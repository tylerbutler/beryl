//// Core configuration, supervision, and broadcasting entry point for beryl.
////
//// Configure a runtime with `config(wire.phoenix_codec())` and `with_*`
//// builders, then start it under your application's supervisor with either
//// `supervised` (raw app dispatch with one typed model per socket) or
//// `beryl/channel.supervised` (per-topic typed channel handlers). Pass the
//// returned `Sockets` handle to a transport adapter (`beryl_ewe`,
//// `beryl_mist`, or `beryl/transport/server`) and to `broadcast`,
//// `broadcast_from`, `broadcast_presence_diff`, or `stop`.
////
//// ## Features
////
//// - **Sockets**: App-side dispatch with topic-based WebSocket messaging
////   routed by your `update` function (`beryl`, `beryl/socket`)
//// - **PubSub**: Distributed publish/subscribe via Erlang `pg`
////   (`beryl/pubsub`)
//// - **Presence**: Distributed presence tracking backed by a causal-context
////   CRDT (add-wins observed-remove set) (`beryl/presence`)
//// - **Groups**: Named collections of topics for multi-topic broadcasting
////   (`beryl/group`)
////
//// ## Quick start
////
//// ```gleam
//// import beryl
//// import beryl/socket
//// import beryl/wire
//// import gleam/json
//// import gleam/option.{None}
//// import gleam/otp/static_supervisor
////
//// pub fn main() -> Nil {
////   let config = beryl.config(wire.phoenix_codec())
////   let assert Ok(#(sockets, beryl_spec)) =
////     beryl.supervised(
////       config,
////       init: fn(_connect_info) { #(Nil, []) },
////       update: fn(model, event) {
////         case event {
////           socket.Join(reference:, ..) ->
////             socket.Next(model, [socket.AcceptJoin(reference, None)])
////           socket.Message(topic:, event:, payload:, reference:) ->
////             case wire.dynamic_to_json(payload) {
////               Ok(payload) -> {
////                 let effects = [
////                   socket.Broadcast(topic, event, payload),
////                   ..socket.reply_ok(reference, json.object([]))
////                 ]
////                 socket.Next(model, effects)
////               }
////               Error(Nil) ->
////                 socket.Next(
////                   model,
////                   socket.reply_error(
////                     reference,
////                     json.object([#("reason", json.string("invalid payload"))]),
////                   ),
////                 )
////             }
////           socket.Binary(..) | socket.Info(_) | socket.Closed(..) ->
////             socket.Next(model, [])
////         }
////       },
////     )
////
////   let assert Ok(_supervisor) =
////     static_supervisor.new(static_supervisor.OneForOne)
////     |> static_supervisor.add(beryl_spec)
////     |> static_supervisor.start()
////
////   let assert Ok(Nil) =
////     beryl.broadcast(
////       sockets,
////       "room:lobby",
////       "announcement",
////       json.object([#("status", json.string("ready"))]),
////     )
////   Nil
//// }
//// ```

import beryl/app_supervisor
import beryl/atomic_token
import beryl/connection_limit
import beryl/endpoint
import beryl/internal
import beryl/log
import beryl/overload
import beryl/presence.{type Diff}
import beryl/presence/wire as presence_wire
import beryl/pubsub.{type Pubsub}
import beryl/pubsub_native
import beryl/rate_limit
import beryl/runtime
import beryl/socket
import beryl/topic
import beryl/wire/codec
import beryl/work_queue
import beryl_protocol as protocol
import gleam/bool
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result

/// Logging verbosity for beryl's internal loggers.
///
/// The variants have a `Level` suffix so `ErrorLevel` does not shadow the
/// prelude's `Result` `Error` constructor when imported unqualified.
pub type LogLevel {
  /// Emit debug, info, warning, and error logs.
  DebugLevel
  /// Emit info, warning, and error logs.
  InfoLevel
  /// Emit warning and error logs.
  WarningLevel
  /// Emit error logs only.
  ErrorLevel
}

/// Logging configuration for beryl diagnostics.
///
/// This type is opaque. Construct it with `logging_config` and adjust it with
/// the `with_*` functions. beryl can then add logging options without a
/// breaking change.
///
/// The level filters this socket system's runtime and transport diagnostics.
/// beryl does not change OTP Logger levels, filters, metadata, or handlers.
/// The host application's logger configuration can further restrict output.
///
/// Expected client rejections and rate-limit drops use debug. Lifecycle and
/// configuration problems use warning; callback and internal failures use
/// error. Diagnostic string fields are limited to 256 UTF-8 bytes, including
/// a trailing `...` when truncated. Control characters become `?`.
/// Explicitly enabled frame previews have their own grapheme-length limit.
/// Callback crash descriptions keep their separate length-limited format.
pub opaque type LoggingConfig {
  LoggingConfig(
    /// Minimum level emitted by beryl's namespaced loggers.
    level: LogLevel,
    /// Whether debug diagnostics may include length-limited payload/frame previews.
    include_payloads: Bool,
    /// Maximum number of grapheme clusters included in payload previews.
    payload_preview_bytes: Int,
  )
}

/// Configuration for an app-side socket runtime.
///
/// This type is opaque. Construct it with `config` and adjust it with the
/// `with_*` functions. beryl can then add configuration options without a
/// breaking change.
pub opaque type Config {
  Config(
    /// Wire codec used to decode inbound text and encode replies/pushes.
    /// Use `wire.phoenix_codec()` for the historical Phoenix array format.
    codec: codec.Codec,
    /// Server-side heartbeat staleness window in milliseconds (default: 60000).
    /// Sockets that send no heartbeat within this window are evicted. Must be
    /// at least 2 (see `with_heartbeat`).
    heartbeat_timeout_ms: Int,
    /// Max connections per IP (0 = unlimited)
    max_connections_per_ip: Int,
    /// Max concurrent connections for this beryl system on this node
    /// (0 = unlimited)
    max_connections: Int,
    /// Per-IP connection attempt rate limit (connections/sec, 0 = unlimited)
    connection_rate_per_ip: Int,
    /// Per-IP connection attempt burst capacity (0 = defaults to rate)
    connection_burst_per_ip: Int,
    /// Optional PubSub for distributed broadcasts across nodes
    pubsub: Option(Pubsub(json.Json)),
    /// Per-connection inbound frame rate limit (frames/sec, 0 = unlimited).
    /// Enforced at the transport edge before decoding; every complete text
    /// or binary frame consumes a token, including malformed frames and joins.
    frame_rate: Int,
    /// Per-connection frame burst capacity (0 = defaults to frame_rate)
    frame_burst: Int,
    /// Per-socket decoded message rate limit (messages/sec, 0 = unlimited).
    /// Enforced by the runtime for non-join envelopes after decode.
    message_rate: Int,
    /// Per-socket message burst capacity (0 = defaults to message_rate)
    message_burst: Int,
    /// Per-socket join rate limit (joins/sec, 0 = unlimited)
    join_rate: Int,
    /// Per-socket join burst capacity (0 = defaults to join_rate)
    join_burst: Int,
    /// Per-channel message rate limit (messages/sec per socket+topic, 0 = unlimited)
    channel_rate: Int,
    /// Per-channel message burst capacity (0 = defaults to channel_rate)
    channel_burst: Int,
    /// Maximum retained per-channel rate-limit buckets per socket.
    /// Buckets remain until socket teardown. Values <= 0 disable the cap.
    channel_rate_max_keys_per_socket: Int,
    /// Maximum byte length for client-supplied topic strings (default: 256).
    /// Topics exceeding this limit are rejected with a `phx_reply` error before
    /// reaching the app's `update` function.
    max_topic_length: Int,
    /// Maximum byte length for client-supplied event name strings (default: 64).
    /// Events exceeding this limit are dropped before reaching the app's `update`
    /// function.
    max_event_length: Int,
    /// Maximum inbound WebSocket frame size in bytes (default: 1 MiB).
    /// Frames exceeding this limit are closed before wire decoding.
    max_inbound_frame_bytes: Int,
    /// Maximum joined topics per socket (default: 1000).
    /// Values <= 0 disable the cap.
    max_joined_topics_per_socket: Int,
    /// Whether beryl emits `:telemetry` events (default: false).
    telemetry: Bool,
    /// Logging configuration for beryl diagnostics
    logging: LoggingConfig,
    /// Per-topic-pattern message rate limits (app-dispatch systems only).
    /// Ordered; the first matching pattern wins. `None` is an explicit
    /// unlimited override for that pattern.
    topic_rates: List(#(String, Option(rate_limit.RateLimitConfig))),
    /// Presence handle used by presence effects.
    presence: Option(presence.Presence),
    /// How long a socket waits for a presence mutation to be applied
    /// before the runtime gives up on it (app-dispatch systems only).
    presence_op_timeout_ms: Int,
    router_queue_limits: overload.Limits,
    connection_queue_limits: overload.Limits,
    socket_queue_limits: overload.Limits,
    worker_queue_limits: overload.Limits,
    effect_limits: overload.Limits,
  )
}

/// Build a logging configuration.
///
/// Payloads are excluded by default to avoid accidental sensitive-data
/// exposure. Use `with_payload_preview_graphemes` to adjust the preview
/// size when payload previews are enabled.
///
/// With `include_payloads: True`, debug text-frame decode failures include a
/// `frame_preview` in both Mist and Ewe. Successful frames and binary frames
/// do not include previews. Authentication headers and connect metadata are
/// never added. Both this system and the host must permit debug logs.
/// The default preview limit is 200 grapheme clusters.
pub fn logging_config(
  level level: LogLevel,
  include_payloads include_payloads: Bool,
) -> LoggingConfig {
  LoggingConfig(
    level: level,
    include_payloads: include_payloads,
    payload_preview_bytes: 200,
  )
}

/// Creates a `Config` using the required wire `codec` (for example
/// `beryl/wire.phoenix_codec()`) and default limits.
///
/// Defaults:
/// - `heartbeat_timeout_ms`: `60_000`
/// - `max_topic_length`: `256`, `max_event_length`: `64`
/// - `max_inbound_frame_bytes`: `1_048_576` (1 MiB)
/// - `max_joined_topics_per_socket`: `1000`
/// - `channel_rate_max_keys_per_socket`: `1000`
/// - Connection, frame, message, join, and channel rate limits: `0` (disabled)
/// - `pubsub`: `None`, `presence`: `None`, `telemetry`: `False`
/// - `logging`: `InfoLevel` with payload previews disabled
/// - Queue limits: `overload.shared_limits()` for router,
///   `overload.socket_limits()` for sockets, `overload.worker_limits()` for
///   connection limiter, topic workers, and effects
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import beryl/wire
///
/// let config =
///   beryl.config(wire.phoenix_codec())
///   |> beryl.with_heartbeat(timeout_milliseconds: 30_000)
///   |> beryl.with_max_connections(max_connections: 5000)
///   |> beryl.with_frame_rate(per_second: 50, burst: 100)
///   |> beryl.with_message_rate(per_second: 30, burst: 60)
///   |> beryl.with_join_rate(per_second: 5, burst: 10)
/// ```
pub fn config(codec: codec.Codec) -> Config {
  Config(
    codec: codec,
    heartbeat_timeout_ms: 60_000,
    max_connections_per_ip: 0,
    max_connections: 0,
    connection_rate_per_ip: 0,
    connection_burst_per_ip: 0,
    pubsub: None,
    frame_rate: 0,
    frame_burst: 0,
    message_rate: 0,
    message_burst: 0,
    join_rate: 0,
    join_burst: 0,
    channel_rate: 0,
    channel_burst: 0,
    channel_rate_max_keys_per_socket: 1000,
    max_topic_length: 256,
    max_event_length: 64,
    max_inbound_frame_bytes: 1_048_576,
    max_joined_topics_per_socket: 1000,
    telemetry: False,
    logging: logging_config(level: InfoLevel, include_payloads: False),
    topic_rates: [],
    presence: None,
    presence_op_timeout_ms: 5000,
    router_queue_limits: overload.shared_limits(),
    connection_queue_limits: overload.worker_limits(),
    socket_queue_limits: overload.socket_limits(),
    worker_queue_limits: overload.worker_limits(),
    effect_limits: overload.worker_limits(),
  )
}

/// Bound outstanding local router requests.
///
/// Overrides the admission queue limits for the central runtime router actor.
/// The default is `overload.shared_limits()`.
pub fn with_router_queue_limits(
  config: Config,
  limits: overload.Limits,
) -> Config {
  Config(..config, router_queue_limits: limits)
}

/// Bound pending connection-limiter work independently of live connections.
///
/// Defaults to 256 items and 8 MiB of accounted payload, including executing
/// work. Each acquire reserves two items: its request and its completion or
/// cancellation. Binds reserve one item. Use at least two items to admit an
/// acquire. Cleanup uses its reserved capacity even when the queue is full.
///
/// This applies when a connection ceiling or per-IP connection rate is enabled.
/// Saturation, an oversized peer IP, timeout, or limiter unavailability returns
/// `Error(Nil)` from `transport.acquire_connection_slot`; transports reject the
/// upgrade with HTTP 429. Byte accounting is structural, not a BEAM heap limit.
pub fn with_connection_queue_limits(
  config: Config,
  limits: overload.Limits,
) -> Config {
  Config(..config, connection_queue_limits: limits)
}

/// Bound outstanding socket work, including presence-suspended continuations.
///
/// Overrides the admission queue limits for each per-socket actor. The default
/// is `overload.socket_limits()`.
pub fn with_socket_queue_limits(
  config: Config,
  limits: overload.Limits,
) -> Config {
  Config(..config, socket_queue_limits: limits)
}

/// Bound outstanding input for each topic-worker incarnation.
///
/// Overrides the admission queue limits for each `beryl/channel` topic worker.
/// The default is `overload.worker_limits()`.
pub fn with_worker_queue_limits(
  config: Config,
  limits: overload.Limits,
) -> Config {
  Config(..config, worker_queue_limits: limits)
}

/// Bound each callback's effect count and inspectable result bytes.
///
/// `limits` caps the number of effects, and their total accounted bytes, that
/// one application callback may return. When a result exceeds either cap,
/// beryl logs a warning, applies none of its effects, and keeps the previous
/// model; a rejected join callback rejects the join. The default is
/// `overload.worker_limits()`.
pub fn with_effect_limits(config: Config, limits: overload.Limits) -> Config {
  Config(..config, effect_limits: limits)
}

/// Configure a per-topic-pattern message rate limit for an app-dispatch
/// runtime built with `supervised`.
///
/// Patterns use the same syntax as topic routing (`"room:*"`,
/// `"document:*:ops"`, `"*"`). The runtime checks limits in the order they
/// were added. The first matching pattern wins. Topics that match no pattern
/// use the global `with_channel_rate` limit. The limiter applies
/// only after a socket has joined the topic. A non-positive `per_second`
/// explicitly disables limiting for matching topics, including any global
/// channel limit, and allocates no bucket. When enabled, `burst` is the bucket
/// capacity: a `burst` of 0 uses `per_second`; a negative burst is rejected by `validate_config` with
/// `InvalidRateLimitBurst`. Disabled limits ignore `burst`.
///
/// Buckets remain until socket teardown. Leaving or rejoining a topic does not
/// reset its allowance.
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import beryl/wire
///
/// let config =
///   beryl.config(wire.phoenix_codec())
///   |> beryl.with_channel_rate(per_second: 10, burst: 20)
///   |> beryl.with_topic_rate(pattern: "cursor:*", per_second: 60, burst: 120)
///   |> beryl.with_topic_rate(pattern: "admin:*", per_second: 0, burst: 0)
/// ```
pub fn with_topic_rate(
  config: Config,
  pattern pattern: String,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(
    ..config,
    topic_rates: list.append(config.topic_rates, [
      #(pattern, optional_limits(rate, burst)),
    ]),
  )
}

/// Add PubSub to a configuration for distributed broadcasts.
///
/// Runtime topic memberships reconcile asynchronously. A `pg` restart does
/// not block local routing; distributed delivery remains best-effort during
/// recovery. Reconciliation uses the latest active topics, not a backlog of
/// join and leave operations. Registry loss invalidates this handle: start
/// PubSub again and rebuild the beryl system with the replacement handle.
pub fn with_pubsub(config: Config, pubsub: Pubsub(json.Json)) -> Config {
  Config(..config, pubsub: Some(pubsub))
}

/// Attaches a supervised `presence.Presence` handle so socket presence effects
/// (`PresenceTrack`, `PresenceUntrack`, `PushPresence`, `BroadcastPresence`)
/// and `beryl/channel.on_presence` observers operate against it.
pub fn with_presence_handle(
  config: Config,
  presence presence: presence.Presence,
) -> Config {
  Config(..config, presence: Some(presence))
}

/// Bound presence mutation and channel subscription startup waits.
///
/// Presence effects are asynchronous: the socket that issued one has its
/// remaining effects held until the presence actor confirms the mutation.
/// This bounds that wait — after it the runtime logs and resumes without
/// claiming the mutation succeeded. The default is 5000 ms.
/// A channel subscription that exceeds this wait closes its topic instead.
@internal
pub fn with_presence_op_timeout(config: Config, timeout_ms: Int) -> Config {
  Config(..config, presence_op_timeout_ms: timeout_ms)
}

/// Enables `:telemetry` event emission across the runtime, queues, and
/// transports built from this `Config`.
pub fn with_telemetry(config: Config) -> Config {
  Config(..config, telemetry: True)
}

/// Configure the server-side heartbeat staleness window.
///
/// The runtime evicts a socket that sends no heartbeat within
/// `timeout_milliseconds` and closes it with `socket.HeartbeatTimeout`.
/// It checks at half this window, so values below 2 are rejected by
/// `validate_config` with `HeartbeatTimeoutTooLow`. The default is 60000 ms.
pub fn with_heartbeat(
  config: Config,
  timeout_milliseconds timeout_milliseconds: Int,
) -> Config {
  Config(..config, heartbeat_timeout_ms: timeout_milliseconds)
}

/// Configure the maximum number of concurrent connections allowed per client
/// IP address.
///
/// A value of 0, the default, means unlimited. When a limit is set, a
/// transport admits a new connection only while the peer is below the limit.
/// It rejects other connections. The transport frees the slot when the
/// connection closes.
/// Negative ceilings are rejected by `validate_config` with
/// `NegativeConnectionLimit`.
///
/// ## Which IP is used
///
/// The shared transport defaults to the **real TCP peer IP**. It ignores
/// forwarded headers such as `X-Forwarded-For`, which clients can forge.
/// Behind a proxy, clients share the proxy's address unless you configure
/// `beryl/transport/server.with_client_ip_extractor` with an explicit
/// trusted-proxy policy. The operator owns trusted-hop parsing and canonical
/// IP formatting. The extracted address also keys connection-attempt rates.
///
/// When either per-IP control is enabled, the shared transport rejects an
/// upgrade with 403 if no trustworthy address is available or extraction
/// fails. It does not exempt unidentified clients or share an `"unknown"`
/// bucket. Without either control, address availability is not required.
pub fn with_max_connections_per_ip(
  config: Config,
  max_connections max_connections: Int,
) -> Config {
  Config(..config, max_connections_per_ip: max_connections)
}

/// Configure a per-IP connection-attempt rate limit.
///
/// Each WebSocket upgrade attempt that passes the concurrent connection
/// ceilings consumes one token before authentication and handshake setup. A
/// non-positive `per_second` disables the limit. A `burst` of 0 uses
/// `per_second` as the burst capacity. When enabled, a negative burst is
/// rejected by `validate_config` with `InvalidRateLimitBurst`.
/// Disabled limits ignore `burst`.
///
/// Unlike per-connection frame and message buckets, this allowance is keyed by
/// the effective client IP and lives in beryl's supervised connection limiter.
/// Disconnecting or restarting the app runtime therefore does not refresh it.
/// Idle IP buckets are removed once their allowance has fully refilled.
///
/// This uses the same peer IP and trusted-proxy caveats as
/// `with_max_connections_per_ip`.
pub fn with_connection_rate_per_ip(
  config: Config,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(..config, connection_rate_per_ip: rate, connection_burst_per_ip: burst)
}

/// Configure the maximum number of concurrent connections for this beryl
/// system on one BEAM node, regardless of source IP.
///
/// A value of 0, the default, means unlimited. When a limit is set, a
/// transport admits a connection only while this system is below the limit.
/// It rejects other connections before it allocates long-lived per-socket
/// state. The transport frees the slot when the connection closes, its process
/// dies, or its handshake or setup fails. The limiter actor performs the check
/// and increment atomically. Concurrent opens cannot materially exceed the
/// ceiling.
/// Negative ceilings are rejected by `validate_config` with
/// `NegativeConnectionLimit`.
///
/// Each independently constructed `Sockets` system owns a separate limiter.
/// Two systems on the same node therefore each have their own configured
/// capacity; this is not one shared ceiling for every beryl system on the node.
///
/// ## Composition with per-IP limits
///
/// This per-system ceiling works with `with_max_connections_per_ip`. When both
/// are set, a connection must be under *both* limits. The per-IP limit
/// throttles any single abusive peer, while this total ceiling bounds the
/// system's resource use so that many distinct source addresses (for example,
/// a botnet or IPv6 address rotation) cannot exhaust its process, socket, and
/// runtime budget. A per-IP limit alone cannot stop this case.
///
/// ## Composition with external load balancers
///
/// Each beryl system enforces this ceiling independently on its BEAM node. With
/// one system per node, a load-balanced cluster's effective ceiling is roughly
/// `max_connections × node_count` (subject to how the balancer distributes
/// connections). Multiple systems on one node contribute separate allowances.
/// Size their combined limits against that node's capacity. Use the load
/// balancer's global connection/rate controls when you need a cluster-wide cap.
pub fn with_max_connections(
  config: Config,
  max_connections max_connections: Int,
) -> Config {
  Config(..config, max_connections: max_connections)
}

/// Configure this socket system's runtime and transport logging.
///
/// This sets a local minimum level. The host application owns OTP Logger
/// configuration; enable the desired level there as well. Starting or
/// restarting beryl does not install handlers or configure Palabres.
pub fn with_logging(config: Config, logging: LoggingConfig) -> Config {
  Config(..config, logging: logging)
}

/// Configure the maximum payload and frame preview length for logs.
///
/// `graphemes` counts grapheme clusters, not UTF-8 bytes. The default is 200.
/// Zero (or a negative value) produces an empty preview. Truncation preserves
/// whole grapheme clusters and does not append a marker. This preview
/// contract is separate from the 256-byte diagnostic-field limit: a preview
/// can exceed 256 bytes. Only opted-in debug text-frame decode failures use it.
pub fn with_payload_preview_graphemes(
  logging: LoggingConfig,
  graphemes graphemes: Int,
) -> LoggingConfig {
  LoggingConfig(..logging, payload_preview_bytes: int.max(graphemes, 0))
}

// nolint: unused_exports -- deprecated compatibility API; tested through its Erlang export
/// Alias for `with_payload_preview_graphemes`. Despite its name, `bytes`
/// counts grapheme clusters, not UTF-8 bytes.
@deprecated("Use with_payload_preview_graphemes(graphemes:) instead; the limit counts grapheme clusters, not bytes.")
pub fn with_payload_preview_bytes(
  logging: LoggingConfig,
  bytes bytes: Int,
) -> LoggingConfig {
  with_payload_preview_graphemes(logging, graphemes: bytes)
}

/// Configure per-connection frame-rate limiting at the transport edge.
///
/// Every complete inbound text or binary frame consumes this independent
/// bucket before decoding. Configure it alongside `with_message_rate` to
/// combine edge shedding with a runtime cap on decoded non-join traffic.
/// An over-rate heartbeat is shed before it can refresh the socket's heartbeat
/// deadline, so a sustained flood is eventually closed by heartbeat eviction.
///
/// A non-positive `per_second` disables the limit and ignores `burst`.
/// When enabled, `burst` is the bucket capacity: a `burst` of 0 uses
/// `per_second`, and a negative burst is rejected by `validate_config` with
/// `InvalidRateLimitBurst`.
pub fn with_frame_rate(
  config: Config,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(..config, frame_rate: rate, frame_burst: burst)
}

/// Configure per-socket decoded message-rate limiting in the runtime.
///
/// Joins use `with_join_rate`; decoded leaves, heartbeats, events, decoded
/// binary, and raw `Binary` inputs consume this bucket. It is independent of
/// `with_frame_rate`. An over-rate heartbeat does not refresh the socket's
/// heartbeat deadline, so a sustained flood is eventually closed by heartbeat
/// eviction. Leave enough rate and burst headroom for legitimate heartbeats.
///
/// A non-positive `per_second` disables the limit and ignores `burst`.
/// When enabled, `burst` is the bucket capacity: a `burst` of 0 uses
/// `per_second`, and a negative burst is rejected by `validate_config` with
/// `InvalidRateLimitBurst`.
pub fn with_message_rate(
  config: Config,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(..config, message_rate: rate, message_burst: burst)
}

/// Configure per-socket join rate limiting.
///
/// A non-positive `per_second` disables the limit and ignores `burst`.
/// When enabled, `burst` is the bucket capacity: a `burst` of 0 uses
/// `per_second`, and a negative burst is rejected by `validate_config` with
/// `InvalidRateLimitBurst`.
pub fn with_join_rate(
  config: Config,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(..config, join_rate: rate, join_burst: burst)
}

/// Configure per-channel message rate limiting.
///
/// The limiter applies only after a socket has joined a topic. Buckets remain
/// until socket teardown; leaving or rejoining does not reset their allowance.
/// Per-socket channel buckets are capped by default; use
/// `with_channel_rate_max_keys_per_socket` to adjust the cap.
///
/// A non-positive `per_second` disables the limit and ignores `burst`.
/// When enabled, `burst` is the bucket capacity: a `burst` of 0 uses
/// `per_second`, and a negative burst is rejected by `validate_config` with
/// `InvalidRateLimitBurst`.
pub fn with_channel_rate(
  config: Config,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(..config, channel_rate: rate, channel_burst: burst)
}

/// Configure the maximum retained per-channel rate-limit buckets per socket.
///
/// Buckets for previously joined topics count toward this cap until socket
/// teardown. A message that needs a new bucket after the cap is reached is
/// dropped. Values <= 0 disable the cap. The default is 1000.
pub fn with_channel_rate_max_keys_per_socket(
  config: Config,
  max_keys max_keys: Int,
) -> Config {
  Config(..config, channel_rate_max_keys_per_socket: max_keys)
}

/// Configure the maximum allowed byte length for client-supplied topic
/// strings.
///
/// Topics longer than `max_length` bytes are rejected with a `phx_reply`
/// error before reaching your `update` function, bounding the size of keys
/// tracked per socket. The default is 256.
pub fn with_max_topic_length(
  config: Config,
  max_length max_length: Int,
) -> Config {
  Config(..config, max_topic_length: max_length)
}

/// Configure the maximum allowed byte length for client-supplied event name
/// strings.
///
/// Event names longer than `max_length` bytes are dropped before reaching the
/// app's `update` function. The default is 64.
pub fn with_max_event_length(
  config: Config,
  max_length max_length: Int,
) -> Config {
  Config(..config, max_event_length: max_length)
}

/// Configure the maximum allowed inbound WebSocket frame size in bytes.
///
/// beryl enforces the limit **after assembly and any inflation**. The
/// transport (Mist or Ewe) buffers and assembles a complete message first.
/// beryl then measures it and
/// closes the connection if it exceeds `max_bytes`. This bounds
/// per-message processing cost (decode, routing, rate-limit accounting), but
/// it does **not** by itself bound transport memory. A hostile client can
/// declare a huge payload and stream it slowly, or send many fragmented
/// continuation frames, and the transport's receive buffer grows before this
/// check runs. This setting alone does not stop one connection from exhausting
/// node memory.
///
/// Both adapters decline compression by default. `server.with_compression`
/// opts in to the adapter's inflation risk: Mist 6.0.3 / gramps 6.0.1 have no
/// inflate-output cap. Ewe 9.0.0 / websocks 4.0.1 have separate dependency
/// limits, not a total transport-memory guarantee. Disabling compression does
/// not establish a beryl bound for uncompressed streamed or fragmented
/// message buffering.
///
/// Configure WebSocket frame/message limits at an edge proxy or load
/// balancer, plus matching upgrade request/body limits. When compression is
/// enabled, check that the edge also limits decompressed messages; wire-byte
/// limits alone do not bound inflation. Frame-rate and message-rate limits
/// run after assembly. See the deployment hardening guide.
///
/// Values <= 0 disable the cap. The default is 1 MiB.
pub fn with_max_inbound_frame_bytes(
  config: Config,
  max_bytes max_bytes: Int,
) -> Config {
  Config(..config, max_inbound_frame_bytes: max_bytes)
}

/// Configure the maximum number of topics a socket may join at once.
///
/// Values <= 0 disable the cap. The default is 1000.
pub fn with_max_joined_topics_per_socket(
  config: Config,
  max_topics max_topics: Int,
) -> Config {
  Config(..config, max_joined_topics_per_socket: max_topics)
}

/// Warn when an app-side socket runtime starts with every abuse control
/// disabled. Called while building the `supervised` subtree.
@internal
pub fn warn_if_unprotected(config: Config) -> Nil {
  let unprotected =
    config.max_connections_per_ip <= 0
    && config.max_connections <= 0
    && config.connection_rate_per_ip <= 0
    && config.frame_rate <= 0
    && config.message_rate <= 0
    && config.join_rate <= 0
    && config.channel_rate <= 0
    && !list.any(config.topic_rates, fn(entry) { option.is_some(entry.1) })
  use <- bool.guard(when: !unprotected, return: Nil)
  internal.configured_logger("beryl", internal_logging_config(config.logging))
  |> log.warn("No abuse controls configured", [
    #(
      "hint",
      "rate and connection limits are all disabled; fine for development, but for production configure with_frame_rate, with_message_rate, with_join_rate, with_connection_rate_per_ip, with_max_connections_per_ip, and with_max_connections (see the production hardening guide)",
    ),
  ])
}

/// Rate-limit settings as a pure config, `None` when the rate is unlimited.
fn optional_limits(
  rate: Int,
  burst: Int,
) -> Option(rate_limit.RateLimitConfig) {
  use <- bool.guard(when: rate <= 0, return: None)
  Some(rate_limit.config(per_second: rate, burst: burst))
}

/// Per-connection frame rate limits for transports, `None` when unlimited.
///
/// This edge bucket is independent of the runtime's message-rate bucket.
@internal
pub fn frame_limits(sockets: Sockets) -> Option(rate_limit.RateLimitConfig) {
  optional_limits(sockets.config.frame_rate, sockets.config.frame_burst)
}

/// A runtime system handle.
///
/// `supervised` returns this opaque handle with the supervised subtree. Pass
/// it to broadcast, group, and transport functions. beryl hides its internals
/// so they can change without breaking application code.
///
/// The handle is non-generic. An app-side dispatch system is
/// generic over the application's `model`/`message`, but those types are sealed
/// inside monomorphic closures at construction time. They
/// never appear in this handle or in any transport signature.
///
/// Keep the handle on the BEAM node that created it. Foreign handles return
/// unavailable errors without resolving local names or accessing local state.
pub opaque type Sockets {
  Sockets(
    origin: process.Pid,
    config: Config,
    connection_limiter: Option(connection_limit.ConnectionLimiter),
    app: AppHandle,
  )
}

/// Monomorphic closures over a generic runtime actor, captured by
/// `supervised`. `beryl/transport` reads these fields through `app_dispatch`
/// while the application-facing `Sockets` handle remains opaque.
@internal
pub type AppHandle {
  AppHandle(
    admit_socket: fn(
      process.Pid,
      String,
      fn(String) -> Result(Nil, Nil),
      fn(BitArray) -> Result(Nil, Nil),
      Option(codec.Codec),
      socket.ConnectSeed,
      fn() -> Nil,
    ) -> Bool,
    socket_disconnected: fn(String) -> Nil,
    route_decoded: fn(String, codec.Inbound) ->
      Result(Nil, overload.AdmissionError),
    route_decoded_binary: fn(String, codec.Inbound) ->
      Result(Nil, overload.AdmissionError),
    route_binary: fn(String, BitArray) -> Result(Nil, overload.AdmissionError),
    broadcast: fn(String, String, json.Json, Option(String)) ->
      Result(Nil, overload.AdmissionError),
    broadcast_local: fn(String, String, json.Json) ->
      Result(Nil, overload.AdmissionError),
    stop: fn() -> Result(Nil, StopError),
    /// Current pid of the supervised runtime, if running (used by tests
    /// and PubSub sender attribution).
    runtime_owner: fn() -> Result(process.Pid, Nil),
    /// Current pid of the supervised socket factory, if running (used by
    /// tests).
    socket_factory_owner: fn() -> Result(process.Pid, Nil),
    stats: fn() -> Result(runtime.StatsSnapshot, StatsError),
    queue_snapshot: fn() -> Result(overload.Occupancy, overload.AdmissionError),
  )
}

/// Why an internal runtime statistics request failed. Translated to the
/// public error type by `beryl/snapshot`.
@internal
pub type StatsError {
  /// The runtime actor exited or was not running.
  StatsRuntimeUnavailable
  /// The stats request exceeded its 1000 ms timeout.
  StatsRequestTimedOut
  /// The runtime work queue rejected the stats request.
  StatsAdmissionRejected(overload.AdmissionError)
  /// The stats call received an invalid timeout value.
  StatsInvalidTimeout(timeout_milliseconds: Int)
}

/// Returns the default wire codec configured on `sockets`.
@internal
pub fn configured_codec(sockets: Sockets) -> codec.Codec {
  sockets.config.codec
}

/// Returns `True` if telemetry emission is enabled on `sockets`.
@internal
pub fn channels_telemetry_enabled(sockets: Sockets) -> Bool {
  sockets.config.telemetry
}

/// Returns `True` when per-IP connection count or connection rate limits
/// require transports to supply a valid client IP on upgrade.
@internal
pub fn client_ip_required(sockets: Sockets) -> Bool {
  sockets.config.max_connections_per_ip > 0
  || sockets.config.connection_rate_per_ip > 0
}

/// Returns the optional `ConnectionLimiter` handle owned by `sockets`.
@internal
pub fn configured_connection_limiter(
  sockets: Sockets,
) -> Option(connection_limit.ConnectionLimiter) {
  sockets.connection_limiter
}

/// Returns the configured maximum inbound frame size in bytes on `sockets`.
@internal
pub fn configured_max_inbound_frame_bytes(sockets: Sockets) -> Int {
  sockets.config.max_inbound_frame_bytes
}

/// Why an eagerly validated `Config` was rejected before any process started.
///
/// `supervised` validates the configuration before it allocates names or
/// starts the runtime. It returns an invalid configuration instead of
/// crashing a supervised child during initialization.
pub type ConfigError {
  /// The heartbeat timeout was below the minimum. The server derives its
  /// staleness check interval as half the timeout (integer
  /// division). A timeout of 1 would round down to a check interval of 0 and
  /// disable heartbeat eviction. The wrapped `Int` is the
  /// smallest accepted timeout, `2`.
  HeartbeatTimeoutTooLow(minimum: Int)
  /// A concurrent connection ceiling was negative. Only 0 means unlimited.
  NegativeConnectionLimit(limit: ConnectionLimit, value: Int)
  /// A translated protocol limit cannot be represented by the portable core.
  /// `beryl_protocol.InvalidConfig` identifies the rejected limit and value:
  /// topic/event bytes, joined topics, socket queue items, or heartbeat timeout.
  InvalidProtocolConfig(reason: protocol.Error)
  /// A configured per-second rate was above the largest value that can still
  /// consume at least one token. The wrapped `Int` is the maximum accepted
  /// rate, `1_000_000_000` per second.
  RateLimitTooHigh(maximum: Int)
  /// An enabled rate limit had a negative burst capacity. Use 0 to default
  /// to its per-second rate, or a positive capacity. `burst` is the rejected
  /// value. Disabled limits ignore their burst capacity.
  InvalidRateLimitBurst(burst: Int)
  /// A per-topic-pattern rate limit used a pattern string that is not a valid
  /// topic pattern. `pattern` is the offending pattern and `reason` is the
  /// [`beryl/topic`](https://beryl.tylerbutler.com/reference/api/beryl-topic/)
  /// error nested rather than flattened to a string, so it stays matchable.
  ///
  /// Match each
  /// [`topic.TopicError`](https://beryl.tylerbutler.com/reference/api/beryl-topic/#topicerror)
  /// variant explicitly. Adding a variant affects API compatibility and
  /// requires updating exhaustive matches.
  InvalidTopicPattern(pattern: String, reason: topic.TopicError)
}

/// Identifies which connection limit field failed validation in
/// `NegativeConnectionLimit`.
pub type ConnectionLimit {
  /// The per-IP simultaneous connection limit (`with_max_connections_per_ip`).
  PerIpConnections
  /// The global simultaneous connection limit (`with_max_connections`).
  TotalConnections
}

/// Errors when stopping a beryl system with [`stop`](#stop).
///
/// Exhaustive matches must include `StopInvalidTimeout`, although `stop`
/// uses fixed valid timeouts.
pub type StopError {
  /// The handle referred to a system that was not running: it was never
  /// started (for example, a `supervised` handle whose supervisor was never
  /// added to a running tree) or it has already been stopped. `stop` is safe
  /// to call in these cases; it reports `NotRunning` rather than crashing.
  NotRunning
  /// The runtime did not accept the stop request within 1000 ms, did not
  /// finish draining within 5000 ms, or its subtree did not exit within a
  /// further 5000 ms. The system may still be terminating.
  StopTimeout
  /// The internal stop request timeout was invalid; no request was admitted.
  StopInvalidTimeout(timeout_milliseconds: Int)
}

/// Validate a [`Config`](#config) without starting processes or allocating
/// registered-name atoms.
///
/// This checks that the heartbeat timeout is at least 2, that every
/// enabled rate limit is representable and has a non-negative burst, and
/// that every per-topic rate-limit pattern is valid. A burst of 0 defaults
/// to the per-second rate. Non-positive rates disable limiting and ignore
/// their bursts.
///
/// Concurrent connection ceilings must be non-negative; 0 means unlimited.
/// The translated topic, event, channel, pending-operation, and heartbeat
/// limits must also pass the portable protocol's validation. This does not
/// validate a `channel.supervised` handler table.
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import beryl/wire
///
/// let valid =
///   beryl.config(wire.phoenix_codec())
///   |> beryl.with_heartbeat(timeout_milliseconds: 30_000)
///   |> beryl.validate_config
/// // -> Ok(Nil)
///
/// let invalid =
///   beryl.config(wire.phoenix_codec())
///   |> beryl.with_heartbeat(timeout_milliseconds: 1)
///   |> beryl.validate_config
/// // -> Error(beryl.HeartbeatTimeoutTooLow(2))
/// ```
pub fn validate_config(config: Config) -> Result(Nil, ConfigError) {
  use <- bool.guard(
    when: config.heartbeat_timeout_ms < 2,
    return: internal.result_error(HeartbeatTimeoutTooLow(2)),
  )
  use <- bool.guard(
    when: config.max_connections_per_ip < 0,
    return: internal.result_error(NegativeConnectionLimit(
      PerIpConnections,
      config.max_connections_per_ip,
    )),
  )
  use <- bool.guard(
    when: config.max_connections < 0,
    return: internal.result_error(NegativeConnectionLimit(
      TotalConnections,
      config.max_connections,
    )),
  )
  use _ <- result.try(
    runtime.protocol_config(config_to_runtime_config(config))
    |> result.map_error(InvalidProtocolConfig),
  )
  use _ <- result.try(validate_rate_limit(
    config.connection_rate_per_ip,
    config.connection_burst_per_ip,
  ))
  use _ <- result.try(validate_rate_limit(config.frame_rate, config.frame_burst))
  use _ <- result.try(validate_rate_limit(
    config.message_rate,
    config.message_burst,
  ))
  use _ <- result.try(validate_rate_limit(config.join_rate, config.join_burst))
  use _ <- result.try(validate_rate_limit(
    config.channel_rate,
    config.channel_burst,
  ))
  list.try_each(config.topic_rates, validate_topic_rate)
}

fn validate_rate_limit(rate: Int, burst: Int) -> Result(Nil, ConfigError) {
  use <- bool.guard(
    when: rate > 1_000_000_000,
    return: internal.result_error(RateLimitTooHigh(1_000_000_000)),
  )
  use <- bool.guard(
    when: rate > 0 && burst < 0,
    return: internal.result_error(InvalidRateLimitBurst(burst)),
  )
  Ok(Nil)
}

fn validate_topic_rate(
  entry: #(String, Option(rate_limit.RateLimitConfig)),
) -> Result(Nil, ConfigError) {
  let #(pattern, limits) = entry
  use _ <- result.try(case limits {
    None -> Ok(Nil)
    Some(limit) -> validate_rate_limit(limit.per_second, limit.burst)
  })
  topic.validate_pattern(pattern)
  |> result.map_error(fn(error) { InvalidTopicPattern(pattern, error) })
  |> result.replace(Nil)
}

/// Stop a beryl system.
///
/// This function drains and stops the supervised runtime. It delivers
/// `Closed` to every joined topic before it closes each transport connection.
/// Presence is application-owned and is not stopped by this function. The
/// runtime is a `Transient` child, so it is not restarted after a graceful
/// stop.
///
/// You can call `stop` more than once or use a handle whose system never
/// started. In these cases, it returns `Error(NotRunning)` and does not crash.
/// It returns `Error(StopTimeout)` if the runtime does not accept the request
/// within 1000 ms, does not finish draining within 5000 ms, or its subtree
/// does not exit within a further 5000 ms. A timeout does not
/// cancel shutdown, and no late completion message remains in the caller's
/// mailbox after `stop` returns. After a successful stop the handle should no
/// longer be used.
pub fn stop(sockets: Sockets) -> Result(Nil, StopError) {
  sockets.app.stop()
}

/// The pid of the app subtree's optional limiter, if it is running.
fn app_limiter_owner(
  connection_limiter: Option(connection_limit.ConnectionLimiter),
) -> Result(process.Pid, Nil) {
  case connection_limiter {
    Some(limiter) -> connection_limit.pid(limiter)
    None -> Error(Nil)
  }
}

/// Wait for a monitored process's `Down` message, returning `Error(Nil)` on
/// timeout so the caller can report `StopTimeout`.
fn await_down(monitor: process.Monitor) -> Result(Nil, Nil) {
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_down) { Nil })
  process.selector_receive(selector, 5000)
}

/// Build the app-side dispatch supervision child specification.
///
/// Add the returned specification to the application's supervision tree.
/// This function validates the configuration before the application's
/// supervisor starts. It returns an error instead of crashing a supervised
/// child during initialization.
///
/// Each admitted connection runs `init` once with its
/// `socket.ConnectInfo(message)` to create its model and startup effects. The
/// runtime then calls `update` for each later `socket.Input(message)`.
///
/// The returned `Sockets` handle is name-backed and usable immediately, even
/// before the supervision tree that owns the returned child specification is
/// started. Before startup, during a runtime restart window, and after
/// shutdown, sends return admission errors and connection admission fails.
///
/// A successful call permanently allocates three Erlang registered-name
/// atoms, or five when the connection limiter is enabled, before the
/// supervisor starts. Dropping the specification does not reclaim them.
/// Construct it once per long-lived system and reuse it across supervised
/// restarts; restarting from the same specification allocates no new names.
/// For config-only checks, use `validate_config`, which allocates no names.
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import beryl/socket
/// import beryl/wire
/// import gleam/json
/// import gleam/option.{None}
/// import gleam/otp/static_supervisor
///
/// let config = beryl.config(wire.phoenix_codec())
/// let assert Ok(#(sockets, beryl_spec)) =
///   beryl.supervised(
///     config,
///     init: fn(_info) { #(Nil, []) },
///     update: fn(model, input) {
///       case input {
///         socket.Join(topic: "room:lobby", reference: ref, ..) ->
///           socket.Next(model, [socket.AcceptJoin(ref, None)])
///         socket.Join(reference: ref, ..) ->
///           socket.Next(model, [
///             socket.RejectJoin(
///               ref,
///               json.object([#("reason", json.string("unknown topic"))]),
///             ),
///           ])
///         socket.Message(topic: topic, event: "ping", reference: ref, ..) ->
///           socket.Next(model, [
///             socket.Push(topic, "pong", json.object([])),
///             ..socket.reply_ok(ref, json.object([]))
///           ])
///         socket.Message(reference: ref, ..) ->
///           socket.Next(model, socket.discard_reply(ref))
///         socket.Binary(..) | socket.Closed(..) | socket.Info(_) ->
///           socket.Next(model, [])
///       }
///     },
///   )
/// let assert Ok(_supervisor) =
///   static_supervisor.new(static_supervisor.OneForOne)
///   |> static_supervisor.add(beryl_spec)
///   |> static_supervisor.start()
/// ```
pub fn supervised(
  config: Config,
  init init: fn(socket.ConnectInfo(message)) -> #(model, List(socket.Effect)),
  update update: fn(model, socket.Input(message)) -> socket.Next(model),
) -> Result(
  #(Sockets, supervision.ChildSpecification(static_supervisor.Supervisor)),
  ConfigError,
) {
  child_spec_with(config, init, update, None)
}

/// Build a socket system that runs one process per accepted topic.
///
/// This is the package-internal entry point for `channel.supervised`. The
/// socket actor calls `accepts` with the topic name before it starts a
/// worker for a join: `Error(reason)` rejects the join with that reason and
/// spawns no process. Each new topic worker runs `open` during
/// initialization. The socket-level `init` and `update` functions return no
/// effects. Each worker owns its joined topic. Thus, `update` receives only
/// `Binary` frames and `Closed` events for workers that stopped
/// unexpectedly.
@internal
pub fn worker_child_spec(
  config: Config,
  accepts accepts: fn(String) -> Result(Nil, json.Json),
  open open: fn(socket.WorkerContext) -> socket.WorkerOutcome,
) -> Result(
  #(Sockets, supervision.ChildSpecification(static_supervisor.Supervisor)),
  ConfigError,
) {
  child_spec_with(
    config,
    fn(_info) { #(Nil, []) },
    fn(_model, _input) { socket.Next(Nil, []) },
    Some(runtime.WorkerOpener(accepts:, open:)),
  )
}

fn child_spec_with(
  config: Config,
  init: fn(socket.ConnectInfo(message)) -> #(model, List(socket.Effect)),
  update: fn(model, socket.Input(message)) -> socket.Next(model),
  open_worker: Option(runtime.WorkerOpener),
) -> Result(
  #(Sockets, supervision.ChildSpecification(static_supervisor.Supervisor)),
  ConfigError,
) {
  use subtree <- result.map(build_app_subtree(config, init, update, open_worker))
  // The subtree is a `Transient` child of the application's supervisor: a
  // graceful `beryl.stop` auto-shuts the subtree down with reason `shutdown`,
  // which a transient child treats as normal, so the parent does not restart
  // beryl. A genuine crash (subtree restart intensity exceeded) still gets
  // restarted by the parent.
  #(
    subtree.handle,
    supervision.supervisor(subtree.start_supervisor)
      |> supervision.restart(supervision.Transient),
  )
}

/// A validated, name-allocated app-side dispatch subtree that has not been
/// started yet.
///
/// `handle` is the stable, non-generic `Sockets` returned to callers before
/// startup. `start_supervisor` starts the nested beryl subtree; the generic
/// `init`/`update` closures are captured inside it, so `AppSubtree` itself
/// stays non-generic.
type AppSubtree {
  AppSubtree(
    handle: Sockets,
    start_supervisor: fn() ->
      Result(actor.Started(static_supervisor.Supervisor), actor.StartError),
  )
}

/// Validate the config, allocate the runtime and (optional) limiter names
/// once, and build the supervised subtree.
///
/// Names are allocated here so the returned `Sockets` handle is stable before
/// the subtree starts: the runtime is reached through its registered name and
/// the limiter through `connection_limit.from_name`, so the handle keeps
/// working across supervised runtime restarts. There is no unsupervised app
/// runtime — the runtime always runs under the nested beryl supervisor, with
/// the `init`/`update` closures captured in the child specification. A runtime
/// crash therefore restarts dispatch automatically (per-socket state is
/// dropped). The runtime child is `Transient` so a graceful `stop` is not
/// resurrected.
fn build_app_subtree(
  config: Config,
  init: fn(socket.ConnectInfo(message)) -> #(model, List(socket.Effect)),
  update: fn(model, socket.Input(message)) -> socket.Next(model),
  open_worker: Option(runtime.WorkerOpener),
) -> Result(AppSubtree, ConfigError) {
  use _ <- result.map(validate_config(config))
  warn_if_unprotected(config)

  let runtime_name = process.new_name("beryl_runtime")
  let supervisor_name = process.new_name("beryl_app_supervisor")
  let factory_name = process.new_name("beryl_socket_factory")
  let limiter_name = case
    connection_limit.enabled(
      config.max_connections_per_ip,
      config.max_connections,
      config.connection_rate_per_ip,
    )
  {
    True -> Some(process.new_name("beryl_connection_limiter"))
    False -> None
  }
  let limiter_child =
    option.map(limiter_name, fn(name) {
      connection_limit.supervised(
        config.max_connections_per_ip,
        config.max_connections,
        config.connection_rate_per_ip,
        config.connection_burst_per_ip,
        config.connection_queue_limits,
        name,
      )
    })

  let handle =
    Sockets(
      origin: process.self(),
      config: config,
      connection_limiter: option.map(limiter_name, connection_limit.from_name),
      app: app_handle(
        runtime_name,
        supervisor_name,
        process.named_subject(factory_name),
        internal.configured_logger(
          "beryl.runtime",
          internal_logging_config(config.logging),
        ),
        fn(spawn) {
          runtime.start_socket_child(factory: factory_name, spawn: spawn)
        },
      ),
    )

  AppSubtree(handle: handle, start_supervisor: fn() {
    app_supervisor.start(
      supervisor_name,
      stop_runtime(process.named_subject(runtime_name), _),
      fn() {
        child_spec_supervisor(
          config,
          runtime_name,
          factory_name,
          limiter_child,
          init,
          update,
          open_worker,
        )
      },
    )
  })
}

/// Start the nested beryl subtree: a one-for-one supervisor owning the socket
/// factory and the runtime, with the optional limiter supervisor as a sibling.
///
/// The socket factory is added first, so the runtime is asked to shut down
/// before it (children terminate in reverse start order). A graceful
/// `beryl.stop` therefore drains every socket actor through the router before
/// the factory tears the survivors down.
fn child_spec_supervisor(
  config: Config,
  runtime_name: process.Name(runtime.Message(message)),
  factory_name: process.Name(runtime.SocketFactoryMessage(message)),
  limiter_child: Option(
    supervision.ChildSpecification(static_supervisor.Supervisor),
  ),
  init: fn(socket.ConnectInfo(message)) -> #(model, List(socket.Effect)),
  update: fn(model, socket.Input(message)) -> socket.Next(model),
  open_worker: Option(runtime.WorkerOpener),
) -> Result(actor.Started(static_supervisor.Supervisor), actor.StartError) {
  // Socket actors are `Temporary` children of this factory: it owns their
  // process lifetime and forced shutdown, but never reconstructs the
  // connection state a stopped socket owned. A factory crash therefore takes
  // its whole socket population with it; the router's monitors sweep the
  // routing and presence state and close the transports, and the `Permanent`
  // factory restarts under the same name to accept new connections.
  let factory_child =
    runtime.socket_factory_child(
      config: config_to_runtime_config(config),
      init: init,
      update: update,
      open_worker: open_worker,
      router: runtime_name,
      name: factory_name,
    )
    |> supervision.restart(supervision.Permanent)

  let runtime_child =
    supervision.worker(fn() {
      runtime.start_named(
        config_to_runtime_config(config),
        name: runtime_name,
        pubsub: config.pubsub,
        init: init,
        update: update,
      )
    })
    |> supervision.restart(supervision.Transient)
    // The runtime is the subtree's significant child: a graceful stop (normal
    // termination) auto-shuts down the whole beryl subtree — including the
    // sibling limiter — while an abnormal crash is restarted in place under
    // the same name (dispatch resumes with fresh per-socket state).
    |> supervision.significant(True)

  let builder =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.restart_tolerance(intensity: 3, period: 5)
    |> static_supervisor.auto_shutdown(static_supervisor.AnySignificant)
    |> static_supervisor.add(factory_child)
    |> static_supervisor.add(runtime_child)

  let builder = case limiter_child {
    Some(child) -> static_supervisor.add(builder, child)
    None -> builder
  }

  static_supervisor.start(builder)
}

fn reserve_socket_start(
  name: process.Name(runtime.Message(message)),
  socket_id: String,
  seed: socket.ConnectSeed,
  logger: log.Logger,
  start: fn(work_queue.Queue(runtime.Message(message)), work_queue.Reservation) ->
    Bool,
) -> Bool {
  let reserved =
    work_queue.lookup(name)
    |> result.try(fn(queue) {
      work_queue.retain(queue, #(socket_id, seed))
      |> result.map(fn(reservation) { #(queue, reservation) })
    })
  case reserved {
    Ok(#(queue, reservation)) -> start(queue, reservation)
    Error(error) -> {
      logger
      |> log.warn("Socket admission rejected", [
        #("reason", overload.describe(error)),
      ])
      False
    }
  }
}

fn finish_socket_admission(
  queue: work_queue.Queue(runtime.Message(message)),
  reservation: work_queue.Reservation,
  child: process.Pid,
  logger: log.Logger,
  request: fn(atomic_token.Token, fn(Bool) -> Nil) -> runtime.Message(message),
) -> Bool {
  let admission = atomic_token.new()
  case
    work_queue.call_reserved(queue, reservation, 1000, request(admission, _))
  {
    Ok(admitted) -> admitted
    Error(overload.RequestTimedOut) ->
      case atomic_token.cancel(admission) {
        True -> {
          process.kill(child)
          False
        }
        False -> True
      }
    Error(error) -> {
      let reason = case error {
        overload.AdmissionRejected(reason) -> overload.describe(reason)
        overload.OwnerUnavailable -> "runtime owner exited"
        overload.RequestTimedOut -> "request timed out"
        overload.RequestInvalidTimeout(timeout) ->
          "invalid request timeout: " <> int.to_string(timeout) <> " ms"
      }
      logger
      |> log.warn("Socket admission failed", [#("reason", reason)])
      work_queue.release(queue, reservation)
      process.kill(child)
      False
    }
  }
}

/// Seal the generic runtime behind name-backed closures. Sends return
/// admission errors while the current owner is unavailable.
fn app_handle(
  name: process.Name(runtime.Message(message)),
  supervisor: process.Name(app_supervisor.Message),
  factory: Subject(runtime.SocketFactoryMessage(message)),
  logger: log.Logger,
  start_socket_actor: fn(runtime.SocketSpawn(message)) ->
    Result(actor.Started(runtime.Inbox(message)), actor.StartError),
) -> AppHandle {
  let origin = process.self()
  let subject = process.named_subject(name)
  AppHandle(
    admit_socket: fn(
      owner,
      socket_id,
      send,
      send_binary,
      socket_codec,
      seed,
      close,
    ) {
      let owner_matches = case local_subject_owner(origin, subject) {
        Ok(current_owner) -> current_owner == owner
        Error(Nil) -> False
      }
      use <- bool.guard(when: !owner_matches, return: False)

      use queue, reservation <- reserve_socket_start(
        name,
        socket_id,
        seed,
        logger,
      )
      // Reserve before starting a child; its initialiser binds orphan cleanup.
      case start_socket_actor(runtime.SocketSpawn(owner, queue, reservation)) {
        // nolint: thrown_away_error -- admission exposes only success or failure; actor start details are not part of this transport callback
        Error(_) -> {
          work_queue.release(queue, reservation)
          False
        }
        Ok(started) ->
          finish_socket_admission(
            queue,
            reservation,
            started.pid,
            logger,
            fn(admission, reply) {
              runtime.AdmitSocket(
                owner,
                socket_id,
                send,
                send_binary,
                socket_codec,
                seed,
                close,
                admission,
                reply,
                started.data.subject,
                started.pid,
                started.data.queue,
              )
            },
          )
      }
    },
    socket_disconnected: fn(socket_id) {
      case lookup_runtime(origin, name) {
        Ok(queue) -> work_queue.close_target(queue, socket_id)
        Error(error) ->
          logger
          |> log.debug("Socket disconnect target unavailable", [
            #("reason", overload.describe(error)),
          ])
      }
    },
    route_decoded: fn(socket_id, message) {
      send_runtime(origin, name, runtime.RouteDecoded(socket_id, message))
    },
    route_decoded_binary: fn(socket_id, message) {
      send_runtime(origin, name, runtime.RouteDecodedBinary(socket_id, message))
    },
    route_binary: fn(socket_id, data) {
      send_runtime(origin, name, runtime.HandleBinary(socket_id, data))
    },
    broadcast: fn(topic_name, event_name, payload, except) {
      // The runtime owns local and distributed fan-out so every sender uses
      // one ordered path and PubSub attribution always uses the runtime pid.
      send_runtime(
        origin,
        name,
        runtime.Broadcast(topic_name, event_name, payload, except),
      )
    },
    broadcast_local: fn(topic_name, event_name, payload) {
      send_runtime(
        origin,
        name,
        runtime.LocalBroadcast(topic_name, event_name, payload),
      )
    },
    stop: fn() {
      use <- bool.guard(
        when: !pubsub_native.is_local_pid(origin),
        return: internal.result_error(NotRunning),
      )
      request_runtime_stop(supervisor)
    },
    runtime_owner: fn() { local_subject_owner(origin, subject) },
    socket_factory_owner: fn() { local_subject_owner(origin, factory) },
    queue_snapshot: fn() {
      use queue <- result.try(lookup_runtime(origin, name))
      work_queue.snapshot(queue)
    },
    stats: fn() {
      case lookup_runtime(origin, name) {
        Error(error) -> Error(StatsAdmissionRejected(error))
        Ok(queue) ->
          case work_queue.call(queue, 1000, runtime.GetStats) {
            Ok(stats) -> Ok(stats)
            Error(overload.AdmissionRejected(error)) ->
              Error(StatsAdmissionRejected(error))
            Error(overload.RequestTimedOut) -> Error(StatsRequestTimedOut)
            Error(overload.OwnerUnavailable) -> Error(StatsRuntimeUnavailable)
            Error(overload.RequestInvalidTimeout(timeout)) ->
              Error(StatsInvalidTimeout(timeout))
          }
      }
    },
  )
}

fn local_subject_owner(
  origin: process.Pid,
  subject: Subject(message),
) -> Result(process.Pid, Nil) {
  use <- bool.guard(
    when: !pubsub_native.is_local_pid(origin),
    return: internal.result_error(Nil),
  )
  process.subject_owner(subject)
}

fn lookup_runtime(
  origin: process.Pid,
  name: process.Name(runtime.Message(message)),
) -> Result(work_queue.Queue(runtime.Message(message)), overload.AdmissionError) {
  use <- bool.guard(
    when: !pubsub_native.is_local_pid(origin),
    return: internal.result_error(overload.Unavailable),
  )
  work_queue.lookup(name)
}

// The caller owns the reply alias only for the callback's duration. Receive
// through a selector: process.receive requires a pid-owned subject.
@external(erlang, "beryl_ffi", "with_reply_subject")
fn with_reply_subject(action: fn(process.Subject(message)) -> value) -> value

// Record the intentional stop before asking the runtime to drain, so
// restart-intensity exhaustion remains distinguishable from shutdown.
fn request_runtime_stop(
  supervisor: process.Name(app_supervisor.Message),
) -> Result(Nil, StopError) {
  use finished <- with_reply_subject

  case app_supervisor.request_stop(supervisor, finished) {
    Ok(#(app_supervisor.StopRejected, _)) -> internal.result_error(NotRunning)
    Error(overload.AdmissionRejected(_)) | Error(overload.OwnerUnavailable) ->
      internal.result_error(NotRunning)
    Error(overload.RequestTimedOut) -> internal.result_error(StopTimeout)
    Error(overload.RequestInvalidTimeout(timeout)) ->
      internal.result_error(StopInvalidTimeout(timeout))
    Ok(#(app_supervisor.StopAccepted, owner)) -> {
      let monitor = process.monitor(owner)
      let selector = process.new_selector() |> process.select(finished)
      let completion = case process.selector_receive(selector, 5000) {
        Ok(app_supervisor.StopCompleted) ->
          await_down(monitor) |> result.replace_error(StopTimeout)
        Ok(app_supervisor.StopIncomplete) -> internal.result_error(StopTimeout)
        Error(Nil) -> internal.result_error(StopTimeout)
      }
      process.demonitor_process(monitor)
      completion
    }
  }
}

fn stop_runtime(
  subject: Subject(runtime.Message(message)),
  finished: Subject(app_supervisor.StopCompletion),
) -> Result(process.Monitor, Nil) {
  case endpoint.capture(subject) {
    Error(Nil) -> Error(Nil)
    Ok(#(subject, pid)) -> {
      let monitor = process.monitor(pid)
      process.send(subject, runtime.Stop(finished))
      Ok(monitor)
    }
  }
}

/// Reserve work on the current runtime owner, or return an admission error.
fn send_runtime(
  origin: process.Pid,
  name: process.Name(runtime.Message(message)),
  message: runtime.Message(message),
) -> Result(Nil, overload.AdmissionError) {
  use queue <- result.try(lookup_runtime(origin, name))
  work_queue.send(queue, message)
}

/// Returns the current PID of the runtime router actor, or `Error(Nil)` if
/// stopped or remote.
@internal
pub fn app_runtime_pid(sockets: Sockets) -> Result(process.Pid, Nil) {
  sockets.app.runtime_owner()
}

/// Returns the current PID of the connection-limiter actor, or `Error(Nil)` if
/// disabled, stopped, or remote.
@internal
pub fn app_limiter_pid(sockets: Sockets) -> Result(process.Pid, Nil) {
  use <- bool.guard(
    when: !is_local(sockets),
    return: internal.result_error(Nil),
  )
  app_limiter_owner(sockets.connection_limiter)
}

/// Returns `True` if `sockets` was created on the current BEAM node.
@internal
pub fn is_local(sockets: Sockets) -> Bool {
  pubsub_native.is_local_pid(sockets.origin)
}

/// Returns the current PID of the socket factory supervisor, or `Error(Nil)`
/// if stopped or remote.
@internal
pub fn app_socket_factory_pid(sockets: Sockets) -> Result(process.Pid, Nil) {
  sockets.app.socket_factory_owner()
}

fn config_to_runtime_config(config: Config) -> runtime.Config {
  runtime.Config(
    codec: config.codec,
    heartbeat_timeout_ms: config.heartbeat_timeout_ms,
    message_limits: optional_limits(config.message_rate, config.message_burst),
    join_limits: optional_limits(config.join_rate, config.join_burst),
    channel_limits: optional_limits(config.channel_rate, config.channel_burst),
    channel_limiter_max_keys_per_socket: config.channel_rate_max_keys_per_socket,
    topic_rates: list.map(config.topic_rates, fn(entry) {
      let #(pattern, limits) = entry
      #(topic.parse_pattern(pattern), limits)
    }),
    max_topic_length: config.max_topic_length,
    max_event_length: config.max_event_length,
    max_joined_topics_per_socket: config.max_joined_topics_per_socket,
    telemetry: config.telemetry,
    logging: internal_logging_config(config.logging),
    presence: config.presence,
    presence_op_timeout_ms: config.presence_op_timeout_ms,
    router_queue_limits: config.router_queue_limits,
    socket_queue_limits: config.socket_queue_limits,
    worker_queue_limits: config.worker_queue_limits,
    effect_limits: config.effect_limits,
  )
}

fn internal_logging_config(logging: LoggingConfig) -> internal.LoggingConfig {
  internal.LoggingConfig(
    level: case logging.level {
      DebugLevel -> log.Debug
      InfoLevel -> log.Info
      WarningLevel -> log.Warn
      ErrorLevel -> log.ErrorLevel
    },
    include_payloads: logging.include_payloads,
    payload_preview_bytes: logging.payload_preview_bytes,
  )
}

/// Constructs a `log.Logger` named `name` configured with `sockets`'s logging
/// settings.
@internal
pub fn configured_logger(sockets: Sockets, name: String) -> log.Logger {
  internal.configured_logger(name, configured_logging(sockets))
}

/// Returns the internal logging configuration stored in `sockets`.
@internal
pub fn configured_logging(sockets: Sockets) -> internal.LoggingConfig {
  internal_logging_config(sockets.config.logging)
}

// ─────────────────────────────────────────────────────────────────────────────
// Transport dispatch — forward the frame-level SPI in `beryl/transport` to the
// app runtime closures captured by `supervised`.
// ─────────────────────────────────────────────────────────────────────────────

/// Returns the internal `AppHandle` closure table for `sockets`.
@internal
pub fn app_dispatch(sockets: Sockets) -> AppHandle {
  sockets.app
}

/// Broadcast a message to all subscribers of a topic.
///
/// This function sends the message to all sockets subscribed to the topic.
/// When the system was started with PubSub, it also sends the broadcast to
/// subscribers on other nodes.
///
/// Returns `Error(overload.AdmissionError)` when the runtime router is
/// unavailable or its queue is full; the broadcast is not sent.
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import gleam/json
///
/// case
///   beryl.broadcast(
///     sockets,
///     "room:lobby",
///     "announcement",
///     json.object([#("text", json.string("Server restarting soon"))]),
///   )
/// {
///   Ok(Nil) -> Nil
///   // The router is unavailable or overloaded: retry later or drop it.
///   Error(_admission_error) -> Nil
/// }
/// ```
pub fn broadcast(
  sockets: Sockets,
  topic_name: String,
  event: String,
  payload: json.Json,
) -> Result(Nil, overload.AdmissionError) {
  sockets.app.broadcast(topic_name, event, payload, None)
}

/// Broadcast a Phoenix-compatible `presence_diff` event for a topic.
///
/// This encodes the topic's joins and leaves with
/// `beryl/presence/wire.encode_diff` as:
///
/// ```json
/// {
///   "joins": { "user:1": { "metas": [{ "status": "online" }] } },
///   "leaves": { "user:2": { "metas": [{ "status": "offline" }] } }
/// }
/// ```
///
/// Honors `presence.diff_scope`: application-mutation and explicitly constructed
/// `Cluster` diffs use the same distributed semantics as `broadcast`.
/// `LocalNode` diffs from replication, failure detection, and recovery reach
/// only local socket subscribers, including other local runtimes in the same
/// PubSub scope. They must not change healthy clients on another node.
///
/// Pass the original diff from `presence.with_on_diff`. Encoding or rebuilding
/// the diff before an unconditional `broadcast` loses this routing metadata.
pub fn broadcast_presence_diff(
  sockets: Sockets,
  topic_name: String,
  diff: Diff,
) -> Result(Nil, overload.AdmissionError) {
  let payload = presence_wire.encode_diff(diff, topic_name)
  case presence.diff_scope(diff) {
    presence.Cluster -> broadcast(sockets, topic_name, "presence_diff", payload)
    presence.LocalNode ->
      sockets.app.broadcast_local(topic_name, "presence_diff", payload)
  }
}

/// Broadcast a message to all subscribers except one socket.
///
/// Useful for broadcasting a message to everyone except the sender.
/// When PubSub is configured, the excluded socket ID is preserved across
/// nodes so clustered deployments do not echo the event back to that
/// socket on another node.
///
/// Returns `Error(overload.AdmissionError)` when the runtime router is
/// unavailable or its queue is full; the broadcast is not sent.
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import gleam/json
///
/// let assert Ok(Nil) =
///   beryl.broadcast_from(
///     sockets,
///     sender_socket_id,
///     "room:lobby",
///     "typing",
///     json.object([#("user", json.string("alice"))]),
///   )
/// ```
pub fn broadcast_from(
  sockets: Sockets,
  except_socket_id: String,
  topic_name: String,
  event: String,
  payload: json.Json,
) -> Result(Nil, overload.AdmissionError) {
  sockets.app.broadcast(topic_name, event, payload, Some(except_socket_id))
}
