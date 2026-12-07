//// Transport SPI: the contract between beryl core and WebSocket transport
//// implementations such as the `beryl_mist` and `beryl_ewe` packages.
////
//// `beryl/transport/server` owns the shared admission, connection, rate,
//// decode, and telemetry pipeline. This low-level SPI keeps only the hooks a
//// transport implementation needs: connection-capacity permits, exact-owner
//// atomic admission, disconnect, text/binary routing, the configured codec,
//// and transport telemetry.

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

/// A runtime handle for transport implementations.
pub type Sockets =
  beryl.Sockets

/// A held connection slot returned by `acquire_connection_slot`.
///
/// Hold it for the connection's lifetime. Pass it to
/// `release_connection_slot` when the connection closes. When no connection
/// limit is configured, the permit allows all connections. Releasing it does
/// nothing. A configured permit belongs to the acquiring process until
/// `bind_connection_slot` transfers it to the connection process.
pub opaque type ConnectionPermit {
  ConnectionPermit(inner: Option(connection_limit.Permit))
}

/// Try to acquire a configured connection slot for a transport.
///
/// Pass the real socket peer IP or an address validated by the operator's
/// trusted-proxy policy. Do not pass unchecked client-supplied headers.
/// The shared server pipeline resolves this address and rejects unavailable
/// IPs before calling this function when IP-dependent controls are enabled.
/// This low-level function accepts the supplied key without validating it.
/// Return `Error(Nil)` when the configured per-IP or
/// per-system limit on this node is already reached, its per-IP rate is
/// exhausted, or pending admission fails its limit. The pending queue includes
/// reserved cancellation work; configure it with
/// `beryl.with_connection_queue_limits`. The call waits at most 100 ms after
/// publication. Full or oversized requests fail without entering the mailbox.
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

/// Transfer an acquired connection slot to the calling connection process.
///
/// Acquisition already monitors the requesting process. This function replaces
/// that monitor without leaving the reservation unowned, so either process
/// dying reclaims the slot at the correct lifecycle stage. Returns
/// `Error(Nil)` when the reservation was already reclaimed or the limiter
/// cannot acknowledge the transfer. Failure cancels the permit; the connection
/// must close on error.
pub fn bind_connection_slot(permit: ConnectionPermit) -> Result(Nil, Nil) {
  connection_limit.bind_optional(permit.inner)
}

/// Release a connection slot acquired by a transport.
pub fn release_connection_slot(permit: ConnectionPermit) -> Nil {
  connection_limit.release_optional(permit.inner)
}

/// Return the configured inbound frame size cap for transports.
pub fn max_inbound_frame_bytes(sockets: Sockets) -> Int {
  beryl.configured_max_inbound_frame_bytes(sockets)
}

// --- Telemetry ---

/// WebSocket transport implementations in beryl's telemetry schema.
///
/// The fixed labels are `mist`, `ewe`, and `custom`. All third-party
/// transports use `Custom`; implementation names cannot become metric labels.
pub type TelemetryTransport {
  /// The Mist transport, with the `mist` metric label.
  Mist
  /// The Ewe transport, with the `ewe` metric label.
  Ewe
  /// A third-party transport, with the fixed `custom` metric label.
  Custom
}

/// Closed terminal outcomes for a matched WebSocket upgrade.
pub type UpgradeOutcome {
  /// The transport's handshake response completed without an HTTP error status.
  UpgradeSucceeded
  /// The request failed the configured origin policy.
  OriginRejected
  /// The request specified an unsupported wire protocol version.
  VersionRejected
  /// The configured `on_connect` callback rejected the connection.
  AuthenticationRejected
  /// Connection-slot admission failed, including connection-rate limits.
  CapacityRejected
  /// An IP-dependent control was enabled without a trustworthy address.
  ClientIpUnavailable
  /// The configured client-IP extractor failed.
  ClientIpExtractionFailed
  /// The server returned an HTTP error response from the handshake.
  HandshakeFailed
}

/// WebSocket data frame kinds.
pub type FrameKind {
  /// A WebSocket text data frame.
  TextFrame
  /// A WebSocket binary data frame.
  BinaryFrame
}

/// Closed terminal outcomes for inbound frame processing.
pub type FrameOutcome {
  /// The runtime admitted the frame's decoded message or raw binary data.
  FrameRouted
  /// The frame exceeded the configured inbound byte limit.
  FrameOversized
  /// The per-connection frame-rate limiter dropped the frame.
  FrameRateLimited
  /// The active codec could not decode the frame.
  FrameDecodeFailed
  /// The runtime rejected admission and the connection must close.
  FrameAdmissionRejected
}

/// A low-cost transport telemetry context.
///
/// When telemetry is disabled, operations avoid VM clock calls and event
/// construction. All transport identities use the socket system's telemetry
/// setting.
pub opaque type Telemetry {
  Telemetry(enabled: Bool, transport: telemetry.Transport)
}

/// Create a telemetry context from the socket system's configuration.
///
/// Third-party transports use `telemetry(sockets, Custom)` with the public
/// shared server pipeline. Enabled events use the fixed `custom` transport
/// label. Disabled contexts still support shared setup and frame routing
/// without emitting transport events.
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

/// Start a timed transport operation.
///
/// Returns zero when telemetry is disabled.
pub fn telemetry_start(context: Telemetry) -> Int {
  use <- bool.guard(when: !context.enabled, return: 0)
  telemetry.start_time()
}

/// Emit exactly one terminal matched-upgrade event.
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

/// Emit exactly one terminal inbound-frame event.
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

/// Announce that a socket's connection has closed.
///
/// Inbound work admitted before this call drains before `Closed`, including
/// work waiting in the router. Limits, faults, timeouts, and shutdown can still
/// interrupt the drain. This does not confirm delivery of replies to the closed
/// connection.
pub fn socket_disconnected(
  sockets sockets: Sockets,
  socket_id socket_id: String,
) -> Nil {
  beryl.app_dispatch(sockets).socket_disconnected(socket_id)
}

// --- Inbound routing ---

/// Route a transport-decoded inbound message to the runtime. Decode in
/// the connection process (see `active_codec`) so parse cost and malformed
/// input never reach the runtime.
///
/// Runtime message-rate limiting applies after routing. If it sheds a
/// heartbeat, that heartbeat does not refresh the socket's deadline; sustained
/// over-rate traffic therefore leads to heartbeat eviction and a call to the
/// closer registered by `admit_socket`.
pub fn route_decoded(
  sockets sockets: Sockets,
  socket_id socket_id: String,
  message message: codec.Inbound,
) -> Result(Nil, overload.AdmissionError) {
  beryl.app_dispatch(sockets).route_decoded(socket_id, message)
}

/// Route a transport-decoded binary message while preserving its binary
/// frame classification for runtime telemetry and rate accounting.
///
/// Use `route_decoded` for messages decoded from text frames.
pub fn route_decoded_binary(
  sockets sockets: Sockets,
  socket_id socket_id: String,
  message message: codec.Inbound,
) -> Result(Nil, overload.AdmissionError) {
  beryl.app_dispatch(sockets).route_decoded_binary(socket_id, message)
}

/// Route a raw binary frame for a codec without a binary decoder.
///
/// The runtime sends a `Binary` event to `update` for each joined topic.
pub fn route_binary(
  sockets sockets: Sockets,
  socket_id socket_id: String,
  data data: BitArray,
) -> Result(Nil, overload.AdmissionError) {
  beryl.app_dispatch(sockets).route_binary(socket_id, data)
}

// --- Configuration ---

/// Return the wire codec configured for these sockets.
///
/// Transports use it to decode inbound frames in the connection process.
pub fn active_codec(sockets: Sockets) -> codec.Codec {
  beryl.configured_codec(sockets)
}

// --- Connection ownership ---

/// Return the pid of the runtime that owns transport connections.
///
/// On `Ok(pid)`, monitor that exact PID before admission and close the
/// connection on its `Down`. `Error(Nil)` means the runtime is unavailable
/// (pre-start or a restart window), so the connection must be refused.
pub fn runtime_pid(sockets: Sockets) -> Result(process.Pid, Nil) {
  beryl.app_runtime_pid(sockets)
}

/// Register a socket and its closer against the captured connection owner.
///
/// Install a monitor for `owner` before calling this function. Admission
/// succeeds only if that runtime instance processes the registration. A
/// restart cannot redirect it to the next runtime. On `Error`, this function
/// closes the connection so its bound permit can be released.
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
