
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

pub type ConnectError {
  ConnectRejected
}

pub type ClientIpError {
  ClientIpUnavailable
  ClientIpExtractionFailed
}

pub type OutboundConfigError {
  InvalidMaxOutboundFrames
  InvalidMaxOutboundBytes
  MaxOutboundFramesTooLarge
  MaxOutboundBytesTooLarge
}

pub type ForceCloseError {
  ForceCloseFailed(
    reason: String,
  )
}

pub type WriteError {
  WriteFailed(reason: String)
}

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

pub fn with_on_connect(
  config: TransportConfig(body),
  callback: fn(Request(body)) -> Result(List(#(String, String)), ConnectError),
) -> TransportConfig(body) {
  TransportConfig(..config, on_connect: Some(callback))
}

pub fn with_client_ip_extractor(
  config: TransportConfig(body),
  extract: fn(Request(body), Result(String, Nil)) ->
    Result(String, ClientIpError),
) -> TransportConfig(body) {
  TransportConfig(..config, client_ip_extractor: Some(extract))
}

// nolint: unused_exports -- transport SPI, consumed by transport packages such as beryl_mist
pub fn with_allowed_origins(
  config: TransportConfig(body),
  origins: List(String),
) -> TransportConfig(body) {
  TransportConfig(..config, origin_policy: origin.AllowList(origins))
}

// nolint: unused_exports -- transport SPI, consumed by transport packages such as beryl_mist
pub fn with_allow_all_origins(
  config: TransportConfig(body),
) -> TransportConfig(body) {
  TransportConfig(..config, origin_policy: origin.AllowAll)
}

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
pub fn is_websocket_request(request: Request(body)) -> Bool {
  case request.get_header(request, "upgrade") {
    Ok(value) -> string.lowercase(value) == "websocket"
    Error(Nil) -> False
  }
}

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

pub type SendRequest {
  SendText(
    String,
    bytes: Int,
  )
  SendBinary(
    BitArray,
    bytes: Int,
  )
  Close
}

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

pub fn close_connection(state: ConnectionState) -> Nil {
  outbound_budget.cancel(state.outbound_budget)
  transport.release_connection_slot(state.connection_permit)
  transport.socket_disconnected(state.sockets, state.socket_id)
}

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

pub type FrameDisposition {
  Continue(ConnectionState)
  Stop
}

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
