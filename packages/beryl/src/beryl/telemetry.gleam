//// Internal telemetry event schema and dispatch facade over Erlang `:telemetry`
//// (`beryl_telemetry_ffi`).
////
//// Each `Event` variant maps to a fixed `:telemetry` event name under
//// `[beryl, ...]` with monotonic BEAM native-unit durations where measured:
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

/// WebSocket transport adapter tag emitted as `transport` metadata.
pub type Transport {
  /// Mist transport adapter (emitted as atom `mist`).
  Mist
  /// Ewe transport adapter (emitted as atom `ewe`).
  Ewe
  /// Custom transport adapter (emitted as atom `custom`).
  Custom
}

/// Outcome metadata value for `[beryl, channel, join, stop]` events.
pub type JoinOutcome {
  /// Application accepted the join (atom `accepted`).
  JoinAccepted
  /// Application rejected the join (atom `handler_rejected`).
  JoinHandlerRejected
  /// No channel handler matched the topic (atom `no_handler`).
  JoinNoHandler
  /// Topic failed validation or length checks (atom `invalid_topic`).
  JoinInvalidTopic
  /// Socket reached `max_joined_topics_per_socket` (atom `topic_limit`).
  JoinTopicLimit
  /// Per-socket join rate limiter rejected the join (atom `rate_limited`).
  JoinRateLimited
  /// Join handler crashed inside the rescue boundary (atom `callback_error`).
  JoinCallbackFailed
  /// Queue or effect admission rejected the join (atom `admission_rejected`).
  JoinAdmissionRejected
  /// Socket was no longer registered when the join arrived (atom `socket_missing`).
  JoinSocketMissing
}

/// Outcome metadata value for `[beryl, channel, message, stop]` events.
pub type MessageOutcome {
  /// Message routed and processed without rejection (atom `handled`).
  MessageHandled
  /// Socket had not joined the message's topic (atom `unjoined`).
  MessageUnjoined
  /// Message included a stale `join_ref` for the topic (atom `stale`).
  MessageStale
  /// Message topic or event name failed validation (atom `invalid`).
  MessageInvalid
  /// Per-socket or per-topic rate limiter rejected the message (atom `rate_limited`).
  MessageRateLimited
  /// Message handler crashed inside the rescue boundary (atom `callback_error`).
  MessageCallbackFailed
  /// Queue or effect admission rejected the message (atom `admission_rejected`).
  MessageAdmissionRejected
  /// Socket was no longer registered when the message arrived (atom `socket_missing`).
  MessageSocketMissing
}

/// Outcome metadata value for `[beryl, transport, upgrade, stop]` events.
pub type TransportUpgradeOutcome {
  /// HTTP upgrade passed all checks and admitted the socket (atom `success`).
  UpgradeSucceeded
  /// Origin header violated the configured origin policy (atom `origin_rejected`).
  OriginRejected
  /// Requested protocol version was not supported (atom `version_rejected`).
  VersionRejected
  /// `on_connect` rejected the connection (atom `authentication_rejected`).
  AuthenticationRejected
  /// Connection limiter rejected the upgrade (atom `capacity_rejected`).
  CapacityRejected
  /// Client IP was required by connection limits but absent (atom `client_ip_unavailable`).
  ClientIpUnavailable
  /// Client IP extraction failed during upgrade (atom `client_ip_extraction_failed`).
  ClientIpExtractionFailed
  /// Transport WebSocket handshake failed after admission checks (atom `handshake_failed`).
  HandshakeFailed
}

/// Outcome metadata value for `[beryl, transport, frame, stop]` events.
pub type TransportFrameOutcome {
  /// Frame decoded and handed off to the socket runtime (atom `routed`).
  FrameRouted
  /// Frame exceeded `max_inbound_frame_bytes` (atom `oversized`).
  FrameOversized
  /// Per-connection frame rate limiter rejected the frame (atom `rate_limited`).
  FrameRateLimited
  /// Wire codec failed to decode the frame (atom `decode_failed`).
  FrameDecodeFailed
  /// Socket work queue rejected the decoded frame (atom `admission_rejected`).
  FrameAdmissionRejected
}

/// WebSocket frame kind emitted as `frame_type` metadata.
pub type FrameKind {
  /// Text WebSocket frame (atom `text`).
  TextFrame
  /// Binary WebSocket frame (atom `binary`).
  BinaryFrame
}

/// Routed message kind emitted as `kind` metadata on
/// `[beryl, channel, message, stop]` events.
pub type MessageKind {
  /// Text channel message (atom `text`).
  TextMessage
  /// Binary channel message or raw binary frame (atom `binary`).
  BinaryMessage
  /// Typed application `Info` message (atom `info`).
  InfoMessage
  /// Presence event or diff message (atom `presence`).
  PresenceMessage
  /// Protocol heartbeat frame on topic `"phoenix"` (atom `heartbeat`).
  HeartbeatMessage
}

/// Effect summary emitted as `callback_result` metadata on
/// `[beryl, channel, message, stop]` events.
pub type CallbackResult {
  /// No application callback ran for this message (atom `not_applicable`).
  NotApplicable
  /// Callback ran and emitted no reply, push, or stop effect (atom `no_reply`).
  NoReply
  /// Callback emitted an `ok` reply (atom `reply`).
  Reply
  /// Callback emitted an `error` reply (atom `reply_error`).
  ReplyError
  /// Callback emitted a push or broadcast effect without a reply (atom `push`).
  Push
  /// Callback requested socket or channel stop (atom `stop`).
  Stop
  /// Callback crashed inside the rescue boundary (atom `failed`).
  CallbackFailed
  /// Callback effects exceeded admission limits (atom `admission_rejected`).
  CallbackAdmissionRejected
}

/// Disconnect cause emitted as `reason` metadata on
/// `[beryl, socket, disconnected]` events.
pub type DisconnectReason {
  /// Client or server closed the socket cleanly (atom `normal`).
  NormalDisconnect
  /// Client failed to send a heartbeat before timeout (atom `heartbeat_timeout`).
  HeartbeatTimeout
  /// Runtime stopped during graceful app shutdown (atom `shutdown`).
  ShutdownDisconnect
  /// Application callback crashed or aborted the socket (atom `callback_error`).
  CallbackDisconnect
  /// Work-queue or effect admission rejection closed the socket (atom `admission_rejected`).
  AdmissionDisconnect
  /// Socket or transport process exited unexpectedly (atom `socket_process_down`).
  SocketProcessDown
  /// Outbound codec encoding failed (atom `encoding_error`).
  EncodingDisconnect
}

/// Broadcast source emitted as `origin` metadata on `[beryl, broadcast, stop]`.
pub type BroadcastOrigin {
  /// Broadcast originated on this BEAM node (atom `local`).
  Local
  /// Broadcast arrived over `beryl/pubsub` from another node (atom `remote`).
  Remote
}

/// Change kind emitted as `outcome` metadata on `[beryl, queue, occupancy]`.
pub type QueueOutcome {
  /// Queue occupancy changed after enqueue, dequeue, or release (atom `changed`).
  QueueChanged
  /// Queue rejected an admission request (atom `rejected`).
  QueueRejected
}

/// Typed internal telemetry events translated by `beryl_telemetry_ffi:execute/1`
/// into `:telemetry:execute/3` calls.
pub type Event {
  /// Emits `[beryl, queue, occupancy]` with measurements `items`, `bytes`,
  /// `high_items`, `high_bytes`, `oldest_age_milliseconds`, `rejected`,
  /// `cancelled`, `max_items`, `max_bytes` and metadata `boundary`, `outcome`.
  QueueOccupancy(occupancy: overload.Occupancy, outcome: QueueOutcome)
  /// Emits `[beryl, transport, upgrade, stop]` with measurements `count => 1`,
  /// `duration` and metadata `transport`, `outcome`.
  TransportUpgradeStop(
    duration: Int,
    transport: Transport,
    outcome: TransportUpgradeOutcome,
  )
  /// Emits `[beryl, transport, frame, stop]` with measurements `count => 1`,
  /// `duration`, `bytes` and metadata `transport`, `frame_type`, `outcome`.
  TransportFrameStop(
    duration: Int,
    bytes: Int,
    transport: Transport,
    kind: FrameKind,
    outcome: TransportFrameOutcome,
  )
  /// Emits `[beryl, socket, connected]` with measurement `count => 1` and
  /// empty metadata.
  SocketConnected
  /// Emits `[beryl, socket, disconnected]` with measurements `count => 1`,
  /// `duration`, `joined_channels` and metadata `reason`.
  SocketDisconnected(
    duration: Int,
    joined_channels: Int,
    reason: DisconnectReason,
  )
  /// Emits `[beryl, channel, join, stop]` with measurements `count => 1`,
  /// `duration` and metadata `outcome`.
  ChannelJoinStop(duration: Int, outcome: JoinOutcome)
  /// Emits `[beryl, channel, message, stop]` with measurements `count => 1`,
  /// `duration` and metadata `kind`, `outcome`, `callback_result`.
  ChannelMessageStop(
    duration: Int,
    kind: MessageKind,
    outcome: MessageOutcome,
    callback_result: CallbackResult,
  )
  /// Emits `[beryl, broadcast, stop]` with measurements `count => 1`,
  /// `duration`, `recipients` and metadata `origin`.
  BroadcastStop(duration: Int, recipients: Int, origin: BroadcastOrigin)
  /// Emits `[beryl, presence, sync, rejected]` with measurement `count => 1`
  /// and metadata `reason => same_replica`.
  PresenceSyncRejected
}

@external(erlang, "beryl_telemetry_ffi", "execute")
fn execute(event: Event) -> Nil

@external(erlang, "beryl_telemetry_ffi", "mailbox_length")
fn current_mailbox_length() -> Int

/// Reads the BEAM monotonic clock in native time units.
fn monotonic_time() -> Int {
  monotonic.time(monotonic.Native)
}

/// Emits `event` via `:telemetry:execute/3` when `enabled` is `True`. Does
/// nothing when `enabled` is `False`.
pub fn emit(enabled: Bool, event: Event) -> Nil {
  use <- bool.guard(when: !enabled, return: Nil)
  execute(event)
}

/// Captures the current monotonic timestamp in BEAM native time units for
/// pairing with `duration_since`.
pub fn start_time() -> Int {
  monotonic_time()
}

/// Returns non-negative elapsed BEAM native time units since `started_at`.
pub fn duration_since(started_at: Int) -> Int {
  monotonic_time()
  |> fn(now) { int.max(now - started_at, 0) }
}

/// Returns the calling process's current BEAM `message_queue_len`.
pub fn mailbox_length() -> Int {
  current_mailbox_length()
}
