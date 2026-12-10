
import beryl/overload
import gleam/bool
import gleam/int
import rasa/monotonic

pub type Transport {
  Mist
  Ewe
  Custom
}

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

pub type TransportFrameOutcome {
  FrameRouted
  FrameOversized
  FrameRateLimited
  FrameDecodeFailed
  FrameAdmissionRejected
}

pub type FrameKind {
  TextFrame
  BinaryFrame
}

pub type MessageKind {
  TextMessage
  BinaryMessage
  InfoMessage
  PresenceMessage
  HeartbeatMessage
}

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

pub type DisconnectReason {
  NormalDisconnect
  HeartbeatTimeout
  ShutdownDisconnect
  CallbackDisconnect
  AdmissionDisconnect
  SocketProcessDown
  EncodingDisconnect
}

pub type BroadcastOrigin {
  Local
  Remote
}

pub type QueueOutcome {
  QueueChanged
  QueueRejected
}

pub type Event {
  QueueOccupancy(occupancy: overload.Occupancy, outcome: QueueOutcome)
  TransportUpgradeStop(
    duration: Int,
    transport: Transport,
    outcome: TransportUpgradeOutcome,
  )
  TransportFrameStop(
    duration: Int,
    bytes: Int,
    transport: Transport,
    kind: FrameKind,
    outcome: TransportFrameOutcome,
  )
  SocketConnected
  SocketDisconnected(
    duration: Int,
    joined_channels: Int,
    reason: DisconnectReason,
  )
  ChannelJoinStop(duration: Int, outcome: JoinOutcome)
  ChannelMessageStop(
    duration: Int,
    kind: MessageKind,
    outcome: MessageOutcome,
    callback_result: CallbackResult,
  )
  BroadcastStop(duration: Int, recipients: Int, origin: BroadcastOrigin)
  PresenceSyncRejected
}

@external(erlang, "beryl_telemetry_ffi", "execute")
fn execute(event: Event) -> Nil

@external(erlang, "beryl_telemetry_ffi", "mailbox_length")
fn current_mailbox_length() -> Int

fn monotonic_time() -> Int {
  monotonic.time(monotonic.Native)
}

pub fn emit(enabled: Bool, event: Event) -> Nil {
  use <- bool.guard(when: !enabled, return: Nil)
  execute(event)
}

pub fn start_time() -> Int {
  monotonic_time()
}

pub fn duration_since(started_at: Int) -> Int {
  monotonic_time()
  |> fn(now) { int.max(now - started_at, 0) }
}

pub fn mailbox_length() -> Int {
  current_mailbox_length()
}
