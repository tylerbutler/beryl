//// Public transport SPI connecting WebSocket server adapters to a `beryl`
//// runtime.
////
//// Most transports should use `beryl/transport/server`, which implements the
//// full upgrade, permit-binding, runtime-monitoring, outbound-budget, and
//// inbound-frame pipeline on top of these primitives.
////
//// Lower-level adapters using `admit_socket` directly must call `runtime_pid`
//// first, monitor the returned PID, refuse the connection on `Error(Nil)`,
//// pass that exact PID as `owner` to `admit_socket`, and close the socket
//// when the monitor fires `Down`.

import beryl
import beryl/connection_limit
import beryl/internal
import beryl/overload
import beryl/socket
import beryl/telemetry
import beryl/wire/codec
import gleam/bool
import gleam/erlang/process
import gleam/option.{type Option}
import gleam/result

/// Alias for `beryl.Sockets` re-exported for transport adapters.
pub type Sockets =
  beryl.Sockets

/// Opaque connection-limit permit acquired during HTTP upgrade and bound to
/// the WebSocket connection process after upgrade.
///
/// Always pass the permit either to `bind_connection_slot` inside the
/// connection process or to `release_connection_slot` if the upgrade aborts.
pub opaque type ConnectionPermit {
  ConnectionPermit(inner: Option(connection_limit.Permit))
}

/// Acquires a connection slot for `ip` against `sockets`'s configured per-IP
/// and global connection limiters.
///
/// Returns `Error(Nil)` if `sockets` is not local to this BEAM node or if the
/// configured connection limit is exhausted. When no limiter is configured,
/// returns `Ok` with a no-op permit.
///
/// ## Examples
///
/// ```gleam
/// import beryl/transport
///
/// let _slot = case transport.acquire_connection_slot(sockets, "192.0.2.10") {
///   Ok(permit) -> {
///     let _bound = transport.bind_connection_slot(permit)
///     transport.release_connection_slot(permit)
///     Ok(Nil)
///   }
///   Error(Nil) -> Error(Nil)
/// }
/// ```
pub fn acquire_connection_slot(
  sockets: Sockets,
  ip: String,
) -> Result(ConnectionPermit, Nil) {
  use <- bool.guard(
    when: !beryl.is_local(sockets),
    return: internal.result_error(Nil),
  )
  connection_limit.acquire_optional(
    beryl.configured_connection_limiter(sockets),
    ip,
  )
  |> result.map(ConnectionPermit)
}

/// Transfers ownership of `permit` to the calling WebSocket connection
/// process so the limiter monitors it and releases the slot automatically if
/// the process exits.
///
/// Returns `Error(Nil)` if binding fails or times out.
pub fn bind_connection_slot(permit: ConnectionPermit) -> Result(Nil, Nil) {
  connection_limit.bind_optional(permit.inner)
}

/// Releases `permit` explicitly on disconnect or failed handshake.
///
/// Safe to call more than once or on a no-op permit.
pub fn release_connection_slot(permit: ConnectionPermit) -> Nil {
  connection_limit.release_optional(permit.inner)
}

/// Returns the maximum inbound WebSocket frame size in bytes configured on
/// `sockets` (`0` means no size limit).
pub fn max_inbound_frame_bytes(sockets: Sockets) -> Int {
  beryl.configured_max_inbound_frame_bytes(sockets)
}

// --- Telemetry ---

/// Identifies the WebSocket server adapter emitting transport telemetry.
pub type TelemetryTransport {
  /// The `beryl_mist` Mist adapter.
  Mist
  /// The `beryl_ewe` Ewe adapter.
  Ewe
  /// A custom third-party transport adapter.
  Custom
}

/// Result reported by `telemetry_upgrade_stop` for a matched WebSocket
/// upgrade request.
pub type UpgradeOutcome {
  /// Upgrade checks passed and the WebSocket handshake response succeeded.
  UpgradeSucceeded
  /// The request `Origin` header was rejected by `OriginPolicy`.
  OriginRejected
  /// The `vsn` query parameter specified an unsupported protocol version.
  VersionRejected
  /// The `on_connect` callback returned `Error(ConnectRejected)`.
  AuthenticationRejected
  /// Global or per-IP connection limits rejected the upgrade.
  CapacityRejected
  /// A required client IP could not be determined from the peer address.
  ClientIpUnavailable
  /// A custom `client_ip_extractor` failed or returned an empty/`"unknown"` IP.
  ClientIpExtractionFailed
  /// The WebSocket server returned an HTTP error status (`>= 400`) during the
  /// handshake.
  HandshakeFailed
}

/// Kind of inbound WebSocket frame reported to `telemetry_frame_stop`.
pub type FrameKind {
  /// UTF-8 text frame.
  TextFrame
  /// Binary frame.
  BinaryFrame
}

/// Disposition reported by `telemetry_frame_stop` for an inbound frame.
pub type FrameOutcome {
  /// Frame passed checks, decoded (if applicable), and entered runtime routing.
  FrameRouted
  /// Frame exceeded `max_inbound_frame_bytes`.
  FrameOversized
  /// Frame was dropped by the per-connection frame rate limiter.
  FrameRateLimited
  /// The active wire codec rejected the frame.
  FrameDecodeFailed
  /// The runtime work queue rejected routing admission.
  FrameAdmissionRejected
}

/// Opaque transport telemetry context storing the enabled flag and transport
/// label for `telemetry_start`, `telemetry_upgrade_stop`, and
/// `telemetry_frame_stop`.
pub opaque type Telemetry {
  Telemetry(enabled: Bool, transport: telemetry.Transport)
}

/// Builds a transport `Telemetry` context for `sockets` and `transport`.
pub fn telemetry(sockets: Sockets, transport: TelemetryTransport) -> Telemetry {
  Telemetry(
    enabled: beryl.channels_telemetry_enabled(sockets),
    transport: case transport {
      Mist -> telemetry.Mist
      Ewe -> telemetry.Ewe
      Custom -> telemetry.Custom
    },
  )
}

/// Captures a monotonic start timestamp when telemetry is enabled on `context`,
/// or returns `0` when telemetry is disabled.
pub fn telemetry_start(context: Telemetry) -> Int {
  use <- bool.guard(when: !context.enabled, return: 0)
  telemetry.start_time()
}

/// Emits a transport upgrade stop telemetry event when telemetry is enabled on
/// `context`.
pub fn telemetry_upgrade_stop(
  context: Telemetry,
  started_at: Int,
  outcome: UpgradeOutcome,
) -> Nil {
  use <- bool.guard(when: !context.enabled, return: Nil)
  telemetry.emit(
    True,
    telemetry.TransportUpgradeStop(
      duration: telemetry.duration_since(started_at),
      transport: context.transport,
      outcome: case outcome {
        UpgradeSucceeded -> telemetry.UpgradeSucceeded
        OriginRejected -> telemetry.OriginRejected
        VersionRejected -> telemetry.VersionRejected
        AuthenticationRejected -> telemetry.AuthenticationRejected
        CapacityRejected -> telemetry.CapacityRejected
        ClientIpUnavailable -> telemetry.ClientIpUnavailable
        ClientIpExtractionFailed -> telemetry.ClientIpExtractionFailed
        HandshakeFailed -> telemetry.HandshakeFailed
      },
    ),
  )
}

/// Emits a transport inbound frame stop telemetry event when telemetry is
/// enabled on `context`.
pub fn telemetry_frame_stop(
  context: Telemetry,
  started_at: Int,
  bytes: Int,
  kind: FrameKind,
  outcome: FrameOutcome,
) -> Nil {
  use <- bool.guard(when: !context.enabled, return: Nil)
  telemetry.emit(
    True,
    telemetry.TransportFrameStop(
      duration: telemetry.duration_since(started_at),
      bytes: bytes,
      transport: context.transport,
      kind: case kind {
        TextFrame -> telemetry.TextFrame
        BinaryFrame -> telemetry.BinaryFrame
      },
      outcome: case outcome {
        FrameRouted -> telemetry.FrameRouted
        FrameOversized -> telemetry.FrameOversized
        FrameRateLimited -> telemetry.FrameRateLimited
        FrameDecodeFailed -> telemetry.FrameDecodeFailed
        FrameAdmissionRejected -> telemetry.FrameAdmissionRejected
      },
    ),
  )
}

/// Notifies `sockets` that the WebSocket connection identified by `socket_id`
/// has closed.
pub fn socket_disconnected(
  sockets sockets: Sockets,
  socket_id socket_id: String,
) -> Nil {
  beryl.app_dispatch(sockets).socket_disconnected(socket_id)
}

// --- Inbound routing ---

/// Routes a decoded text protocol `message` from `socket_id` into `sockets`.
pub fn route_decoded(
  sockets sockets: Sockets,
  socket_id socket_id: String,
  message message: codec.Inbound,
) -> Result(Nil, overload.AdmissionError) {
  beryl.app_dispatch(sockets).route_decoded(socket_id, message)
}

/// Routes a decoded binary protocol `message` from `socket_id` into `sockets`.
pub fn route_decoded_binary(
  sockets sockets: Sockets,
  socket_id socket_id: String,
  message message: codec.Inbound,
) -> Result(Nil, overload.AdmissionError) {
  beryl.app_dispatch(sockets).route_decoded_binary(socket_id, message)
}

/// Routes a raw undecoded binary frame `data` from `socket_id` into `sockets`.
///
/// Used when the socket's active codec does not configure a binary decoder.
pub fn route_binary(
  sockets sockets: Sockets,
  socket_id socket_id: String,
  data data: BitArray,
) -> Result(Nil, overload.AdmissionError) {
  beryl.app_dispatch(sockets).route_binary(socket_id, data)
}

// --- Configuration ---

/// Returns the default wire `Codec` configured on `sockets`.
pub fn active_codec(sockets: Sockets) -> codec.Codec {
  beryl.configured_codec(sockets)
}

// --- Connection ownership ---

/// Returns the PID of the currently running app-dispatch runtime process for
/// `sockets`, or `Error(Nil)` if the runtime is unavailable or on another node.
///
/// Monitor this PID before calling `admit_socket` and pass it unchanged as
/// `owner`.
pub fn runtime_pid(sockets: Sockets) -> Result(process.Pid, Nil) {
  beryl.app_runtime_pid(sockets)
}

/// Registers a new WebSocket connection with `sockets` against the exact
/// runtime process `owner`.
///
/// Admission is atomic with respect to `owner`: if the runtime restarted after
/// `runtime_pid` was read, admission fails instead of attaching to the
/// replacement runtime. On rejection, invokes `close()` and returns
/// `Error(Nil)`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/socket
/// import beryl/transport
/// import gleam/erlang/process
/// import gleam/option.{None}
///
/// let _admitted = case transport.runtime_pid(sockets) {
///   Ok(owner) -> {
///     let _monitor = process.monitor(owner)
///     transport.admit_socket(
///       sockets: sockets,
///       owner: owner,
///       socket_id: "sock-1",
///       send: fn(_text) { Ok(Nil) },
///       send_binary: fn(_bytes) { Ok(Nil) },
///       codec: None,
///       seed: socket.ConnectSeed(
///         path: "/socket/websocket",
///         query: [],
///         headers: [],
///         metadata: [],
///       ),
///       close: fn() { Nil },
///     )
///   }
///   Error(Nil) -> Error(Nil)
/// }
/// ```
pub fn admit_socket(
  sockets sockets: Sockets,
  owner owner: process.Pid,
  socket_id socket_id: String,
  send send: fn(String) -> Result(Nil, Nil),
  send_binary send_binary: fn(BitArray) -> Result(Nil, Nil),
  codec codec: Option(codec.Codec),
  seed seed: socket.ConnectSeed,
  close close: fn() -> Nil,
) -> Result(Nil, Nil) {
  use <- bool.lazy_guard(
    when: !beryl.app_dispatch(sockets).admit_socket(
      owner,
      socket_id,
      send,
      send_binary,
      codec,
      seed,
      close,
    ),
    return: fn() {
      close()
      Error(Nil)
    },
  )
  Ok(Nil)
}
