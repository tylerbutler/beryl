//// Internal telemetry event schema and dispatch facade over Erlang `:telemetry`
//// (`beryl_telemetry_ffi`).
////
//// Each `Event` variant maps to a fixed `:telemetry` event list under
//// `[beryl, ...]` with monotonic native-unit durations where applicable:
//// - `QueueOccupancy` -> `[beryl, queue, occupancy]`
//// - `TransportUpgradeStop` -> `[beryl, transport, upgrade, stop]`
//// - `TransportFrameStop` -> `[beryl, transport, frame, stop]`
//// - `SocketConnected` -> `[beryl, socket, connected]`
//// - `SocketDisconnected` -> `[beryl, socket, disconnected]`
//// - `ChannelJoinStop` -> `[beryl, channel, join, stop]`
//// - `ChannelMessageStop` -> `[beryl, channel, message, stop]`
//// - `BroadcastStop` -> `[beryl, broadcast, stop]`
//// - `PresenceSyncRejected` -> `[beryl, presence, sync, rejected]`

import beryl/overload
import gleam/bool
import gleam/int
import rasa/monotonic

/// WebSocket transport adapter tag reported in transport telemetry metadata
/// (`mist`, `ewe`, or `custom`).
pub type Transport {
  Mist
  Ewe
  Custom
}

/// Outcome metadata value for `[beryl, channel, join, stop]` events.
pub type JoinOutcome {
  JoinAccepted
  JoinHandlerRejected
  JoinNoHandler
  JoinInvalidTopic
  JoinTopicLimit
  JoinRateLimited
  JoinCallbackFailed
  JoinAdmissionRejected
  JoinSocketMissing
}

/// Outcome metadata value for `[beryl, channel, message, stop]` events.
pub type MessageOutcome {
  MessageHandled
  MessageUnjoined
  MessageStale
  MessageInvalid
  MessageRateLimited
  MessageCallbackFailed
  MessageAdmissionRejected
  MessageSocketMissing
}

/// Outcome metadata value for `[beryl, transport, upgrade, stop]` events.
pub type TransportUpgradeOutcome {
  UpgradeSucceeded
  OriginRejected
  VersionRejected
  AuthenticationRejected
  CapacityRejected
  ClientIpUnavailable
  ClientIpExtractionFailed
  HandshakeFailed
}

/// Outcome metadata value for `[beryl, transport, frame, stop]` events.
pub type TransportFrameOutcome {
  FrameRouted
  FrameOversized
  FrameRateLimited
  FrameDecodeFailed
  FrameAdmissionRejected
}

/// WebSocket frame kind reported as `frame_type` (`text` or `binary`).
pub type FrameKind {
  TextFrame
  BinaryFrame
}

/// Routed message kind reported on `[beryl, channel, message, stop]` events.
pub type MessageKind {
  TextMessage
  BinaryMessage
  InfoMessage
  PresenceMessage
  HeartbeatMessage
}

/// Handler effect summary reported as `callback_result` on message stop events.
pub type CallbackResult {
  NotApplicable
  NoReply
  Reply
  ReplyError
  Push
  Stop
  CallbackFailed
  CallbackAdmissionRejected
}

/// Disconnect cause reported as `reason` on `[beryl, socket, disconnected]`.
pub type DisconnectReason {
  NormalDisconnect
  HeartbeatTimeout
  ShutdownDisconnect
  CallbackDisconnect
  AdmissionDisconnect
  SocketProcessDown
  EncodingDisconnect
}

/// Origin tag (`local` or `remote`) on `[beryl, broadcast, stop]` events.
pub type BroadcastOrigin {
  Local
  Remote
}

/// Outcome tag (`changed` or `rejected`) on `[beryl, queue, occupancy]` events.
pub type QueueOutcome {
  QueueChanged
  QueueRejected
}

/// Typed internal telemetry events translated by `beryl_telemetry_ffi:execute/1`
/// into `:telemetry:execute/3` calls.
pub type Event {
  /// Emits `[beryl, queue, occupancy]` with full `overload.Occupancy` counters.
  QueueOccupancy(occupancy: overload.Occupancy, outcome: QueueOutcome)
  /// Emits `[beryl, transport, upgrade, stop]` with native-unit `duration`.
  TransportUpgradeStop(
    duration: Int,
    transport: Transport,
    outcome: TransportUpgradeOutcome,
  )
  /// Emits `[beryl, transport, frame, stop]` with native-unit `duration` and
  /// payload `bytes`.
  TransportFrameStop(
    duration: Int,
    bytes: Int,
    transport: Transport,
    kind: FrameKind,
    outcome: TransportFrameOutcome,
  )
  /// Emits `[beryl, socket, connected]` with `count => 1`.
  SocketConnected
  /// Emits `[beryl, socket, disconnected]` with lifetime `duration`, active
  /// `joined_channels` count, and `reason`.
  SocketDisconnected(
    duration: Int,
    joined_channels: Int,
    reason: DisconnectReason,
  )
  /// Emits `[beryl, channel, join, stop]` with native-unit `duration`.
  ChannelJoinStop(duration: Int, outcome: JoinOutcome)
  /// Emits `[beryl, channel, message, stop]` with native-unit `duration`,
  /// `kind`, `outcome`, and `callback_result`.
  ChannelMessageStop(
    duration: Int,
    kind: MessageKind,
    outcome: MessageOutcome,
    callback_result: CallbackResult,
  )
  /// Emits `[beryl, broadcast, stop]` with native-unit `duration`, recipient
  /// count, and `Local` or `Remote` origin.
  BroadcastStop(duration: Int, recipients: Int, origin: BroadcastOrigin)
  /// Emits `[beryl, presence, sync, rejected]` with `reason => same_replica`.
  PresenceSyncRejected
}

@external(erlang, "beryl_telemetry_ffi", "execute")
fn execute(event: Event) -> Nil

@external(erlang, "beryl_telemetry_ffi", "mailbox_length")
fn current_mailbox_length() -> Int

fn monotonic_time() -> Int {
  monotonic.time(monotonic.Native)
}

/// Emits `event` via `:telemetry:execute/3` when `enabled` is `True`; no-op
/// when `False`.
pub fn emit(enabled: Bool, event: Event) -> Nil {
  use <- bool.guard(when: !enabled, return: Nil)
  execute(event)
}

/// Captures the current monotonic timestamp in BEAM native time units for
/// pairing with `duration_since`.
pub fn start_time() -> Int {
  monotonic_time()
}

/// Returns the non-negative elapsed BEAM native time units since `started_at`.
pub fn duration_since(started_at: Int) -> Int {
  monotonic_time()
  |> fn(now) { int.max(now - started_at, 0) }
}

/// Returns the calling process's current BEAM `message_queue_len`.
pub fn mailbox_length() -> Int {
  current_mailbox_length()
}
