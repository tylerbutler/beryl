//// Shared HTTP upgrade, WebSocket connection lifecycle, outbound budget, and
//// inbound frame pipeline for beryl transport adapters.
////
//// This module provides everything a WebSocket transport package needs that
//// does not depend on a particular web server: transport configuration and
//// its builders, the upgrade admission pipeline (path matching, origin
//// policy, `?vsn` negotiation, connection limits, `on_connect`
//// authentication), per-connection lifecycle choreography, and the inbound
//// frame pipeline (size caps, frame-rate limiting, decoding, routing), plus
//// outbound admission limits and write accounting.
////
//// Transport packages such as `beryl_mist` and `beryl_ewe` supply only the
//// server-specific glue: the WebSocket upgrade call, frame sending, and peer
//// IP extraction. All functions here are generic over the `gleam/http`
//// request body type, so one config value works with any transport whose
//// server exposes `gleam/http` requests.
////
//// A transport integrates in five steps:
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

/// Configuration for a WebSocket transport.
///
/// The `body` parameter is the server's request body type. The same
/// configuration works with any transport built on `gleam/http` requests.
pub opaque type TransportConfig(body) {
  TransportConfig(
    /// URL path to match for WebSocket upgrade (e.g., "/socket")
    path: String,
    /// Optional socket-level connect/authentication callback invoked once,
    /// before the WebSocket upgrade.
    ///
    /// Runs the Phoenix `UserSocket.connect/3` analogue: it authenticates the
    /// whole connection a single time and can reject it before any topic
    /// join. Return `Ok(metadata)` to allow the connection and seed
    /// `ConnectSeed.metadata` (an ordered list of string pairs, visible to
    /// the app's `init` via `ConnectInfo.seed`), or `Error(ConnectRejected)`
    /// to reject with a 403 Forbidden response. When `None`, all connections
    /// are allowed and metadata starts empty (`[]`).
    on_connect: Option(
      fn(Request(body)) -> Result(List(#(String, String)), ConnectError),
    ),
    client_ip_extractor: Option(
      fn(Request(body), Result(String, Nil)) -> Result(String, ClientIpError),
    ),
    /// Policy applied to the request `Origin` header before the WebSocket
    /// handshake. Defaults to `origin.SameAuthority`.
    origin_policy: OriginPolicy,
    /// Whether to accept compression offered by a WebSocket client.
    compression_enabled: Bool,
    /// Maximum frames reserved for writes by one connection.
    max_outbound_frames: Int,
    /// Maximum payload bytes reserved for writes by one connection.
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

/// Why a trustworthy client address could not be obtained.
pub type ClientIpError {
  /// No client IP address was available for the connection.
  ClientIpUnavailable
  /// The configured extractor could not validate or resolve an address.
  ClientIpExtractionFailed
}

/// Errors returned when configuring a connection's outbound budget.
pub type OutboundConfigError {
  /// The frame limit was less than one.
  InvalidMaxOutboundFrames
  /// The byte limit was less than one.
  InvalidMaxOutboundBytes
  /// The frame limit cannot fit in the transport's atomic counter.
  MaxOutboundFramesTooLarge
  /// The byte limit cannot fit in the transport's atomic counter.
  MaxOutboundBytesTooLarge
}

/// Error returned by a transport's `force_close` callback when closing the
/// underlying socket fails.
pub type ForceCloseError {
  /// The transport could not force the underlying socket closed.
  ForceCloseFailed(
    /// A safe error description for logging, without payloads or metadata.
    reason: String,
  )
}

/// Error passed to `finish_outbound_write` when sending an outbound WebSocket
/// frame fails.
pub type WriteError {
  /// A safe description of the transport's write error.
  ///
  /// This reason is logged. Use a socket-error formatter that returns only
  /// error descriptions, never frame contents or connection metadata.
  WriteFailed(reason: String)
}

/// Create a default transport config with no connect hook.
///
/// The resulting configuration sets `ConnectSeed.metadata` to `[]` and applies
/// the `origin.SameAuthority` policy. A present `Origin` must have the same
/// host and explicit port as `Host` (case-insensitive); its scheme is ignored.
/// Default ports are not normalized and forwarded-host headers are not used.
/// Non-browser clients with no `Origin` header are admitted.
/// Each connection also has an outbound budget of 256 frames
/// and 1 MiB of retained payload binaries. A connection that exceeds either
/// limit is closed.
///
/// WebSocket compression is declined by default. Use `with_compression` only
/// after accepting the adapter-specific inflation and buffering risks.
///
/// Add `with_on_connect` to authenticate connections and/or seed connect
/// metadata. Use `with_allowed_origins` to set an explicit allow-list. Use
/// `with_allow_all_origins` to opt out of origin checking entirely.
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
    compression_enabled: False,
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

/// Allow the transport to negotiate WebSocket compression when offered.
///
/// Compression is disabled by default. This opt-in accepts the transport's
/// inflation risk: Mist 6.0.3 / gramps 6.0.1 inflate without an output cap
/// before beryl receives a message. Ewe 9.0.0 / websocks 4.0.1 apply their own
/// frame, message, and inflation limits, not beryl's configured inbound limit.
///
/// beryl checks inbound size after assembly and inflation. That check does
/// not bound transport memory. Disabling compression does not establish a
/// beryl memory bound for uncompressed streamed or fragmented messages.
pub fn with_compression(
  config: TransportConfig(body),
) -> TransportConfig(body) {
  TransportConfig(..config, compression_enabled: True)
}

/// Whether the operator explicitly enabled WebSocket compression.
pub fn compression_enabled(config: TransportConfig(body)) -> Bool {
  config.compression_enabled
}

/// Prepare the request headers passed to a server's WebSocket handshake.
///
/// Capture authentication input and `ConnectSeed` from the original request
/// first. When compression is disabled, all extension offers are removed.
/// A server that caches upgrade metadata must also clear its cached offers;
/// changing these headers alone does not disable Ewe HTTP/1 compression.
pub fn prepare_websocket_request(
  request: Request(body),
  config: TransportConfig(body),
) -> Request(body) {
  use <- bool.guard(config.compression_enabled, return: request)
  request.Request(
    ..request,
    headers: list.filter(request.headers, fn(header) {
      string.lowercase(header.0) != "sec-websocket-extensions"
    }),
  )
}

/// Set a socket-level connect/authentication callback on the transport config.
///
/// The callback receives the HTTP request before the WebSocket upgrade. It
/// runs once per socket. Return `Ok(metadata)` to allow the connection and
/// set `ConnectSeed.metadata`. The metadata is an ordered list of string
/// pairs delivered to the app's `init` through `ConnectInfo.seed`. Return
/// `Error(ConnectRejected)` to reject the connection with a 403 Forbidden
/// response before any topic join.
///
/// `ConnectSeed.metadata` preserves callback order and duplicate keys.
/// Transports never log metadata values.
///
/// ## Examples
///
/// Browsers cannot set custom headers on a WebSocket upgrade, so browser
/// clients usually send a short-lived token in the query string. Verify it
/// here and put only the derived identity in the metadata.
///
/// ```gleam
/// import beryl/transport/server
/// import gleam/http/request
/// import gleam/list
/// import gleam/result
///
/// let _authed_config =
///   server.default_config("/socket/websocket")
///   |> server.with_on_connect(fn(req) {
///     let user_id =
///       request.get_query(req)
///       |> result.try(list.key_find(_, "token"))
///       |> result.try(verify_token)
///     case user_id {
///       Ok(user_id) -> Ok([#("user_id", user_id)])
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

/// Override the TCP peer address used for both per-IP connection controls.
///
/// The callback receives the request and the real TCP peer lookup result.
/// Return a canonical numeric IP address, or a `ClientIpError`. Empty strings
/// and the reserved `"unknown"` value are treated as extraction failures.
/// The callback runs once after origin/version checks and before admission
/// and authentication. It must return errors rather than raise exceptions.
///
/// Only trust forwarded headers after verifying the immediate peer against
/// your trusted-proxy policy. The operator owns trusted-hop traversal, header
/// ambiguity checks, numeric IP parsing, and canonical formatting. beryl does
/// not parse these headers or validate arbitrary nonempty address strings.
///
/// With either per-IP concurrency or connection-attempt rate limiting enabled,
/// address failure rejects the upgrade with 403 and a distinct telemetry
/// outcome. It never falls back to the peer or an unidentified-client bucket.
/// Without either control, address failure does not block admission; total
/// connection ceilings still apply. Frame and message rate keys do not change.
///
/// ## Examples
///
/// This example trusts `X-Forwarded-For` only when the TCP peer is the
/// operator's own proxy at `10.0.0.5`. It takes the last entry, which that
/// proxy appended. Every other peer keeps its TCP address.
///
/// ```gleam
/// import beryl/transport/server
/// import gleam/http/request
/// import gleam/list
/// import gleam/string
///
/// let _proxied_config =
///   server.default_config("/socket/websocket")
///   |> server.with_client_ip_extractor(fn(req, peer) {
///     case peer {
///       Ok("10.0.0.5") ->
///         case request.get_header(req, "x-forwarded-for") {
///           Ok(forwarded) ->
///             case list.last(string.split(forwarded, ",")) {
///               // Parse and canonicalize the address before returning it.
///               Ok(client) -> Ok(string.trim(client))
///               Error(Nil) -> Error(server.ClientIpExtractionFailed)
///             }
///           Error(Nil) -> Error(server.ClientIpExtractionFailed)
///         }
///       Ok(ip) -> Ok(ip)
///       Error(Nil) -> Error(server.ClientIpUnavailable)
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
/// Restrict WebSocket upgrades to requests whose `Origin` header exactly
/// matches one of the given values.
///
/// This replaces the default `origin.SameAuthority` policy with an
/// `origin.AllowList`. Values are matched exactly against the full `Origin`
/// header, including scheme and host (and port when present), such as
/// `"https://app.example.com"`. Missing or non-matching origins are rejected
/// with `403 Forbidden` before the WebSocket handshake.
///
/// Prefer this over `with_allow_all_origins` when you know the exact origins
/// that should be allowed (e.g. behind a reverse proxy that rewrites the
/// `Host` header, where `SameAuthority` cannot see the public host).
pub fn with_allowed_origins(
  config: TransportConfig(body),
  origins: List(String),
) -> TransportConfig(body) {
  TransportConfig(..config, origin_policy: origin.AllowList(origins))
}

// nolint: unused_exports -- transport SPI, consumed by transport packages such as beryl_mist
/// Disable `Origin` checking, allowing WebSocket upgrades from any origin.
///
/// This disables the default `origin.SameAuthority` CSWSH protection. Use it only
/// for sockets that do not rely on ambient browser credentials (cookies,
/// sessions) for authorization, or that authenticate every message
/// independently. For cookie/session-authenticated apps, prefer the default
/// `SameAuthority` policy or `with_allowed_origins`.
pub fn with_allow_all_origins(
  config: TransportConfig(body),
) -> TransportConfig(body) {
  TransportConfig(..config, origin_policy: origin.AllowAll)
}

/// Set the per-connection outbound frame and retained-payload-byte limits.
///
/// `max_frames` must be from 1 through 8,388,607. `max_bytes` must be from 1
/// through 1,099,511,627,775 (one byte less than 1 TiB). Before beryl enqueues
/// a text or binary frame, it reserves one frame and the payload's referenced
/// BEAM binary size. A sub-binary is charged for its full backing allocation,
/// not only its logical length. Shared backing allocations are charged once
/// per frame; beryl does not copy or deduplicate them.
///
/// If either limit would be exceeded, the frame is rejected and the slow
/// connection is closed. This transport reservation is independent of runtime
/// work reservations and lasts until a successful write, a write error, or
/// connection close. It is not a total-memory cap: process heaps, WebSocket
/// framing, and transport or kernel buffers are outside this budget.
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
/// Determine whether a request is a WebSocket upgrade request.
///
/// This function checks for the standard `Upgrade: websocket` header without
/// regard to case. Use it to distinguish WebSocket handshakes from regular
/// HTTP traffic on the same listener.
pub fn is_websocket_request(request: Request(body)) -> Bool {
  case request.get_header(request, "upgrade") {
    Ok(value) -> string.lowercase(value) == "websocket"
    Error(Nil) -> False
  }
}

/// Run the shared upgrade admission pipeline for a request.
///
/// When the request path matches `config.path`, the pipeline:
/// 1. Applies the configured origin policy and the `?vsn` version check,
///    rejecting failures with `reject(403)`.
/// 2. Resolves the client IP using the configured extractor or TCP peer.
///    With either per-IP control enabled, address failure rejects with 403.
/// 3. Acquires a connection slot for that IP (per-IP and per-system ceilings
///    and connection-attempt rate), rejecting with 429 when at a limit.
/// 4. Runs any `on_connect` callback; on `Error(ConnectRejected)` the slot is
///    released and the request is rejected with `reject(403)`.
/// 5. Hands admitted requests to `accept` with the callback's connect
///    metadata (empty when no callback is configured) and the held permit.
///
/// Non-matching paths fall through to `next`.
///
/// ## Path matching
///
/// Request and configured paths are normalized without trailing or doubled
/// slashes before an exact comparison.
///
/// ## Connection limits
///
/// When `beryl.with_max_connections_per_ip` is configured, the limit is
/// enforced before completing the handshake, returning `reject(429)` once the
/// client is at its limit. `request_ip` must return the **real socket peer IP**
/// from the TCP connection, or `Error(Nil)` when unavailable. The default
/// ignores forwarded headers. Use `with_client_ip_extractor` only with an
/// explicit operator trust policy to override that address.
///
/// With either per-IP control enabled, unavailable IPs reject with 403 and
/// `ClientIpUnavailable`; extractor errors use their corresponding outcome.
/// Empty or `"unknown"` extractor results use `ClientIpExtractionFailed`.
/// No slot or rate token is consumed on address failure. Without IP-dependent
/// controls, failed lookup uses `"unknown"` only as an unused per-IP key;
/// total connection ceilings still apply.
///
/// `beryl.with_connection_rate_per_ip` independently caps connection attempts
/// from the same effective client IP and returns `reject(429)` when its bucket is
/// exhausted. Its state survives disconnects and app runtime restarts, so
/// reconnecting does not refresh the configured burst.
///
/// When `beryl.with_max_connections` is configured, a ceiling on concurrent
/// connections across all IPs for the supplied `Sockets` system is likewise
/// enforced with `reject(429)` before allocating any long-lived socket/runtime
/// state. The two limits compose: a connection must be under both to be
/// admitted. The total ceiling bounds resource use when a per-IP limit alone
/// cannot (many distributed source addresses / IPv6 rotation). Each
/// independently constructed system has a separate limiter on its BEAM node.
/// Use the load balancer's controls for a cluster-wide cap.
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
/// Build a request handler for WebSocket upgrades and other HTTP requests.
///
/// The handler sends upgrade requests to the transport-specific `upgrade`
/// function. It sends all other requests to HTTP.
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

/// Apply the configured origin policy to a request's `Origin` and `Host`
/// headers.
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

/// Check the request's `?vsn=` query parameter. A missing or unparseable
/// query string means no version was requested, which is accepted.
fn request_version_supported(request: Request(body)) -> Bool {
  case request.get_query(request) {
    Ok(parameters) ->
      origin.version_supported(
        version: list.key_find(parameters, "vsn") |> option.from_result,
      )
    Error(Nil) -> True
  }
}

/// Complete an upgrade telemetry span and release its slot if the server
/// rejected the WebSocket handshake before connection callbacks could run.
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

/// Outbound requests from the runtime to a connection process.
///
/// Transports receive these as custom or user WebSocket messages. They send
/// the frame or close the connection. `bytes` is the retained binary charge,
/// not necessarily the frame's logical length. Pass it unchanged to
/// `finish_outbound_write`.
pub type SendRequest {
  /// Write a UTF-8 text WebSocket frame and pass `bytes` unchanged to
  /// `finish_outbound_write` after writing.
  SendText(
    /// Encoded UTF-8 text frame.
    String,
    /// The reserved retained-binary charge; pass unchanged to write completion.
    bytes: Int,
  )
  /// Write a binary WebSocket frame and pass `bytes` unchanged to
  /// `finish_outbound_write` after writing.
  SendBinary(
    /// Encoded binary frame payload.
    BitArray,
    /// The reserved retained-binary charge; pass unchanged to write completion.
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
    /// Wire codec for decoding inbound frames here in the connection
    /// process, so parse cost and malformed input never reach the shared
    /// runtime.
    codec: Codec,
    telemetry: transport.Telemetry,
    /// Per-connection frame-rate limiter (`None` = unlimited).
    /// Every complete text or binary frame consumes this bucket before decode.
    /// It is independent of the runtime's decoded-message limiter.
    frame_limiter: Option(rate_limit.Bucket),
    logger: log.Logger,
    outbound_budget: outbound_budget.Budget,
  )
}

/// Build the connection seed for an app-dispatch system's `init` function.
///
/// The function receives the seed as `ConnectInfo.seed`. Systems that do not
/// use connect metadata can ignore it.
///
/// `metadata` is the ordered list of string pairs from the configured
/// `on_connect` callback. It is empty when no callback is configured or the
/// callback returns no metadata. This function preserves order and duplicate
/// keys.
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

/// Initialize a new WebSocket connection in its connection process.
///
/// This function binds the held connection slot to the calling process. The
/// limiter reclaims the slot if the process dies without a clean close. The
/// function then monitors the owning runtime and atomically registers the
/// socket and its runtime-triggered closer with that owner. A concurrent
/// restart cannot redirect admission to the next runtime. The connection
/// closes if no runtime is available or the captured owner changed.
///
/// Returns the connection state and a selector (extending `base_selector`)
/// that delivers `SendRequest` values from the runtime; the transport must
/// select on it and act on each request. If the request owner died before the
/// transfer, the reservation bind fails, runtime admission is skipped, and
/// the selector immediately delivers `Close`. Call `close_connection` when
/// the connection closes. `logger_name` names the transport in decode diagnostics
/// (e.g. `"beryl_mist"`). `codec` is the codec negotiated for this socket;
/// `None` inherits the app-wide codec.
///
/// `force_close` must immediately close the underlying socket. beryl calls
/// it if binding fails or the outbound budget is full, so a blocked writer
/// cannot build up a mailbox with no limit. Return an error when the close fails
/// unexpectedly; beryl logs that failure. beryl releases the connection slot
/// and reports the disconnect before calling it, since a forced stop can
/// bypass the transport's normal close callback.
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
/// Return the exact runtime that successfully admitted this connection.
///
/// `None` means initialization could not admit the socket; use the normal
/// close path. This captured PID does not change after a runtime restart.
/// Transports that need an extra lifecycle monitor must monitor this PID,
/// not resolve the current runtime again.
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

/// Complete one outbound write.
///
/// On success, this releases the frame and byte reservation and keeps the
/// connection open. On error, it releases the reservation, records the
/// connection as closed, logs the failure, and tells the transport to stop.
/// Pass the `bytes` from the corresponding `SendRequest` unchanged; do not
/// recompute it from the logical frame size.
///
/// Pass `Ok(Nil)` for a successful write, or map the native transport error
/// to `Error(WriteFailed(reason))`. The reason must contain only a safe error
/// description; it is logged even when payload logging is disabled.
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

/// What a transport must do after it handles an inbound frame.
pub type FrameDisposition {
  /// Keep the WebSocket connection open with the updated `ConnectionState`.
  Continue(ConnectionState)
  /// Close the connection after a frame limit or transport write failure.
  Stop
}

/// Size-check, rate-check, and decode an inbound text frame in the
/// connection process, so parse cost stays there and only valid,
/// rate-admitted messages reach the runtime.
///
/// Oversized frames return `Stop` and close the connection. The function
/// silently drops over-rate frames. It logs and drops frames that it cannot
/// decode at debug level. With explicit payload logging opt-in, only this
/// text decode diagnostic includes a grapheme-limited `frame_preview`.
/// Binary frames, successful frames, and connect metadata have no preview.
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

/// Take a token from the connection's frame limiter; always allowed when
/// no frame rate is configured.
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

/// Generate a unique socket ID.
fn generate_socket_id() -> String {
  crypto.strong_random_bytes(16)
  |> bit_array.base16_encode()
}
