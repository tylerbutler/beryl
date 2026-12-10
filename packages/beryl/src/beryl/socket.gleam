
import beryl/overload.{type AdmissionError}
import beryl/presence.{type PresenceEntry}
import beryl/wire/codec
import gleam/dynamic.{type Dynamic}
import gleam/erlang/reference.{type Reference}
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}

pub opaque type JoinReference {
  JoinReference(
    topic: String,
    join_reference: Option(String),
    message_reference: Option(String),
    token: Reference,
  )
}

pub opaque type ReplyReference {
  ReplyReference(
    topic: String,
    join_reference: Option(String),
    message_reference: Option(String),
    token: Reference,
  )
}

@internal
pub fn make_join_reference(
  topic topic: String,
  join_reference join_reference: Option(String),
  message_reference message_reference: Option(String),
) -> JoinReference {
  JoinReference(
    topic: topic,
    join_reference: join_reference,
    message_reference: message_reference,
    token: reference.new(),
  )
}

@internal
pub fn make_reply_reference(
  topic topic: String,
  join_reference join_reference: Option(String),
  message_reference message_reference: Option(String),
) -> ReplyReference {
  ReplyReference(
    topic: topic,
    join_reference: join_reference,
    message_reference: message_reference,
    token: reference.new(),
  )
}

@internal
pub fn join_reference_topic(reference: JoinReference) -> String {
  reference.topic
}

@internal
pub fn reply_reference_topic(reference: ReplyReference) -> String {
  reference.topic
}

pub type StopReason {
  Normal
  Shutdown
  HeartbeatTimeout
  Errored(String)
  AdmissionRejected(AdmissionError)
  EncodingFailed(codec.EncodeError)
}

// #region input
pub type Input(message) {
  Join(topic: String, payload: Dynamic, reference: JoinReference)
  Message(
    topic: String,
    event: String,
    payload: Dynamic,
    reference: Option(ReplyReference),
  )
  Binary(topic: String, data: BitArray)
  Closed(topic: String, reason: StopReason)
  Info(message)
}

// #endregion input

pub type Next(model) {
  Next(model: model, effects: List(Effect))
  Stop(reason: StopReason)
}

pub type Effect {
  AcceptJoin(reference: JoinReference, reply: Option(Json))
  RejectJoin(reference: JoinReference, reason: Json)
  ReplyOk(reference: ReplyReference, payload: Json)
  ReplyError(reference: ReplyReference, payload: Json)
  DiscardReply(reference: ReplyReference)
  Push(topic: String, event: String, payload: Json)
  Broadcast(topic: String, event: String, payload: Json)
  BroadcastFrom(topic: String, event: String, payload: Json)
  PresenceTrack(topic: String, key: String, metadata: Json)
  PresenceUntrack(topic: String, key: String)
  PushPresence(
    topic: String,
    event: String,
    encode: fn(List(PresenceEntry)) -> Json,
  )
  BroadcastPresence(
    topic: String,
    event: String,
    encode: fn(List(PresenceEntry)) -> Json,
  )
  KickTopic(topic: String)
}

pub fn reply_ok(
  reference: Option(ReplyReference),
  payload: Json,
) -> List(Effect) {
  case reference {
    Some(reply_reference) -> [ReplyOk(reply_reference, payload)]
    None -> []
  }
}

pub fn reply_error(
  reference: Option(ReplyReference),
  payload: Json,
) -> List(Effect) {
  case reference {
    Some(reply_reference) -> [ReplyError(reply_reference, payload)]
    None -> []
  }
}

pub fn discard_reply(reference: Option(ReplyReference)) -> List(Effect) {
  case reference {
    Some(reply_reference) -> [DiscardReply(reply_reference)]
    None -> []
  }
}

pub type ConnectSeed {
  ConnectSeed(
    path: String,
    query: List(#(String, String)),
    headers: List(#(String, String)),
    metadata: List(#(String, String)),
  )
}

pub fn empty_seed() -> ConnectSeed {
  ConnectSeed(path: "", query: [], headers: [], metadata: [])
}

pub opaque type Sender(message) {
  Sender(
    send: fn(message) -> Result(Nil, AdmissionError),
    snapshot: fn() -> Result(overload.Occupancy, AdmissionError),
  )
}

@internal
pub fn make_sender(
  send: fn(message) -> Result(Nil, AdmissionError),
  snapshot: fn() -> Result(overload.Occupancy, AdmissionError),
) -> Sender(message) {
  Sender(send, snapshot)
}

pub fn queue_snapshot(
  sender: Sender(message),
) -> Result(overload.Occupancy, AdmissionError) {
  sender.snapshot()
}

pub fn notify(
  sender: Sender(message),
  message: message,
) -> Result(Nil, AdmissionError) {
  sender.send(message)
}

pub type ConnectInfo(message) {
  ConnectInfo(
    socket_id: String,
    seed: ConnectSeed,
    self: Sender(message),
  )
}

// ---------------------------------------------------------------------------
// Topic worker interface
//
// These package-internal types connect the runtime to `beryl/channel`. The
// runtime starts one worker for each accepted join. The worker owns one topic
// and runs its callbacks. The socket actor applies the effects from the
// worker. Raw dispatch (`beryl.supervised`) does not use these types because
// its model contains all topics for one socket.
// ---------------------------------------------------------------------------

@internal
pub type Mail =
  fn() -> Nil

@internal
pub type WorkerContext {
  WorkerContext(
    socket_id: String,
    seed: ConnectSeed,
    topic: String,
    payload: Dynamic,
    deliver: fn(Mail) -> Result(Nil, AdmissionError),
    queue_snapshot: fn() -> Result(overload.Occupancy, AdmissionError),
  )
}

@internal
pub type Worker {
  Worker(
    on_message: fn(String, Dynamic, Option(ReplyReference)) -> WorkerStep,
    on_info: fn(Mail) -> WorkerStep,
    on_presence: Option(fn(presence.Event) -> WorkerStep),
    on_terminate: fn(StopReason) -> List(Effect),
  )
}

@internal
pub type WorkerStep {
  WorkerContinue(next: Worker, effects: List(Effect))
  WorkerClose(effects: List(Effect))
}

@internal
pub type WorkerOutcome {
  WorkerAccepted(reply: Option(Json), effects: List(Effect), worker: Worker)
  WorkerRejected(reason: Json)
}
