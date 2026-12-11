//// Core configuration, supervision, and broadcasting entry point for `beryl`.
////
//// Configure a runtime with `config(wire.phoenix_codec())` and `with_*`
//// builders, then start it under your application's supervisor with either
//// `supervised` (raw app dispatch with one typed model per socket) or
//// `beryl/channel.supervised` (per-topic typed channel handlers). Pass the
//// returned `Sockets` handle to a transport adapter (`beryl_ewe`,
//// `beryl_mist`, or `beryl/transport/server`) and to `broadcast`,
//// `broadcast_from`, `broadcast_presence_diff`, or `stop`.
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
////   let _ =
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

/// Minimum severity emitted by `beryl`'s internal loggers.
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

/// Opaque structured logging settings for `beryl` runtime and transport
/// components.
///
/// Construct with `logging_config` and adjust with
/// `with_payload_preview_graphemes`.
pub opaque type LoggingConfig {
  LoggingConfig(
    level: LogLevel,
    include_payloads: Bool,
    payload_preview_bytes: Int,
  )
}

/// Opaque runtime configuration for `beryl`.
///
/// Construct with `config(codec)` and customize with `with_*` builders.
/// Validate explicitly with `validate_config` or automatically during
/// `supervised` / `beryl/channel.supervised`.
pub opaque type Config {
  Config(
    codec: codec.Codec,
    heartbeat_timeout_ms: Int,
    max_connections_per_ip: Int,
    max_connections: Int,
    connection_rate_per_ip: Int,
    connection_burst_per_ip: Int,
    pubsub: Option(Pubsub(json.Json)),
    frame_rate: Int,
    frame_burst: Int,
    message_rate: Int,
    message_burst: Int,
    join_rate: Int,
    join_burst: Int,
    channel_rate: Int,
    channel_burst: Int,
    channel_rate_max_keys_per_socket: Int,
    max_topic_length: Int,
    max_event_length: Int,
    max_inbound_frame_bytes: Int,
    max_joined_topics_per_socket: Int,
    telemetry: Bool,
    logging: LoggingConfig,
    topic_rates: List(#(String, Option(rate_limit.RateLimitConfig))),
    presence: Option(presence.Presence),
    presence_op_timeout_ms: Int,
    router_queue_limits: overload.Limits,
    connection_queue_limits: overload.Limits,
    socket_queue_limits: overload.Limits,
    worker_queue_limits: overload.Limits,
    effect_limits: overload.Limits,
  )
}

/// Builds a `LoggingConfig` with `level`, `include_payloads`, and a default
/// preview limit of `200` grapheme clusters.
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

/// Overrides the admission queue limits for the central runtime router actor.
pub fn with_router_queue_limits(
  config: Config,
  limits: overload.Limits,
) -> Config {
  Config(..config, router_queue_limits: limits)
}

/// Overrides the admission queue limits for the connection-limiter actor.
pub fn with_connection_queue_limits(
  config: Config,
  limits: overload.Limits,
) -> Config {
  Config(..config, connection_queue_limits: limits)
}

/// Overrides the admission queue limits for each per-socket actor.
pub fn with_socket_queue_limits(
  config: Config,
  limits: overload.Limits,
) -> Config {
  Config(..config, socket_queue_limits: limits)
}

/// Overrides the admission queue limits for each per-topic worker (`beryl/channel`).
pub fn with_worker_queue_limits(
  config: Config,
  limits: overload.Limits,
) -> Config {
  Config(..config, worker_queue_limits: limits)
}

/// Overrides the admission limits applied to effect execution per socket.
pub fn with_effect_limits(config: Config, limits: overload.Limits) -> Config {
  Config(..config, effect_limits: limits)
}

/// Appends a per-socket message rate override for topics matching `pattern`.
///
/// Setting `rate <= 0` explicitly disables channel rate limiting for topics
/// matching `pattern`. Patterns are evaluated in registration order and
/// validated by `validate_config`.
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

/// Attaches a `Pubsub(json.Json)` handle so broadcasts replicate across
/// connected BEAM nodes.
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

/// Overrides the asynchronous presence operation timeout in milliseconds (used
/// for tests).
@internal
pub fn with_presence_op_timeout(config: Config, timeout_ms: Int) -> Config {
  Config(..config, presence_op_timeout_ms: timeout_ms)
}

/// Enables `:telemetry` event emission across the runtime, queues, and
/// transports built from this `Config`.
pub fn with_telemetry(config: Config) -> Config {
  Config(..config, telemetry: True)
}

/// Sets the client heartbeat timeout in milliseconds (minimum `2`).
///
/// Sockets that fail to send a heartbeat within this window are closed with
/// `socket.HeartbeatTimeout`.
pub fn with_heartbeat(
  config: Config,
  timeout_milliseconds timeout_milliseconds: Int,
) -> Config {
  Config(..config, heartbeat_timeout_ms: timeout_milliseconds)
}

/// Sets the maximum number of simultaneous WebSocket connections allowed per
/// client IP (`0` disables the per-IP cap; negative values fail validation).
///
/// Enabling a positive limit requires the transport to resolve a client IP on
/// upgrade.
pub fn with_max_connections_per_ip(
  config: Config,
  max_connections max_connections: Int,
) -> Config {
  Config(..config, max_connections_per_ip: max_connections)
}

/// Sets the per-IP connection-attempt token bucket (`rate` per second, `burst`
/// extra tokens).
///
/// Setting `rate <= 0` disables the per-IP rate limit. Enabling a positive
/// rate requires the transport to resolve a client IP on upgrade.
pub fn with_connection_rate_per_ip(
  config: Config,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(..config, connection_rate_per_ip: rate, connection_burst_per_ip: burst)
}

/// Sets the global maximum number of simultaneous WebSocket connections across
/// all IPs (`0` disables the global cap; negative values fail validation).
pub fn with_max_connections(
  config: Config,
  max_connections max_connections: Int,
) -> Config {
  Config(..config, max_connections: max_connections)
}

/// Sets the structured `LoggingConfig` used by the runtime and transport
/// components.
pub fn with_logging(config: Config, logging: LoggingConfig) -> Config {
  Config(..config, logging: logging)
}

/// Sets the maximum number of grapheme clusters included in logged payload
/// previews when `include_payloads` is `True` (negative values clamp to `0`).
pub fn with_payload_preview_graphemes(
  logging: LoggingConfig,
  graphemes graphemes: Int,
) -> LoggingConfig {
  LoggingConfig(..logging, payload_preview_bytes: int.max(graphemes, 0))
}

// nolint: unused_exports -- deprecated compatibility API; tested through its Erlang export
/// Deprecated alias for `with_payload_preview_graphemes`.
@deprecated("Use with_payload_preview_graphemes(graphemes:) instead; the limit counts grapheme clusters, not bytes.")
pub fn with_payload_preview_bytes(
  logging: LoggingConfig,
  bytes bytes: Int,
) -> LoggingConfig {
  with_payload_preview_graphemes(logging, graphemes: bytes)
}

/// Sets the per-connection inbound WebSocket frame rate limit (`rate` frames
/// per second, `burst` extra frames; `rate <= 0` disables).
pub fn with_frame_rate(
  config: Config,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(..config, frame_rate: rate, frame_burst: burst)
}

/// Sets the per-socket decoded message rate limit (`rate` messages per second,
/// `burst` extra messages; `rate <= 0` disables).
pub fn with_message_rate(
  config: Config,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(..config, message_rate: rate, message_burst: burst)
}

/// Sets the per-socket channel join rate limit (`rate` joins per second,
/// `burst` extra joins; `rate <= 0` disables).
pub fn with_join_rate(
  config: Config,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(..config, join_rate: rate, join_burst: burst)
}

/// Sets the default per-socket, per-topic message rate limit (`rate` messages
/// per second, `burst` extra messages; `rate <= 0` disables).
pub fn with_channel_rate(
  config: Config,
  per_second rate: Int,
  burst burst: Int,
) -> Config {
  Config(..config, channel_rate: rate, channel_burst: burst)
}

/// Sets the maximum number of per-topic rate-limiter buckets tracked per
/// socket (`default: 1000`).
pub fn with_channel_rate_max_keys_per_socket(
  config: Config,
  max_keys max_keys: Int,
) -> Config {
  Config(..config, channel_rate_max_keys_per_socket: max_keys)
}

/// Sets the maximum allowed topic name length in bytes (`default: 256`).
pub fn with_max_topic_length(
  config: Config,
  max_length max_length: Int,
) -> Config {
  Config(..config, max_topic_length: max_length)
}

/// Sets the maximum allowed event name length in bytes (`default: 64`).
pub fn with_max_event_length(
  config: Config,
  max_length max_length: Int,
) -> Config {
  Config(..config, max_event_length: max_length)
}

/// Sets the maximum allowed inbound WebSocket frame size in bytes
/// (`default: 1_048_576`; `<= 0` disables the transport size cap).
pub fn with_max_inbound_frame_bytes(
  config: Config,
  max_bytes max_bytes: Int,
) -> Config {
  Config(..config, max_inbound_frame_bytes: max_bytes)
}

/// Sets the maximum number of simultaneously joined topics allowed per socket
/// (`default: 1000`).
pub fn with_max_joined_topics_per_socket(
  config: Config,
  max_topics max_topics: Int,
) -> Config {
  Config(..config, max_joined_topics_per_socket: max_topics)
}

/// Logs a warning when all connection and rate limits in `config` are disabled.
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

fn optional_limits(
  rate: Int,
  burst: Int,
) -> Option(rate_limit.RateLimitConfig) {
  use <- bool.guard(when: rate <= 0, return: None)
  Some(rate_limit.config(per_second: rate, burst: burst))
}

/// Returns the optional per-connection frame rate limit configured on `sockets`.
@internal
pub fn frame_limits(sockets: Sockets) -> Option(rate_limit.RateLimitConfig) {
  optional_limits(sockets.config.frame_rate, sockets.config.frame_burst)
}

/// Opaque handle to a supervised `beryl` runtime.
///
/// Captures the application's typed callbacks in monomorphic closures so
/// transports (`beryl_ewe`, `beryl_mist`, `beryl/transport/server`) and
/// callers of `broadcast`, `broadcast_from`, `broadcast_presence_diff`,
/// `beryl/snapshot`, and `stop` do not need the application's `model` or
/// `message` type parameters.
pub opaque type Sockets {
  Sockets(
    origin: process.Pid,
    config: Config,
    connection_limiter: Option(connection_limit.ConnectionLimiter),
    app: AppHandle,
  )
}

/// Package-internal closure table bridging `Sockets` to the typed runtime
/// processes without exposing `model` or `message` type parameters.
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
    runtime_owner: fn() -> Result(process.Pid, Nil),
    socket_factory_owner: fn() -> Result(process.Pid, Nil),
    stats: fn() -> Result(runtime.StatsSnapshot, StatsError),
    queue_snapshot: fn() -> Result(overload.Occupancy, overload.AdmissionError),
  )
}

/// Package-internal errors returned when querying runtime stats for
/// `beryl/snapshot`.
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

/// Validation errors returned by `validate_config` and `supervised`.
pub type ConfigError {
  /// `heartbeat_timeout_ms` was below `minimum` (`2`).
  HeartbeatTimeoutTooLow(minimum: Int)
  /// A connection limit was negative.
  NegativeConnectionLimit(limit: ConnectionLimit, value: Int)
  /// Protocol-level limits failed `beryl_protocol.validate_config`.
  InvalidProtocolConfig(reason: protocol.Error)
  /// A configured rate limit exceeded `maximum` (`1_000_000_000` per second).
  RateLimitTooHigh(maximum: Int)
  /// A positive rate limit was paired with a negative `burst`.
  InvalidRateLimitBurst(burst: Int)
  /// A topic rate override used an invalid topic pattern.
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

/// Errors returned by `stop`.
pub type StopError {
  /// The runtime supervisor was not running, already stopped, or belongs to
  /// another BEAM node.
  NotRunning
  /// The runtime did not finish draining and exit within 5000 ms.
  StopTimeout
  /// The stop request failed due to an invalid timeout value.
  StopInvalidTimeout(timeout_milliseconds: Int)
}

/// Validates all limits, protocol settings, rate limits, and topic patterns in
/// `config`.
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

/// Gracefully stops the supervised runtime subtree backing `sockets` and waits
/// up to 5000 ms for it to terminate.
///
/// The subtree runs as a `Transient` child so an intentional `stop` does not
/// trigger a parent supervisor restart. Returns `Error(NotRunning)` if already
/// stopped or called from another node, or `Error(StopTimeout)` if shutdown
/// does not finish in time.
pub fn stop(sockets: Sockets) -> Result(Nil, StopError) {
  sockets.app.stop()
}

fn app_limiter_owner(
  connection_limiter: Option(connection_limit.ConnectionLimiter),
) -> Result(process.Pid, Nil) {
  case connection_limiter {
    Some(limiter) -> connection_limit.pid(limiter)
    None -> Error(Nil)
  }
}

fn await_down(monitor: process.Monitor) -> Result(Nil, Nil) {
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_down) { Nil })
  process.selector_receive(selector, 5000)
}

/// Validates `config` and builds a supervised app-dispatch runtime returning
/// `#(Sockets, ChildSpecification)`.
///
/// Each admitted WebSocket runs `init` once with `socket.ConnectInfo(message)`
/// to create its initial `model` and startup effects, then handles subsequent
/// `socket.Input(message)` events through `update`. Add the returned
/// `ChildSpecification` to your application supervisor before accepting
/// transport connections.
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
/// let _started =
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

/// Validates `config` and builds a supervised per-topic worker runtime used by
/// `beryl/channel.supervised`.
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

type AppSubtree {
  AppSubtree(
    handle: Sockets,
    start_supervisor: fn() ->
      Result(actor.Started(static_supervisor.Supervisor), actor.StartError),
  )
}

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

/// Broadcasts `event` with `payload` to every socket joined to `topic_name`,
/// locally and across PubSub when configured.
///
/// Returns `Error(overload.AdmissionError)` if the runtime router queue is
/// unavailable or overloaded.
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import gleam/json
///
/// let _ =
///   beryl.broadcast(
///     sockets,
///     "room:lobby",
///     "announcement",
///     json.object([#("text", json.string("Server restarting soon"))]),
///   )
/// ```
pub fn broadcast(
  sockets: Sockets,
  topic_name: String,
  event: String,
  payload: json.Json,
) -> Result(Nil, overload.AdmissionError) {
  sockets.app.broadcast(topic_name, event, payload, None)
}

/// Encodes `diff` for `topic_name` with `beryl/presence/wire.encode_diff` and
/// broadcasts a `"presence_diff"` event.
///
/// Respects `presence.diff_scope(diff)`: `Cluster` diffs broadcast across the
/// cluster (if PubSub is configured), whereas `LocalNode` diffs deliver only
/// to sockets on this node to prevent cross-node rebroadcast loops.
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

/// Broadcasts `event` with `payload` to every socket joined to `topic_name`
/// except `except_socket_id`, locally and across PubSub when configured.
///
/// Returns `Error(overload.AdmissionError)` if the runtime router queue is
/// unavailable or overloaded.
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import gleam/json
///
/// let _ =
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
