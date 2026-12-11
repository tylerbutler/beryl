//// Typed socket events, effects, opaque reply/join references, and sender
//// handles for `beryl`'s app-dispatch runtime.
////
//// Applications implement `init(ConnectInfo(message))` and
//// `update(model, Input(message)) -> Next(model)` callbacks passed to
//// `beryl.supervised`. The runtime delivers `Input` events and executes the
//// returned `Effect` list in order.
////
//// ## Example
////
//// ```gleam
//// import beryl/socket
//// import gleam/json
//// import gleam/option.{None}
////
//// pub fn update(model: String, input: socket.Input(Nil)) -> socket.Next(String) {
////   case input {
////     socket.Join(topic: "room:lobby", reference: ref, ..) ->
////       socket.Next(model, [socket.AcceptJoin(ref, None)])
////     socket.Join(reference: ref, ..) ->
////       socket.Next(model, [
////         socket.RejectJoin(
////           ref,
////           json.object([#("reason", json.string("unauthorized"))]),
////         ),
////       ])
////     socket.Message(topic: topic, event: "shout", reference: ref, ..) ->
////       socket.Next(model, [
////         socket.BroadcastFrom(topic, "shout", json.object([#("from", json.string(model))])),
////         ..socket.reply_ok(ref, json.object([]))
////       ])
////     socket.Message(reference: ref, ..) ->
////       socket.Next(model, socket.discard_reply(ref))
////     socket.Binary(..) | socket.Closed(..) | socket.Info(_) ->
////       socket.Next(model, [])
////   }
//// }
//// ```

import beryl/overload.{type AdmissionError}
import beryl/presence.{type PresenceEntry}
import beryl/wire/codec
import gleam/dynamic.{type Dynamic}
import gleam/erlang/reference.{type Reference}
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}

/// Opaque single-use capability identifying a pending channel join request.
///
/// Pass the exact `JoinReference` received in `Join` to `AcceptJoin` or
/// `RejectJoin`. Each reference holds a unique runtime token so stale or
/// superseded join requests cannot be answered by mistake.
pub opaque type JoinReference {
  JoinReference(
    topic: String,
    join_reference: Option(String),
    message_reference: Option(String),
    token: Reference,
  )
}

/// Opaque single-use capability identifying a client message awaiting a reply.
///
/// Pass the exact `ReplyReference` received in `Message` to `ReplyOk`,
/// `ReplyError`, or `DiscardReply`.
pub opaque type ReplyReference {
  ReplyReference(
    topic: String,
    join_reference: Option(String),
    message_reference: Option(String),
    token: Reference,
  )
}

/// Creates a fresh `JoinReference` tagged with a unique runtime reference.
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

/// Creates a fresh `ReplyReference` tagged with a unique runtime reference.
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

/// Returns the topic associated with a `JoinReference`.
@internal
pub fn join_reference_topic(reference: JoinReference) -> String {
  reference.topic
}

/// Returns the topic associated with a `ReplyReference`.
@internal
pub fn reply_reference_topic(reference: ReplyReference) -> String {
  reference.topic
}

/// Reason a channel membership or socket connection closed.
pub type StopReason {
  /// Client left the topic or disconnected cleanly.
  Normal
  /// Runtime or application requested an orderly shutdown (for example
  /// `KickTopic`, `beryl.stop`, or `Stop(Shutdown)`).
  Shutdown
  /// Client failed to send a heartbeat before the configured timeout elapsed.
  HeartbeatTimeout
  /// Channel or socket terminated due to an error or crash described by the
  /// string.
  Errored(String)
  /// A required work-queue admission failed with `AdmissionError`.
  AdmissionRejected(AdmissionError)
  /// The active wire codec failed to encode an outbound frame.
  EncodingFailed(codec.EncodeError)
}

// #region input
/// Typed events delivered to an app-dispatch socket's `update` callback.
pub type Input(message) {
  /// Client requested to join `topic` with `payload`. Answer `reference` with
  /// `AcceptJoin` or `RejectJoin`.
  Join(topic: String, payload: Dynamic, reference: JoinReference)
  /// Client sent an application event `event` with `payload` on an established
  /// `topic`. `reference` is `Some` when the client included a reply reference.
  Message(
    topic: String,
    event: String,
    payload: Dynamic,
    reference: Option(ReplyReference),
  )
  /// Client sent a raw binary WebSocket frame when the active codec has no
  /// binary decoder configured.
  Binary(topic: String, data: BitArray)
  /// Membership on `topic` closed for `reason`.
  Closed(topic: String, reason: StopReason)
  /// Application-defined message delivered via `notify` on the socket's
  /// `Sender(message)`.
  Info(message)
}

// #endregion input

/// Return value from a socket's `update` callback.
pub type Next(model) {
  /// Keep the socket running with `model` and execute `effects` in order.
  Next(model: model, effects: List(Effect))
  /// Terminate the socket connection with `reason`.
  Stop(reason: StopReason)
}

/// Declarative side effects returned by `init` and `update` and executed in
/// order by the runtime.
pub type Effect {
  /// Authorizes the pending join for `reference`, sending `reply` (or `{}`
  /// when `None`) as the `"ok"` join response once admission succeeds.
  AcceptJoin(reference: JoinReference, reply: Option(Json))
  /// Rejects the pending join for `reference` with an `"error"` reply
  /// containing `reason`.
  RejectJoin(reference: JoinReference, reason: Json)
  /// Sends an `"ok"` reply with `payload` for `reference`.
  ReplyOk(reference: ReplyReference, payload: Json)
  /// Sends an `"error"` reply with `payload` for `reference`.
  ReplyError(reference: ReplyReference, payload: Json)
  /// Releases `reference` without sending a reply frame.
  DiscardReply(reference: ReplyReference)
  /// Pushes `event` with `payload` directly to this socket on `topic`.
  Push(topic: String, event: String, payload: Json)
  /// Broadcasts `event` with `payload` to every subscriber on `topic`,
  /// including this socket.
  Broadcast(topic: String, event: String, payload: Json)
  /// Broadcasts `event` with `payload` to every subscriber on `topic` except
  /// this socket.
  BroadcastFrom(topic: String, event: String, payload: Json)
  /// Tracks `key` with `metadata` in the runtime's configured presence actor
  /// on `topic`, bound to this socket's lifecycle.
  PresenceTrack(topic: String, key: String, metadata: Json)
  /// Untracks `key` on `topic` from the runtime's configured presence actor.
  PresenceUntrack(topic: String, key: String)
  /// Reads the current presence entries for `topic`, encodes them with
  /// `encode`, and pushes `event` directly to this socket.
  PushPresence(
    topic: String,
    event: String,
    encode: fn(List(PresenceEntry)) -> Json,
  )
  /// Reads the current presence entries for `topic`, encodes them with
  /// `encode`, and broadcasts `event` to all subscribers on `topic`.
  BroadcastPresence(
    topic: String,
    event: String,
    encode: fn(List(PresenceEntry)) -> Json,
  )
  /// Begins closing this socket's membership on `topic`.
  KickTopic(topic: String)
}

/// Convenience helper returning `[ReplyOk(ref, payload)]` when `reference` is
/// `Some(ref)`, or `[]` when `None`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/socket
/// import gleam/json
/// import gleam/list
/// import gleam/option.{type Option}
///
/// fn handle_ping(topic: String, reply: Option(socket.ReplyReference)) {
///   list.flatten([
///     [socket.Push(topic, "pong", json.object([]))],
///     socket.reply_ok(reply, json.object([#("status", json.string("ok"))])),
///   ])
/// }
/// ```
pub fn reply_ok(
  reference: Option(ReplyReference),
  payload: Json,
) -> List(Effect) {
  case reference {
    Some(reply_reference) -> [ReplyOk(reply_reference, payload)]
    None -> []
  }
}

/// Convenience helper returning `[ReplyError(ref, payload)]` when `reference`
/// is `Some(ref)`, or `[]` when `None`.
pub fn reply_error(
  reference: Option(ReplyReference),
  payload: Json,
) -> List(Effect) {
  case reference {
    Some(reply_reference) -> [ReplyError(reply_reference, payload)]
    None -> []
  }
}

/// Convenience helper returning `[DiscardReply(ref)]` when `reference` is
/// `Some(ref)`, or `[]` when `None`.
pub fn discard_reply(reference: Option(ReplyReference)) -> List(Effect) {
  case reference {
    Some(reply_reference) -> [DiscardReply(reply_reference)]
    None -> []
  }
}

/// HTTP handshake context captured by the transport during WebSocket upgrade
/// and passed to socket initialization inside `ConnectInfo`.
pub type ConnectSeed {
  ConnectSeed(
    /// Request path from the WebSocket upgrade handshake.
    path: String,
    /// Decoded query parameters from the upgrade URL.
    query: List(#(String, String)),
    /// HTTP headers from the upgrade request.
    headers: List(#(String, String)),
    /// Application-defined key/value metadata returned by `on_connect`.
    metadata: List(#(String, String)),
  )
}

/// Returns an empty `ConnectSeed` with an empty path and empty lists.
pub fn empty_seed() -> ConnectSeed {
  ConnectSeed(path: "", query: [], headers: [], metadata: [])
}

/// Typed, admission-controlled handle for sending `Info(message)` inputs to a
/// socket from other processes or timers.
pub opaque type Sender(message) {
  Sender(
    send: fn(message) -> Result(Nil, AdmissionError),
    snapshot: fn() -> Result(overload.Occupancy, AdmissionError),
  )
}

/// Constructs a `Sender` wrapping queue admission and occupancy snapshot
/// callbacks.
@internal
pub fn make_sender(
  send: fn(message) -> Result(Nil, AdmissionError),
  snapshot: fn() -> Result(overload.Occupancy, AdmissionError),
) -> Sender(message) {
  Sender(send, snapshot)
}

/// Returns a point-in-time `overload.Occupancy` snapshot for the socket queue
/// targeted by `sender`.
pub fn queue_snapshot(
  sender: Sender(message),
) -> Result(overload.Occupancy, AdmissionError) {
  sender.snapshot()
}

/// Enqueues `message` to be delivered as `Info(message)` to the socket owned
/// by `sender`.
///
/// Returns `Error(AdmissionError)` if the socket is closed, unavailable, or
/// its queue is overloaded.
///
/// ## Examples
///
/// ```gleam
/// import beryl/socket
///
/// type AppMessage {
///   Refresh
/// }
///
/// fn request_refresh(sender: socket.Sender(AppMessage)) {
///   socket.notify(sender, Refresh)
/// }
/// ```
pub fn notify(
  sender: Sender(message),
  message: message,
) -> Result(Nil, AdmissionError) {
  sender.send(message)
}

/// Connection metadata passed to the application's `init` callback when a
/// socket is admitted.
pub type ConnectInfo(message) {
  ConnectInfo(
    /// Unique identifier generated for this WebSocket connection.
    socket_id: String,
    /// Handshake path, query parameters, headers, and `on_connect` metadata.
    seed: ConnectSeed,
    /// Typed sender for delivering `Info(message)` events to this socket.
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

/// Deferred thunk delivered to a channel worker's `on_info` callback.
@internal
pub type Mail =
  fn() -> Nil

/// Context supplied by the runtime when starting a per-topic `Worker`.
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

/// Closure-backed per-topic worker executed by the socket actor for
/// `beryl/channel`.
@internal
pub type Worker {
  Worker(
    on_message: fn(String, Dynamic, Option(ReplyReference)) -> WorkerStep,
    on_info: fn(Mail) -> WorkerStep,
    on_presence: Option(fn(presence.Event) -> WorkerStep),
    on_terminate: fn(StopReason) -> List(Effect),
  )
}

/// Transition returned by a `Worker` callback.
@internal
pub type WorkerStep {
  /// Replace the worker with `next` and execute `effects`.
  WorkerContinue(next: Worker, effects: List(Effect))
  /// Execute `effects` and close this topic membership.
  WorkerClose(effects: List(Effect))
}

/// Result of a per-topic `Worker` join handler.
@internal
pub type WorkerOutcome {
  /// Join succeeded with optional `reply`, initial `effects`, and `worker`.
  WorkerAccepted(reply: Option(Json), effects: List(Effect), worker: Worker)
  /// Join was rejected with JSON error `reason`.
  WorkerRejected(reason: Json)
}
