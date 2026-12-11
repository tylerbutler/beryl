//// Shared HTTP upgrade, WebSocket connection lifecycle, outbound budget, and
//// inbound frame pipeline for `beryl` transport adapters.
////
//// Transport packages (`beryl_ewe`, `beryl_mist`, or custom servers) integrate
//// through five steps:
//// 1. Configure path, origin policy, `on_connect`, client IP extraction, and
////    outbound limits with `default_config` and `with_*`.
//// 2. Admit HTTP upgrades with `upgrade` (or `handler`).
//// 3. Initialize each upgraded connection process with `connect_seed` and
////    `init_connection`, selecting on the returned `Selector(SendRequest)`.
//// 4. Forward inbound frames to `handle_text_frame` and `handle_binary_frame`,
////    and report each outbound write result to `finish_outbound_write`.
//// 5. Call `close_connection` when the WebSocket process closes.

import beryl.{type Sockets}
import beryl/internal
import beryl/log
import beryl/outbound_budget
import beryl/overload
import beryl/rate_limit
import beryl/socket.{type ConnectSeed}
import beryl/transport.{type ConnectionPermit}
import beryl/transport/origin.{type OriginPolicy}
import beryl/wire/codec.{type Codec}
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/erlang/process.{type Selector}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

// --- Transport configuration ---

const default_max_outbound_frames = 256

const default_max_outbound_bytes = 1_048_576

const largest_max_outbound_frames = 8_388_607

const largest_max_outbound_bytes = 1_099_511_627_775

/// Opaque configuration for a WebSocket transport adapter handling requests
/// with body type `body`.
///
/// Construct with `default_config` and customize with `with_*` builders.
pub opaque type TransportConfig(body) {
  TransportConfig(
    path: String,
    on_connect: Option(
      fn(Request(body)) -> Result(List(#(String, String)), ConnectError),
    ),
    client_ip_extractor: Option(
      fn(Request(body), Result(String, Nil)) -> Result(String, ClientIpError),
    ),
    origin_policy: OriginPolicy,
    max_outbound_frames: Int,
    max_outbound_bytes: Int,
  )
}

/// Error returned by an `on_connect` callback to refuse a WebSocket upgrade
/// with HTTP `403`.
pub type ConnectError {
  /// The upgrade request was rejected by application authentication or
  /// authorization logic.
  ConnectRejected
}

/// Errors returned by a custom `client_ip_extractor`.
pub type ClientIpError {
  /// No client IP address was available for the connection.
  ClientIpUnavailable
  /// Extracting or parsing the client IP address failed.
  ClientIpExtractionFailed
}

/// Validation errors returned by `with_outbound_limits`.
pub type OutboundConfigError {
  /// `max_frames` was less than `1`.
  InvalidMaxOutboundFrames
  /// `max_bytes` was less than `1`.
  InvalidMaxOutboundBytes
  /// `max_frames` exceeded `8_388_607`.
  MaxOutboundFramesTooLarge
  /// `max_bytes` exceeded `1_099_511_627_775`.
  MaxOutboundBytesTooLarge
}

/// Error returned by a transport's `force_close` callback when closing the
/// underlying socket fails.
pub type ForceCloseError {
  /// Closing the underlying transport socket failed with `reason`.
  ForceCloseFailed(
    /// Human-readable description of the socket close failure.
    reason: String,
  )
}

/// Error passed to `finish_outbound_write` when sending an outbound WebSocket
/// frame fails.
pub type WriteError {
  /// Writing the frame to the underlying WebSocket connection failed.
  WriteFailed(reason: String)
}

/// Returns the default `TransportConfig` for WebSocket upgrades on `path`.
///
/// Normalizes `path` by collapsing empty segments with a leading `"/"` (for
/// example `"socket/"` becomes `"/socket"` and `""` becomes `"/"`).
///
/// Defaults:
/// - `origin_policy`: `origin.SameAuthority`
/// - `on_connect`: `None`
/// - `client_ip_extractor`: `None`
/// - `max_outbound_frames`: `256`
/// - `max_outbound_bytes`: `1_048_576` (1 MiB)
///
/// ## Examples
///
/// ```gleam
/// import beryl/transport/server
///
/// let _config =
///   server.default_config("/socket/websocket")
///   |> server.with_allowed_origins(["https://app.example.com"])
/// ```
pub fn default_config(path: String) -> TransportConfig(body) {
  TransportConfig(
    path: normalize_path(path),
    on_connect: None,
    client_ip_extractor: None,
    origin_policy: origin.SameAuthority,
    max_outbound_frames: default_max_outbound_frames,
    max_outbound_bytes: default_max_outbound_bytes,
  )
}

fn normalize_path(path: String) -> String {
  "/"
  <> {
    string.split(path, "/")
    |> list.filter(fn(segment) { segment != "" })
    |> string.join("/")
  }
}

/// Configures an authentication/authorization callback executed during
/// `upgrade` after origin, version, client IP, and connection-limit checks
/// succeed.
///
/// Key/value pairs returned in `Ok(metadata)` become `ConnectSeed.metadata` in
/// the socket's `ConnectInfo`. Returning `Error(ConnectRejected)` releases the
/// acquired connection permit and rejects the upgrade with HTTP `403`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/transport/server
/// import gleam/http/request
///
/// let _authed_config =
///   server.default_config("/socket/websocket")
///   |> server.with_on_connect(fn(req) {
///     case request.get_header(req, "authorization") {
///       Ok(token) -> Ok([#("token", token)])
///       Error(Nil) -> Error(server.ConnectRejected)
///     }
///   })
/// ```
pub fn with_on_connect(
  config: TransportConfig(body),
  callback: fn(Request(body)) -> Result(List(#(String, String)), ConnectError),
) -> TransportConfig(body) {
  TransportConfig(..config, on_connect: Some(callback))
}

/// Configures a custom client IP extractor for per-IP connection limiting.
///
/// Receives the HTTP `Request` and the transport's raw peer IP lookup result.
/// Returning `Ok("")` or `Ok("unknown")` is treated as
/// `Error(ClientIpExtractionFailed)`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/transport/server
/// import gleam/http/request
///
/// let _proxied_config =
///   server.default_config("/socket/websocket")
///   |> server.with_client_ip_extractor(fn(req, peer) {
///     case request.get_header(req, "x-forwarded-for"), peer {
///       Ok(forwarded), _ -> Ok(forwarded)
///       Error(Nil), Ok(ip) -> Ok(ip)
///       Error(Nil), Error(Nil) -> Error(server.ClientIpUnavailable)
///     }
///   })
/// ```
pub fn with_client_ip_extractor(
  config: TransportConfig(body),
  extract: fn(Request(body), Result(String, Nil)) ->
    Result(String, ClientIpError),
) -> TransportConfig(body) {
  TransportConfig(..config, client_ip_extractor: Some(extract))
}

// nolint: unused_exports -- transport SPI, consumed by transport packages such as beryl_mist
/// Sets the upgrade `OriginPolicy` to `origin.AllowList(origins)`.
pub fn with_allowed_origins(
  config: TransportConfig(body),
  origins: List(String),
) -> TransportConfig(body) {
  TransportConfig(..config, origin_policy: origin.AllowList(origins))
}

// nolint: unused_exports -- transport SPI, consumed by transport packages such as beryl_mist
/// Sets the upgrade `OriginPolicy` to `origin.AllowAll`.
pub fn with_allow_all_origins(
  config: TransportConfig(body),
) -> TransportConfig(body) {
  TransportConfig(..config, origin_policy: origin.AllowAll)
}

/// Validates and sets per-connection outbound queue limits on `config`.
///
/// Valid ranges:
/// - `max_frames`: `1` through `8_388_607`
/// - `max_bytes`: `1` through `1_099_511_627_775`
///
/// When a connection exceeds either limit, `beryl` force-closes the socket to
/// protect memory against stalled clients.
///
/// ## Examples
///
/// ```gleam
/// import beryl/transport/server
///
/// let assert Ok(_limited_config) =
///   server.default_config("/socket/websocket")
///   |> server.with_outbound_limits(max_frames: 512, max_bytes: 2_097_152)
/// ```
pub fn with_outbound_limits(
  config: TransportConfig(body),
  max_frames max_frames: Int,
  max_bytes max_bytes: Int,
) -> Result(TransportConfig(body), OutboundConfigError) {
  case
    max_frames < 1,
    max_bytes < 1,
    max_frames > largest_max_outbound_frames,
    max_bytes > largest_max_outbound_bytes
  {
    True, _, _, _ -> Error(InvalidMaxOutboundFrames)
    _, True, _, _ -> Error(InvalidMaxOutboundBytes)
    _, _, True, _ -> Error(MaxOutboundFramesTooLarge)
    _, _, _, True -> Error(MaxOutboundBytesTooLarge)
    False, False, False, False ->
      Ok(
        TransportConfig(
          ..config,
          max_outbound_frames: max_frames,
          max_outbound_bytes: max_bytes,
        ),
      )
  }
}

// --- Upgrade admission pipeline ---

// nolint: unused_exports -- transport SPI, consumed by transport packages such as beryl_mist
/// Returns `True` if `request` includes an `Upgrade: websocket` header
/// (case-insensitive).
pub fn is_websocket_request(request: Request(body)) -> Bool {
  case request.get_header(request, "upgrade") {
    Ok(value) -> string.lowercase(value) == "websocket"
    Error(Nil) -> False
  }
}

/// Runs the shared WebSocket upgrade admission pipeline for `request`.
///
/// Compares the normalized request path against `config`'s path and calls
/// `next()` when they differ. On a matching path, evaluates checks in order:
/// 1. `OriginPolicy` (rejects with `403`)
/// 2. Protocol `vsn` query parameter (rejects with `403`)
/// 3. Client IP resolution when required by `sockets` (rejects with `403`;
///    falls back to `"unknown"` when per-IP limits are not active)
/// 4. Connection slot acquisition (rejects with `429`)
/// 5. `on_connect` callback (rejects with `403` and releases the slot)
/// 6. `accept(metadata, permit)` (releases the slot and records
///    `HandshakeFailed` if the returned response status is `>= 400`)
pub fn upgrade(
  request request: Request(body),
  sockets sockets: Sockets,
  config config: TransportConfig(body),
  telemetry telemetry: transport.Telemetry,
  request_ip request_ip: fn(Request(body)) -> Result(String, Nil),
  reject reject: fn(Int) -> Response(response_body),
  accept accept: fn(List(#(String, String)), ConnectionPermit) ->
    Response(response_body),
  next next: fn() -> Response(response_body),
) -> Response(response_body) {
  let path = "/" <> string.join(request.path_segments(request), "/")

  case path == config.path {
    False -> next()
    True ->
      handle_matched_upgrade(
        request,
        sockets,
        config,
        telemetry,
        request_ip,
        reject,
        accept,
      )
  }
}

// nolint: unused_exports -- transport SPI, consumed by sibling transports
/// Builds an HTTP request handler that dispatches requests passing
/// `is_websocket_request` to `upgrade` and all other requests to
/// `http_fallback`.
pub fn handler(
  upgrade upgrade: fn(Request(body), fn() -> Response(response_body)) ->
    Response(response_body),
  http_fallback http_fallback: fn(Request(body)) -> Response(response_body),
) -> fn(Request(body)) -> Response(response_body) {
  fn(request) {
    case is_websocket_request(request) {
      True -> upgrade(request, fn() { http_fallback(request) })
      False -> http_fallback(request)
    }
  }
}

fn handle_matched_upgrade(
  request: Request(body),
  sockets: Sockets,
  config: TransportConfig(body),
  telemetry: transport.Telemetry,
  request_ip: fn(Request(body)) -> Result(String, Nil),
  reject: fn(Int) -> Response(response_body),
  accept: fn(List(#(String, String)), ConnectionPermit) ->
    Response(response_body),
) -> Response(response_body) {
  let started_at = transport.telemetry_start(telemetry)
  use <- bool.lazy_guard(
    when: !request_origin_allowed(request, config.origin_policy),
    return: fn() {
      reject_upgrade(
        reject,
        telemetry,
        started_at,
        transport.OriginRejected,
        403,
      )
    },
  )
  use <- bool.lazy_guard(
    when: !request_version_supported(request),
    return: fn() {
      reject_upgrade(
        reject,
        telemetry,
        started_at,
        transport.VersionRejected,
        403,
      )
    },
  )
  let client_ip = resolve_client_ip(request, config, request_ip)
  case client_ip, beryl.client_ip_required(sockets) {
    Error(error), True -> {
      let outcome = case error {
        ClientIpUnavailable -> transport.ClientIpUnavailable
        ClientIpExtractionFailed -> transport.ClientIpExtractionFailed
      }
      reject_upgrade(reject, telemetry, started_at, outcome, 403)
    }
    resolved, _ ->
      admit_client_ip(
        request,
        sockets,
        config,
        result.unwrap(resolved, "unknown"),
        telemetry,
        started_at,
        reject,
        accept,
      )
  }
}

fn admit_client_ip(
  request: Request(body),
  sockets: Sockets,
  config: TransportConfig(body),
  client_ip: String,
  telemetry: transport.Telemetry,
  started_at: Int,
  reject: fn(Int) -> Response(response_body),
  accept: fn(List(#(String, String)), ConnectionPermit) ->
    Response(response_body),
) -> Response(response_body) {
  case transport.acquire_connection_slot(sockets, client_ip) {
    Error(Nil) ->
      reject_upgrade(
        reject,
        telemetry,
        started_at,
        transport.CapacityRejected,
        429,
      )
    Ok(connection_permit) ->
      run_on_connect(
        request,
        config,
        connection_permit,
        telemetry,
        started_at,
        reject,
        accept,
      )
  }
}

fn resolve_client_ip(
  request: Request(body),
  config: TransportConfig(body),
  request_ip: fn(Request(body)) -> Result(String, Nil),
) -> Result(String, ClientIpError) {
  let peer = request_ip(request)
  case config.client_ip_extractor {
    None ->
      case peer {
        Ok(ip) if ip != "" && ip != "unknown" -> Ok(ip)
        Ok(_) | Error(Nil) -> Error(ClientIpUnavailable)
      }
    Some(extract) ->
      case extract(request, peer) {
        Ok(ip) if ip != "" && ip != "unknown" -> Ok(ip)
        Ok(_) -> Error(ClientIpExtractionFailed)
        Error(error) -> Error(error)
      }
  }
}

fn reject_upgrade(
  reject: fn(Int) -> Response(response_body),
  telemetry: transport.Telemetry,
  started_at: Int,
  outcome: transport.UpgradeOutcome,
  status: Int,
) -> Response(response_body) {
  transport.telemetry_upgrade_stop(telemetry, started_at, outcome)
  reject(status)
}

fn run_on_connect(
  request: Request(body),
  config: TransportConfig(body),
  connection_permit: ConnectionPermit,
  telemetry: transport.Telemetry,
  started_at: Int,
  reject: fn(Int) -> Response(response_body),
  accept: fn(List(#(String, String)), ConnectionPermit) ->
    Response(response_body),
) -> Response(response_body) {
  case config.on_connect {
    Some(callback) ->
      case callback(request) {
        Ok(metadata) ->
          accept(metadata, connection_permit)
          |> finish_upgrade(connection_permit, telemetry, started_at)
        Error(ConnectRejected) -> {
          transport.release_connection_slot(connection_permit)
          reject_upgrade(
            reject,
            telemetry,
            started_at,
            transport.AuthenticationRejected,
            403,
          )
        }
      }
    None ->
      accept([], connection_permit)
      |> finish_upgrade(connection_permit, telemetry, started_at)
  }
}

fn request_origin_allowed(
  request: Request(body),
  policy: OriginPolicy,
) -> Bool {
  origin.allowed(
    policy: policy,
    origin: request.get_header(request, "origin") |> option.from_result,
    host: request.get_header(request, "host") |> option.from_result,
  )
}

fn request_version_supported(request: Request(body)) -> Bool {
  case request.get_query(request) {
    Ok(parameters) ->
      origin.version_supported(
        version: list.key_find(parameters, "vsn") |> option.from_result,
      )
    Error(Nil) -> True
  }
}

fn finish_upgrade(
  response: Response(response_body),
  connection_permit: ConnectionPermit,
  telemetry: transport.Telemetry,
  started_at: Int,
) -> Response(response_body) {
  case response.status >= 400 {
    True -> {
      transport.release_connection_slot(connection_permit)
      transport.telemetry_upgrade_stop(
        telemetry,
        started_at,
        transport.HandshakeFailed,
      )
    }
    False ->
      transport.telemetry_upgrade_stop(
        telemetry,
        started_at,
        transport.UpgradeSucceeded,
      )
  }
  response
}

// --- Connection lifecycle ---

@external(erlang, "binary", "referenced_byte_size")
fn retained_bytes(data: BitArray) -> Int

/// Outbound commands delivered to the WebSocket connection process via the
/// `Selector(SendRequest)` returned by `init_connection`.
pub type SendRequest {
  /// Write a UTF-8 text WebSocket frame and pass `bytes` unchanged to
  /// `finish_outbound_write` after writing.
  SendText(
    /// Encoded UTF-8 text frame.
    String,
    /// Outbound byte reservation to release in `finish_outbound_write`.
    bytes: Int,
  )
  /// Write a binary WebSocket frame and pass `bytes` unchanged to
  /// `finish_outbound_write` after writing.
  SendBinary(
    /// Encoded binary frame payload.
    BitArray,
    /// Outbound byte reservation to release in `finish_outbound_write`.
    bytes: Int,
  )
  /// Close the WebSocket connection immediately.
  Close
}

/// Opaque per-connection transport state held by the WebSocket process
/// between `init_connection`, frame handlers, outbound writes, and
/// `close_connection`.
pub opaque type ConnectionState {
  ConnectionState(
    socket_id: String,
    sockets: Sockets,
    admitted_runtime: Option(process.Pid),
    connection_permit: ConnectionPermit,
    max_inbound_frame_bytes: Int,
    codec: Codec,
    telemetry: transport.Telemetry,
    frame_limiter: Option(rate_limit.Bucket),
    logger: log.Logger,
    outbound_budget: outbound_budget.Budget,
  )
}

// nolint: unused_exports -- transport SPI, consumed by transport packages such as beryl_mist
/// Extracts a `ConnectSeed` from the upgrade `request` and `on_connect`
/// `metadata`.
pub fn connect_seed(
  request: Request(body),
  metadata: List(#(String, String)),
) -> ConnectSeed {
  socket.ConnectSeed(
    path: request.path,
    query: request.get_query(request) |> result.unwrap([]),
    headers: request.headers,
    metadata: metadata,
  )
}

/// Initializes a WebSocket connection inside the connection's own BEAM process.
///
/// Performs five setup steps:
/// 1. Binds `connection_permit` to `process.self()`.
/// 2. Generates a 128-bit random hex `socket_id`, outbound `SendRequest`
///    subject, and outbound budget.
/// 3. Captures and monitors `transport.runtime_pid(sockets)` before admission,
///    mapping the monitor's `Down` event to `Close` on the returned selector.
/// 4. Admits the socket into that exact runtime with `socket_codec` (or the
///    default codec configured on `sockets` when `None`).
/// 5. Configures outbound `send` / `send_binary` callbacks that reserve
///    `binary:referenced_byte_size` bytes against `config`'s outbound limits
///    and invoke `force_close` on overflow.
///
/// If permit binding fails or the runtime is unavailable, releases the permit
/// and queues `Close` on the returned selector.
pub fn init_connection(
  sockets sockets: Sockets,
  seed seed: ConnectSeed,
  connection_permit connection_permit: ConnectionPermit,
  base_selector base_selector: Selector(SendRequest),
  config config: TransportConfig(body),
  force_close force_close: fn() -> Result(Nil, ForceCloseError),
  logger_name logger_name: String,
  telemetry telemetry: transport.Telemetry,
  codec socket_codec: Option(Codec),
) -> #(ConnectionState, Selector(SendRequest)) {
  let bind_result = transport.bind_connection_slot(connection_permit)

  let socket_id = generate_socket_id()
  let send_subject = process.new_subject()
  let selector = process.select(base_selector, send_subject)
  let budget = outbound_budget.new()
  let logger = beryl.configured_logger(sockets, logger_name)
  let force_close = fn() {
    transport.release_connection_slot(connection_permit)
    transport.socket_disconnected(sockets, socket_id)
    force_close()
  }

  // `Ok` means that the frame was admitted to the connection process mailbox.
  // It does not mean that the frame was written or received by the peer.
  let send_fn = fn(text: String) -> Result(Nil, Nil) {
    let bytes = retained_bytes(bit_array.from_string(text))
    case
      outbound_budget.reserve_and_send(
        budget,
        send_subject,
        SendText(text, bytes),
        bytes,
        config.max_outbound_frames,
        config.max_outbound_bytes,
      )
    {
      True -> Ok(Nil)
      False -> {
        force_close_logged(logger, socket_id, force_close)
        Error(Nil)
      }
    }
  }

  let send_binary_fn = fn(data: BitArray) -> Result(Nil, Nil) {
    let bytes = retained_bytes(data)
    case
      outbound_budget.reserve_and_send(
        budget,
        send_subject,
        SendBinary(data, bytes),
        bytes,
        config.max_outbound_frames,
        config.max_outbound_bytes,
      )
    {
      True -> Ok(Nil)
      False -> {
        force_close_logged(logger, socket_id, force_close)
        Error(Nil)
      }
    }
  }

  // Capture and monitor the exact runtime before registration. Admission is
  // atomic: a restart between capture and registration rejects the socket
  // instead of redirecting it into the successor runtime.
  let #(selector, admitted_runtime) = case
    bind_result,
    transport.runtime_pid(sockets)
  {
    Error(Nil), _ -> {
      // A timed-out bind may still be queued. Release follows it from this
      // process, so the limiter cannot retain a late transfer.
      transport.release_connection_slot(connection_permit)
      outbound_budget.close_and_send(budget, send_subject, Close)
      force_close_logged(logger, socket_id, force_close)
      #(selector, None)
    }
    Ok(Nil), Ok(runtime_pid) -> {
      let monitor = process.monitor(runtime_pid)
      let selector =
        process.select_specific_monitor(selector, monitor, fn(_down) { Close })
      let admitted_runtime =
        transport.admit_socket(
          sockets: sockets,
          owner: runtime_pid,
          socket_id: socket_id,
          send: send_fn,
          send_binary: send_binary_fn,
          codec: socket_codec,
          seed: seed,
          close: fn() {
            outbound_budget.close_and_send(budget, send_subject, Close)
          },
        )
        |> result.map(fn(_) { runtime_pid })
        |> option.from_result
      #(selector, admitted_runtime)
    }
    Ok(Nil), Error(Nil) -> {
      outbound_budget.close_and_send(budget, send_subject, Close)
      #(selector, None)
    }
  }

  let state =
    ConnectionState(
      socket_id: socket_id,
      sockets: sockets,
      admitted_runtime: admitted_runtime,
      connection_permit: connection_permit,
      max_inbound_frame_bytes: transport.max_inbound_frame_bytes(sockets),
      codec: option.unwrap(socket_codec, beryl.configured_codec(sockets)),
      telemetry: telemetry,
      frame_limiter: beryl.frame_limits(sockets)
        |> option.map(rate_limit.new_bucket),
      logger: logger,
      outbound_budget: budget,
    )

  #(state, selector)
}

// nolint: unused_exports -- transport SPI, consumed by beryl_ewe
/// Returns the runtime PID that admitted this connection, or `None` if
/// admission failed or the runtime was unavailable during `init_connection`.
pub fn admitted_runtime(state: ConnectionState) -> Option(process.Pid) {
  state.admitted_runtime
}

fn force_close_logged(
  logger: log.Logger,
  socket_id: String,
  force_close: fn() -> Result(Nil, ForceCloseError),
) -> Nil {
  case force_close() {
    Ok(Nil) -> Nil
    Error(ForceCloseFailed(reason)) ->
      log.warn(logger, "Failed to force-close WebSocket connection", [
        #("socket_id", socket_id),
        #("error", reason),
      ])
  }
}

/// Releases all transport resources for `state` when the WebSocket closes.
///
/// Cancels remaining outbound budget reservations, releases the connection
/// permit, and notifies the runtime of the disconnect.
pub fn close_connection(state: ConnectionState) -> Nil {
  outbound_budget.cancel(state.outbound_budget)
  transport.release_connection_slot(state.connection_permit)
  transport.socket_disconnected(state.sockets, state.socket_id)
}

/// Completes accounting for an outbound `SendText` or `SendBinary` write.
///
/// Releases `bytes` from the outbound budget. Returns `Continue(state)` on
/// `Ok(Nil)`. On `Error(WriteFailed(reason))`, cancels the remaining outbound
/// budget, logs a warning, and returns `Stop`.
pub fn finish_outbound_write(
  state: ConnectionState,
  bytes: Int,
  outcome: Result(Nil, WriteError),
) -> FrameDisposition {
  outbound_budget.release(state.outbound_budget, bytes)
  case outcome {
    Ok(Nil) -> Continue(state)
    Error(WriteFailed(reason)) -> {
      outbound_budget.cancel(state.outbound_budget)
      log.warn(state.logger, "Failed to write outbound WebSocket frame", [
        #("socket_id", state.socket_id),
        #("error", reason),
      ])
      Stop
    }
  }
}

// --- Inbound frame pipeline ---

/// Disposition returned by frame handlers and `finish_outbound_write`.
pub type FrameDisposition {
  /// Keep the WebSocket connection open with the updated `ConnectionState`.
  Continue(ConnectionState)
  /// Close the WebSocket connection.
  Stop
}

/// Validates, rate-limits, decodes, and routes an inbound UTF-8 text frame.
///
/// Returns `Stop` if the frame exceeds `max_inbound_frame_bytes` or if runtime
/// admission rejects the message. Drops rate-limited or undecodable frames and
/// returns `Continue` with updated rate-limiter state.
pub fn handle_text_frame(
  state: ConnectionState,
  text: String,
) -> FrameDisposition {
  admit_frame(
    state,
    string.byte_size(text),
    transport.TextFrame,
    fn(state, started_at) {
      case codec.decode_text(state.codec)(text) {
        Ok(message) -> {
          finish_route(
            state,
            started_at,
            string.byte_size(text),
            transport.TextFrame,
            transport.route_decoded(state.sockets, state.socket_id, message),
          )
        }
        Error(error) -> {
          log.rejection(
            state.logger,
            "Failed to decode wire protocol message",
            fn() {
              list.append(
                [
                  #("socket_id", state.socket_id),
                  #("error", codec.format_decode_error(error)),
                ],
                internal.preview_metadata(
                  "frame_preview",
                  text,
                  beryl.configured_logging(state.sockets),
                ),
              )
            },
          )
          emit_frame_stop(
            state,
            started_at,
            string.byte_size(text),
            transport.TextFrame,
            transport.FrameDecodeFailed,
          )
          Continue(state)
        }
      }
    },
  )
}

/// Validates, rate-limits, and routes an inbound binary WebSocket frame.
///
/// When the active codec defines a binary decoder, decodes `data` and routes
/// it through `transport.route_decoded_binary` (logging and dropping decode
/// failures). When no binary decoder is configured, routes raw `data` through
/// `transport.route_binary`. Returns `Stop` on oversized frames or runtime
/// admission rejection.
pub fn handle_binary_frame(
  state: ConnectionState,
  data: BitArray,
) -> FrameDisposition {
  let bytes = bit_array.byte_size(data)
  admit_frame(state, bytes, transport.BinaryFrame, fn(state, started_at) {
    case codec.decode_binary(state.codec) {
      None -> {
        finish_route(
          state,
          started_at,
          bytes,
          transport.BinaryFrame,
          transport.route_binary(state.sockets, state.socket_id, data),
        )
      }
      Some(decode_binary) ->
        case decode_binary(data) {
          Ok(message) -> {
            finish_route(
              state,
              started_at,
              bytes,
              transport.BinaryFrame,
              transport.route_decoded_binary(
                state.sockets,
                state.socket_id,
                message,
              ),
            )
          }

          Error(error) -> {
            log_binary_decode_failure(state, error)
            emit_frame_stop(
              state,
              started_at,
              bytes,
              transport.BinaryFrame,
              transport.FrameDecodeFailed,
            )
            Continue(state)
          }
        }
    }
  })
}

fn log_binary_decode_failure(
  state: ConnectionState,
  error: codec.DecodeError,
) -> Nil {
  log.rejection(
    state.logger,
    "Failed to decode binary wire protocol message",
    fn() {
      [
        #("socket_id", state.socket_id),
        #("error", codec.format_decode_error(error)),
      ]
    },
  )
}

fn finish_route(
  state: ConnectionState,
  started_at: Int,
  bytes: Int,
  kind: transport.FrameKind,
  admission: Result(Nil, overload.AdmissionError),
) -> FrameDisposition {
  case admission {
    Ok(Nil) -> {
      emit_frame_stop(state, started_at, bytes, kind, transport.FrameRouted)
      Continue(state)
    }
    Error(error) -> {
      log.warn(state.logger, "Connection closing: runtime admission rejected", [
        #("socket_id", state.socket_id),
        #("reason", overload.describe(error)),
      ])
      emit_frame_stop(
        state,
        started_at,
        bytes,
        kind,
        transport.FrameAdmissionRejected,
      )
      Stop
    }
  }
}

fn admit_frame(
  state: ConnectionState,
  bytes: Int,
  kind: transport.FrameKind,
  handle: fn(ConnectionState, Int) -> FrameDisposition,
) -> FrameDisposition {
  let started_at = transport.telemetry_start(state.telemetry)
  use <- bool.lazy_guard(
    when: frame_too_large(state.max_inbound_frame_bytes, bytes),
    return: fn() {
      emit_frame_stop(state, started_at, bytes, kind, transport.FrameOversized)
      Stop
    },
  )
  let #(state, allowed) = take_frame_token(state)
  use <- bool.lazy_guard(when: !allowed, return: fn() {
    emit_frame_stop(state, started_at, bytes, kind, transport.FrameRateLimited)
    Continue(state)
  })
  handle(state, started_at)
}

fn emit_frame_stop(
  state: ConnectionState,
  started_at: Int,
  bytes: Int,
  kind: transport.FrameKind,
  outcome: transport.FrameOutcome,
) -> Nil {
  transport.telemetry_frame_stop(
    state.telemetry,
    started_at,
    bytes,
    kind,
    outcome,
  )
}

fn take_frame_token(state: ConnectionState) -> #(ConnectionState, Bool) {
  case state.frame_limiter {
    None -> #(state, True)
    Some(bucket) -> {
      let #(bucket, taken) = rate_limit.take(bucket)
      #(
        ConnectionState(..state, frame_limiter: Some(bucket)),
        result.is_ok(taken),
      )
    }
  }
}

fn frame_too_large(max_bytes: Int, actual_bytes: Int) -> Bool {
  max_bytes > 0 && actual_bytes > max_bytes
}

fn generate_socket_id() -> String {
  crypto.strong_random_bytes(16)
  |> bit_array.base16_encode()
}
