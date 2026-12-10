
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

pub type Sockets =
  beryl.Sockets

pub opaque type ConnectionPermit {
  ConnectionPermit(inner: Option(connection_limit.Permit))
}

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

pub fn bind_connection_slot(permit: ConnectionPermit) -> Result(Nil, Nil) {
  connection_limit.bind_optional(permit.inner)
}

pub fn release_connection_slot(permit: ConnectionPermit) -> Nil {
  connection_limit.release_optional(permit.inner)
}

pub fn max_inbound_frame_bytes(sockets: Sockets) -> Int {
  beryl.configured_max_inbound_frame_bytes(sockets)
}

// --- Telemetry ---

pub type TelemetryTransport {
  Mist
  Ewe
  Custom
}

pub type UpgradeOutcome {
  UpgradeSucceeded
  OriginRejected
  VersionRejected
  AuthenticationRejected
  CapacityRejected
  ClientIpUnavailable
  ClientIpExtractionFailed
  HandshakeFailed
}

pub type FrameKind {
  TextFrame
  BinaryFrame
}

pub type FrameOutcome {
  FrameRouted
  FrameOversized
  FrameRateLimited
  FrameDecodeFailed
  FrameAdmissionRejected
}

pub opaque type Telemetry {
  Telemetry(enabled: Bool, transport: telemetry.Transport)
}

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

pub fn telemetry_start(context: Telemetry) -> Int {
  use <- bool.guard(when: !context.enabled, return: 0)
  telemetry.start_time()
}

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

pub fn socket_disconnected(
  sockets sockets: Sockets,
  socket_id socket_id: String,
) -> Nil {
  beryl.app_dispatch(sockets).socket_disconnected(socket_id)
}

// --- Inbound routing ---

pub fn route_decoded(
  sockets sockets: Sockets,
  socket_id socket_id: String,
  message message: codec.Inbound,
) -> Result(Nil, overload.AdmissionError) {
  beryl.app_dispatch(sockets).route_decoded(socket_id, message)
}

pub fn route_decoded_binary(
  sockets sockets: Sockets,
  socket_id socket_id: String,
  message message: codec.Inbound,
) -> Result(Nil, overload.AdmissionError) {
  beryl.app_dispatch(sockets).route_decoded_binary(socket_id, message)
}

pub fn route_binary(
  sockets sockets: Sockets,
  socket_id socket_id: String,
  data data: BitArray,
) -> Result(Nil, overload.AdmissionError) {
  beryl.app_dispatch(sockets).route_binary(socket_id, data)
}

// --- Configuration ---

pub fn active_codec(sockets: Sockets) -> codec.Codec {
  beryl.configured_codec(sockets)
}

// --- Connection ownership ---

pub fn runtime_pid(sockets: Sockets) -> Result(process.Pid, Nil) {
  beryl.app_runtime_pid(sockets)
}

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
