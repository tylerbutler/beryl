//// Per-topic typed channel composition API built on top of beryl.
////
//// Define one `Handler` per topic pattern with `handler`, compose them in
//// `supervised`, and handle each joined topic in its own isolated state
//// machine with independent `state` and `info` types.
////
//// Phantom phase types (`Active` and `Closing`) restrict actions returned from
//// `on_terminate` so closing channels can broadcast or untrack presence,
//// while replies, direct pushes, and presence tracks are only permitted while
//// active.
////
//// ## Example
////
//// ```gleam
//// import beryl
//// import beryl/channel
//// import beryl/wire
//// import gleam/json
////
//// let room =
////   channel.handler("room:*", fn(join) {
////     case join.parameters {
////       [room_id] ->
////         channel.accept(room_id)
////         |> channel.on_message(fn(id, message) {
////           case message.event {
////             "ping" ->
////               channel.next(id, [
////                 channel.reply_ok(
////                   message.reply,
////                   json.object([#("room", json.string(id))]),
////                 ),
////               ])
////             _ -> channel.next(id, [channel.discard_reply(message.reply)])
////           }
////         })
////       _ -> channel.reject(json.object([#("reason", json.string("invalid room"))]))
////     }
////   })
////
//// let assert Ok(#(_sockets, _spec)) =
////   channel.supervised(beryl.config(wire.phoenix_codec()), handlers: [room])
//// ```
////
//// ## Type safety
////
//// A channel picks two types of its own: `state`, its private model, and
//// `info`, the type of server-side messages it accepts. Neither escapes:
//// [`handler`](#handler) seals both inside its registration closure, so the
//// resulting [`Handler`](#handler) is not generic and handlers with unrelated
//// `state` and `info` types compose in one list. The runtime does not erase
//// values to `Dynamic` or use unchecked coercion:
//// a closure carries each typed `info` value. Only the worker for the join
//// that created the closure can open it. After the join ends, the worker no
//// longer exists and the runtime drops the value.
////
//// ## Processes and ordering
////
//// Each accepted topic runs in its own worker process under a supervisor
//// that its socket actor owns. The socket actor owns the protocol state,
//// references, subscriptions, presence data, and frame writes. The worker runs
//// `join` during startup. The socket actor waits for a maximum of five
//// seconds. The worker also runs `on_message` and `on_info`, and sends its
//// actions to the socket actor.
////
//// The runtime applies action lists from left to right. Actions always target
//// the channel's own topic, except replies and discards: they follow the
//// supplied reply reference on the same socket. The runtime converts actions
//// to beryl's core `Effect` values and applies them in list order.
//// Action order is therefore wire order for one topic. beryl does not define
//// an order between different topics on one socket. Their workers run
//// concurrently, as Phoenix channel processes do. An asynchronous presence
//// effect can pause this socket while other sockets continue. The runtime
//// resumes the remaining actions after that effect completes.
////
//// A join's actions (see [`with_actions`](#with_actions)) are emitted with
//// the join acknowledgment, immediately after it: the socket is already
//// subscribed, so a push cannot precede its own join reply. This ordering
//// does not make an asynchronous presence mutation a cross-socket
//// reservation; use application-owned synchronous state for atomic
//// capacity checks.
////
//// The worker processes queued messages before a close. Thus, the runtime
//// still delivers a push or reply that the worker computed before a leave.
//// The runtime then applies [`on_terminate`](#on_terminate) actions in the
//// turn that closes the topic, after the channel instance is gone. Its
//// closing-phase action type permits only operations that remain meaningful
//// then.

import beryl
import beryl/overload
import beryl/presence
import beryl/presence/wire as presence_wire
import beryl/socket
import beryl/topic
import gleam/dynamic
import gleam/json
import gleam/list
import gleam/option
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/set
import palabres
import rasa/table

// ---------------------------------------------------------------------------
// Supervised channel system
// ---------------------------------------------------------------------------

/// Why building a channel-system child specification failed.
///
/// The function validates handler patterns before the core configuration. It
/// checks each pattern's syntax in registration order. It then checks for
/// exact duplicates in the same order. Overlapping patterns are allowed when
/// they are not identical because routing uses the first match.
pub type ChildSpecificationError {
  /// A handler used an invalid topic pattern.
  InvalidPattern(pattern: String, reason: topic.TopicError)
  /// Two handlers registered the exact same topic `pattern`.
  DuplicatePattern(pattern: String)
  /// The core `beryl.Config` failed eager validation.
  InvalidConfig(reason: beryl.ConfigError)
}

/// Build a channel system's supervision child specification for embedding
/// in an application's supervision tree.
///
/// Handlers are tried in list order, and the first pattern that matches the
/// join topic handles the join. A join that matches no handler is rejected
/// with `{"reason": "unmatched topic"}`.
///
/// Like `beryl.supervised`, this function reports only errors that it can
/// detect before the tree starts. It validates the handler table first and
/// then validates `beryl.Config`. You can use the returned `beryl.Sockets`
/// after the owning tree starts.
///
/// A successful call permanently allocates three Erlang registered-name
/// atoms, or five when the connection limiter is enabled, before the
/// supervisor starts. Dropping the specification does not reclaim them.
/// Construct it once per long-lived system and reuse it across supervised
/// restarts; restarting from the same specification allocates no new names.
///
/// For config-only checks, use `beryl.validate_config`, which allocates no
/// names. It validates only the core configuration, not handler patterns or
/// duplicate registrations. This constructor validates both.
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import beryl/channel
/// import beryl/wire
/// import gleam/otp/static_supervisor
///
/// let lobby = channel.handler("room:lobby", fn(_join) { channel.accept(Nil) })
/// let rooms = channel.handler("room:*", fn(_join) { channel.accept(Nil) })
///
/// let assert Ok(#(_sockets, beryl_spec)) =
///   channel.supervised(
///     beryl.config(wire.phoenix_codec()),
///     handlers: [lobby, rooms],
///   )
/// let assert Ok(_supervisor) =
///   static_supervisor.new(static_supervisor.OneForOne)
///   |> static_supervisor.add(beryl_spec)
///   |> static_supervisor.start()
/// ```
pub fn supervised(
  config: beryl.Config,
  handlers handlers: List(Handler),
) -> Result(
  #(beryl.Sockets, supervision.ChildSpecification(static_supervisor.Supervisor)),
  ChildSpecificationError,
) {
  use table <- result.try(compile(handlers))

  beryl.worker_child_spec(
    config,
    accepts: accepts_topic(table),
    open: open_topic(table),
  )
  |> result.map_error(InvalidConfig)
}

fn compile(
  handlers: List(Handler),
) -> Result(List(Registered), ChildSpecificationError) {
  let patterns = list.map(handlers, fn(handler) { handler.pattern })
  use _ <- result.try(list.try_each(patterns, validate_pattern))
  use _ <- result.try(check_duplicates(patterns, set.new()))
  Ok(table(handlers))
}

fn validate_pattern(
  pattern: String,
) -> Result(String, ChildSpecificationError) {
  topic.validate_pattern(pattern)
  |> result.map_error(fn(error) {
    InvalidPattern(pattern: pattern, reason: error)
  })
}

fn check_duplicates(
  patterns: List(String),
  seen: set.Set(String),
) -> Result(Nil, ChildSpecificationError) {
  case patterns {
    [] -> Ok(Nil)
    [pattern, ..rest] ->
      case set.contains(seen, pattern) {
        True -> Error(DuplicatePattern(pattern))
        False -> check_duplicates(rest, set.insert(seen, pattern))
      }
  }
}

// ---------------------------------------------------------------------------
// Server-side sends
// ---------------------------------------------------------------------------

/// A typed handle for sending server-side messages to one joined channel.
///
/// Get this handle from [`JoinContext`](#joincontext) in the `join` callback.
/// You can share it with any process. The channel's `on_info` callback
/// receives each message with its type intact.
///
/// A sender is scoped to the join that produced it. Sending reserves worker
/// capacity and returns an admission Result. A closed or stale sender returns
/// an error; it cannot send to a later join of the same topic.
///
/// ## Cost
///
/// A sealed function carries each message to the worker. The worker opens
/// the function and uses a selective receive in the same turn.
/// Function environments are not included in accounted bytes. Bound typed
/// message payloads in the application as well as configuring item limits.
pub opaque type Sender(info) {
  Sender(
    send: fn(info) -> Result(Nil, overload.AdmissionError),
    snapshot: fn() -> Result(overload.Occupancy, overload.AdmissionError),
  )
}

/// Returns a point-in-time `overload.Occupancy` snapshot for the topic
/// worker's queue targeted by `sender`.
pub fn queue_snapshot(
  sender: Sender(info),
) -> Result(overload.Occupancy, overload.AdmissionError) {
  sender.snapshot()
}

/// Send a typed server-side message to the channel that owns `sender`.
///
/// Each accepted call queues one message. The runtime does not combine sends.
/// The worker processes accepted messages in queue order.
///
/// `Ok(Nil)` confirms admission, not callback completion. Queue saturation,
/// oversized input, and a closed or unavailable worker return an error.
/// Rejection alone does not close the channel. See [`Sender`](#sender) for
/// delivery cost and the limits of sealed-message byte accounting.
///
/// ## Examples
///
/// ```gleam
/// import beryl/channel
///
/// type RoomInfo {
///   Tick(Int)
/// }
///
/// fn send_tick(sender: channel.Sender(RoomInfo), count: Int) {
///   channel.notify(sender, Tick(count))
/// }
/// ```
pub fn notify(
  sender: Sender(info),
  message: info,
) -> Result(Nil, overload.AdmissionError) {
  sender.send(message)
}

/// Information about one join attempt.
///
/// `parameters` contains wildcard captures in pattern order and is empty for
/// exact patterns. `self` is this channel's generation-scoped
/// [`Sender`](#sender), for scheduling a later turn.
pub type JoinContext(info) {
  JoinContext(
    /// Unique id of the socket that is joining.
    socket_id: String,
    /// HTTP handshake path, query parameters, headers, and `on_connect`
    /// metadata.
    seed: socket.ConnectSeed,
    /// Typed sender for delivering `info` messages to this joined channel.
    self: Sender(info),
    /// Concrete topic string the client requested to join.
    topic: String,
    /// Wildcard segments captured from `topic` by the handler's pattern.
    parameters: List(String),
    /// Decoded join payload supplied by the client.
    payload: dynamic.Dynamic,
  )
}

// ---------------------------------------------------------------------------
// Inputs
// ---------------------------------------------------------------------------

/// A client message delivered to a joined channel's `on_message` callback.
///
/// `reply` is present only when the client asked for a reply; pass it to
/// [`reply_ok`](#reply_ok), [`reply_error`](#reply_error), or
/// [`discard_reply`](#discard_reply).
/// A pending reference consumes socket capacity until you reply, discard it, or
/// close the topic. Keep the reference in your state if you will reply on a
/// later turn. [`stay`](#stay) and [`next`](#next) do not release it.
///
/// The exact live reference is a single-use capability on this socket. You
/// may pass it to a sibling topic's handler on the same socket to reply or
/// discard it. Replies retain the original topic, join reference, and message
/// reference. Guessed, stale, and cross-socket references have no effect;
/// reconstructing the wire fields does not recreate the capability.
pub type Message {
  Message(
    /// Event name sent by the client.
    event: String,
    /// The raw client payload, to decode with `gleam/dynamic/decode`.
    payload: dynamic.Dynamic,
    /// Present when the client requested a reply; answer with `reply_ok`,
    /// `reply_error`, or `discard_reply`.
    reply: option.Option(socket.ReplyReference),
  )
}

// ---------------------------------------------------------------------------
// Action builders
// ---------------------------------------------------------------------------

/// Phantom phase marker for actions allowed while a channel is active (join,
/// message, info, and presence callbacks).
pub opaque type Active {
  Active
}

/// Phantom phase marker for actions allowed while a channel is terminating
/// (`on_terminate`).
pub opaque type Closing {
  Closing
}

/// One operation on the channel's own topic, except replies and discards,
/// which follow the supplied reference on the same socket.
///
/// The phase parameter prevents [`on_terminate`](#on_terminate) from returning
/// active-only operations. Put actions in a list in wire order.
pub opaque type Action(phase) {
  PushAction(phase: phase, event: String, payload: json.Json)
  BroadcastAction(event: String, payload: json.Json)
  BroadcastFromAction(event: String, payload: json.Json)
  ReplyOkAction(
    phase: phase,
    reply: option.Option(socket.ReplyReference),
    payload: json.Json,
  )
  ReplyErrorAction(
    phase: phase,
    reply: option.Option(socket.ReplyReference),
    payload: json.Json,
  )
  DiscardReplyAction(phase: phase, reply: option.Option(socket.ReplyReference))
  PresenceTrackAction(phase: phase, key: String, metadata: json.Json)
  PresenceUntrackAction(key: String)
  PushPresenceAction(
    phase: phase,
    event: String,
    encode: fn(List(presence.PresenceEntry)) -> json.Json,
  )
  BroadcastPresenceAction(
    event: String,
    encode: fn(List(presence.PresenceEntry)) -> json.Json,
  )
}

/// Pushes `event` with `payload` directly to this socket on the joined topic.
pub fn push(event: String, payload: json.Json) -> Action(Active) {
  PushAction(Active, event, payload)
}

/// Broadcasts `event` with `payload` to every subscriber on the joined topic,
/// including this socket. Valid in both active and `on_terminate` callbacks.
pub fn broadcast(event: String, payload: json.Json) -> Action(phase) {
  BroadcastAction(event, payload)
}

/// Broadcasts `event` with `payload` to every subscriber on the joined topic
/// except this socket. Valid in both active and `on_terminate` callbacks.
pub fn broadcast_from(event: String, payload: json.Json) -> Action(phase) {
  BroadcastFromAction(event, payload)
}

/// Reply successfully when a client message supplied a reply handle.
///
/// A sibling topic's handler on the same socket may use the exact live
/// reference. The reply retains the original topic and correlation fields,
/// not the responding handler's topic. The reference is single-use; guessed,
/// stale, and cross-socket references have no effect.
///
/// [`option.None`](https://hexdocs.pm/gleam_stdlib/gleam/option.html#Option)
/// produces no effect.
pub fn reply_ok(
  reply: option.Option(socket.ReplyReference),
  payload: json.Json,
) -> Action(Active) {
  ReplyOkAction(Active, reply, payload)
}

/// Reply with an error when a client message supplied a reply handle.
///
/// A sibling topic's handler on the same socket may use the exact live
/// reference. The reply retains the original topic and correlation fields,
/// not the responding handler's topic. The reference is single-use; guessed,
/// stale, and cross-socket references have no effect.
///
/// [`option.None`](https://hexdocs.pm/gleam_stdlib/gleam/option.html#Option)
/// produces no effect.
pub fn reply_error(
  reply: option.Option(socket.ReplyReference),
  payload: json.Json,
) -> Action(Active) {
  ReplyErrorAction(Active, reply, payload)
}

/// Discard a client message reply handle without sending a wire reply.
///
/// Use this for messages the application intentionally will not answer.
/// A sibling topic's handler on the same socket may discard the exact live
/// reference. This releases the original request's capacity, not a request
/// on the responding handler's topic. The reference is single-use; guessed,
/// stale, and cross-socket references have no effect.
///
/// [`option.None`](https://hexdocs.pm/gleam_stdlib/gleam/option.html#Option)
/// produces no effect.
pub fn discard_reply(
  reply: option.Option(socket.ReplyReference),
) -> Action(Active) {
  DiscardReplyAction(Active, reply)
}

/// Track this socket's presence under `key` on this channel's topic and
/// broadcast the matching `presence_diff` join.
///
/// Requires a presence handle on the `Config` (`beryl.with_presence_handle`).
pub fn presence_track(key: String, metadata: json.Json) -> Action(Active) {
  PresenceTrackAction(Active, key, metadata)
}

/// Untracks `key` on the joined topic from the runtime's configured `Presence`
/// actor. Valid in both active and `on_terminate` callbacks.
pub fn presence_untrack(key: String) -> Action(phase) {
  PresenceUntrackAction(key)
}

/// Push a presence snapshot for this channel's topic to this socket.
///
/// `encode` runs when the action is applied, so it already sees any
/// earlier [`presence_track`](#presence_track) or
/// [`presence_untrack`](#presence_untrack) in the same list.
pub fn push_presence(
  event: String,
  encode: fn(List(presence.PresenceEntry)) -> json.Json,
) -> Action(Active) {
  PushPresenceAction(Active, event, encode)
}

/// Reads current presence entries on the joined topic, encodes them with
/// `encode`, and broadcasts `event` to all subscribers on the topic. Valid in
/// both active and `on_terminate` callbacks.
pub fn broadcast_presence(
  event: String,
  encode: fn(List(presence.PresenceEntry)) -> json.Json,
) -> Action(phase) {
  BroadcastPresenceAction(event, encode)
}

// ---------------------------------------------------------------------------
// Callback results
// ---------------------------------------------------------------------------

/// What a channel callback decided to do next.
///
/// Build one with [`next`](#next) or [`close`](#close). Use [`stay`](#stay)
/// when the state does not change and there are no actions.
pub opaque type Next(state) {
  NextContinue(state: state, actions: List(Action(Active)))
  NextClose(actions: List(Action(Active)))
}

/// Stay joined with the given state, applying `actions` in order.
///
/// Pending reply references remain charged unless an action replies or
/// discards them.
pub fn next(state: state, actions: List(Action(Active))) -> Next(state) {
  NextContinue(state: state, actions: actions)
}

/// Stay joined with the given state and no actions.
///
/// This does not release a message's reply reference. Use
/// `next(state, [discard_reply(message.reply)])` to ignore a client message.
pub fn stay(state: state) -> Next(state) {
  NextContinue(state: state, actions: [])
}

/// Leave this channel after applying `actions` in order.
///
/// The socket stays connected. Its other channels do not change. This
/// channel's [`on_terminate`](#on_terminate) callback still runs.
pub fn close(actions: List(Action(Active))) -> Next(state) {
  NextClose(actions: actions)
}

// ---------------------------------------------------------------------------
// Joined channels
// ---------------------------------------------------------------------------

type Callbacks(state, info) {
  Callbacks(
    message: fn(state, Message) -> Next(state),
    info: fn(state, info) -> Next(state),
    presence: option.Option(fn(state, presence.Event) -> Next(state)),
    terminate: fn(state, socket.StopReason) -> List(Action(Closing)),
  )
}

fn callbacks() -> Callbacks(state, info) {
  Callbacks(
    message: fn(state, message) { next(state, [discard_reply(message.reply)]) },
    info: fn(state, _message) { stay(state) },
    presence: option.None,
    terminate: fn(_state, _reason) { no_closing_actions() },
  )
}

fn no_closing_actions() -> List(Action(Closing)) {
  let Closing = Closing
  []
}

/// A live channel instance with `state` sealed in callback closures.
type SealedChannel(info) {
  SealedChannel(
    on_message: fn(Message) -> Continuation(info),
    on_info: fn(info) -> Continuation(info),
    on_presence: option.Option(fn(presence.Event) -> Continuation(info)),
    on_terminate: fn(socket.StopReason) -> List(Action(Closing)),
  )
}

type Continuation(info) {
  ContinueWith(next: SealedChannel(info), actions: List(Action(Active)))
  CloseWith(actions: List(Action(Active)))
}

/// Bind private state to callbacks without erasing or coercing it.
fn seal(
  state: state,
  callbacks: Callbacks(state, info),
) -> SealedChannel(info) {
  SealedChannel(
    on_message: fn(message) {
      continuation(callbacks, callbacks.message(state, message))
    },
    on_info: fn(message) {
      continuation(callbacks, callbacks.info(state, message))
    },
    on_presence: option.map(callbacks.presence, fn(handle) {
      fn(event) { continuation(callbacks, handle(state, event)) }
    }),
    on_terminate: fn(reason) { callbacks.terminate(state, reason) },
  )
}

fn continuation(
  callbacks: Callbacks(state, info),
  next: Next(state),
) -> Continuation(info) {
  case next {
    NextContinue(state, actions) ->
      ContinueWith(next: seal(state, callbacks), actions: actions)
    NextClose(actions) -> CloseWith(actions: actions)
  }
}

// ---------------------------------------------------------------------------
// Join results
// ---------------------------------------------------------------------------

/// A `join` callback's answer: join this channel, or refuse.
///
/// Start an accepted result with [`accept`](#accept), then pipe it through
/// the `on_*` functions for the inputs that the channel handles. Unhandled
/// inputs keep the channel joined. The default message callback discards its
/// reply reference without sending a reply; other unhandled inputs produce
/// no actions.
/// [`handler`](#handler) seals the private `state` and `info` types.
pub opaque type JoinResult(state, info) {
  JoinAccepted(
    state: state,
    callbacks: Callbacks(state, info),
    reply: option.Option(json.Json),
    actions: List(Action(Active)),
  )
  JoinRejected(reason: json.Json)
}

/// Accepts a join request with initial `state` and default callbacks.
///
/// By default, inbound messages discard any reply reference and keep `state`,
/// info messages keep `state`, presence observation is disabled, and
/// termination emits no actions.
pub fn accept(state: state) -> JoinResult(state, info) {
  JoinAccepted(
    state: state,
    callbacks: callbacks(),
    reply: option.None,
    actions: [],
  )
}

/// Handle client messages on this channel's topic.
///
/// Reply to each message, discard its reply reference, or keep the reference
/// for a later turn. A custom callback replaces the default callback's reply disposal.
///
/// This and [`on_decoded_message`](#on_decoded_message) set the same callback.
/// The last registration wins, including repeated calls to either builder.
/// A rejected join stays rejected.
pub fn on_message(
  result: JoinResult(state, info),
  handle: fn(state, Message) -> Next(state),
) -> JoinResult(state, info) {
  case result {
    JoinRejected(_) -> result
    JoinAccepted(callbacks: callbacks, ..) ->
      JoinAccepted(..result, callbacks: Callbacks(..callbacks, message: handle))
  }
}

/// Decode client events into application commands before handling them.
///
/// `decode` receives the event name and payload in this topic's worker,
/// after protocol routing and admission. On success, `handle` receives the
/// command. On failure, the required `on_error` callback receives the error
/// instead. Both callbacks receive the exact original optional reply handle.
///
/// Each callback must reply, discard the reference, or keep it for a later
/// turn. An unanswered reference still consumes socket capacity. `on_error`
/// must also handle messages without references, for example by returning a
/// push, staying joined, or closing this topic with [`close`](#close).
/// The adapter does not close the connection on decode failure.
///
/// This sets the same callback as [`on_message`](#on_message). The last
/// registration wins, including repeated calls. A rejected join stays rejected.
/// Decoding and callbacks have the same ordering, crash handling, overload
/// admission, and action-phase restrictions as `on_message`.
///
/// Command and error types stay in the closure, so unrelated channels still
/// compose in one `List(Handler)`. Typing checks the server callback boundary;
/// it does not prove client conformance, cross-subscriber schema agreement,
/// or request-specific reply types. Keep outbound domain types and encoders
/// in the application and build actions with the usual action builders.
///
/// ## Examples
///
/// ```gleam
/// import beryl/channel
/// import gleam/dynamic/decode
/// import gleam/json
/// import gleam/result
///
/// type ChatCommand {
///   PostMessage(body: String)
/// }
///
/// fn decode_chat(event, payload) {
///   case event {
///     "post" ->
///       decode.run(payload, decode.at(["body"], decode.string))
///       |> result.map(PostMessage)
///       |> result.replace_error("expected string body")
///     _ -> Error("unknown event")
///   }
/// }
///
/// let _handler =
///   channel.handler("room:*", fn(_join) {
///     channel.accept(Nil)
///     |> channel.on_decoded_message(
///       decode: decode_chat,
///       handle: fn(state, command, reply) {
///         let PostMessage(body) = command
///         channel.next(state, [
///           channel.broadcast("post", json.object([#("body", json.string(body))])),
///           channel.reply_ok(reply, json.object([])),
///         ])
///       },
///       on_error: fn(state, reason, reply) {
///         channel.next(state, [
///           channel.reply_error(
///             reply,
///             json.object([#("reason", json.string(reason))]),
///           ),
///         ])
///       },
///     )
///   })
/// ```
pub fn on_decoded_message(
  result: JoinResult(state, info),
  decode decode: fn(String, dynamic.Dynamic) -> Result(command, error),
  handle handle: fn(state, command, option.Option(socket.ReplyReference)) ->
    Next(state),
  on_error on_error: fn(state, error, option.Option(socket.ReplyReference)) ->
    Next(state),
) -> JoinResult(state, info) {
  on_message(result, fn(state, message) {
    case decode(message.event, message.payload) {
      Ok(command) -> handle(state, command, message.reply)
      Error(error) -> on_error(state, error, message.reply)
    }
  })
}

/// Registers the callback invoked when `notify` delivers a typed `info`
/// message to this joined channel. No-op when `result` is rejected.
pub fn on_info(
  result: JoinResult(state, info),
  handle: fn(state, info) -> Next(state),
) -> JoinResult(state, info) {
  case result {
    JoinRejected(_) -> result
    JoinAccepted(callbacks: callbacks, ..) ->
      JoinAccepted(..result, callbacks: Callbacks(..callbacks, info: handle))
  }
}

/// Observe this topic's initial presence roster and later changes.
///
/// The callback runs in this channel's worker with its private state. It
/// receives `presence.Snapshot` first, then `presence.Changed` events,
/// including this connection's changes. Ordinary message and info callbacks
/// wait for the initial callback. The stream reflects the local presence
/// replica, not a globally consistent cluster snapshot.
///
/// Observation does not track this connection. Add
/// [`with_presence`](#with_presence) to track it as well. Its initial track
/// may be in the snapshot or a later change, depending on actor ordering.
///
/// A missing presence handle rejects the join. Source failure, subscription
/// timeout, callback panic, or more than 64 pending change batches closes
/// only this topic with an error. Rejoin to obtain a fresh snapshot.
/// The batch limit does not cap one large snapshot or metadata value.
/// Subscription startup waits up to five seconds by default.
///
/// Apply leaves before joins when maintaining a roster. A callback that
/// changes presence can trigger itself again; avoid unconditional updates.
/// Repeated calls replace the callback. A rejected result stays rejected.
///
/// ## Examples
///
/// ```gleam
/// import beryl/channel
/// import beryl/presence
/// import beryl/presence/wire as presence_wire
///
/// let _presence_handler =
///   channel.handler("room:*", fn(join) {
///     channel.accept(join.topic)
///     |> channel.on_presence(fn(topic_name, event) {
///       case event {
///         presence.Snapshot(entries) ->
///           channel.next(topic_name, [
///             channel.push("presence_state", presence_wire.encode_state(entries)),
///           ])
///         presence.Changed(joins, leaves) -> {
///           let diff =
///             presence.diff(
///               joins: [#(topic_name, joins)],
///               leaves: [#(topic_name, leaves)],
///             )
///           channel.next(topic_name, [
///             channel.push(
///               "presence_diff",
///               presence_wire.encode_diff(diff, topic_name),
///             ),
///           ])
///         }
///       }
///     })
///   })
/// ```
pub fn on_presence(
  result: JoinResult(state, info),
  handle: fn(state, presence.Event) -> Next(state),
) -> JoinResult(state, info) {
  case result {
    JoinRejected(_) -> result
    JoinAccepted(callbacks: callbacks, ..) ->
      JoinAccepted(
        ..result,
        callbacks: Callbacks(..callbacks, presence: option.Some(handle)),
      )
  }
}

/// Run cleanup when a live worker handles a channel close.
///
/// This includes client leave, rejoin, a [`close`](#close) result, socket
/// disconnect, heartbeat timeout, and graceful `beryl.stop`. A caught callback
/// panic also runs cleanup with the state from before that callback.
/// A rejected join has no accepted channel to clean up.
///
/// This callback cannot run after the worker dies, including an untrappable
/// kill or loss of its socket actor or supervision tree. A blocked worker can
/// also be killed before cleanup starts or finishes: normal closes allow five
/// seconds for queued work and cleanup, and graceful stop allows at most one
/// second per worker. Cleanup is therefore not guaranteed. Put required
/// resource cleanup in a surviving application owner that monitors the worker;
/// do not rely only on this callback.
///
/// The runtime applies the returned closing-phase actions in the turn that
/// closes this topic, after it removes the channel instance. This phase
/// allows broadcasts, presence untracking, and presence broadcasts. It does
/// not allow pushes, replies, or presence tracking.
///
/// Cleanup runs even when socket output capacity is full. Returned actions
/// must fit the callback and socket queue limits. If admission fails, the
/// runtime logs the rejection and closes the topic without those actions.
///
/// An `on_terminate` panic does not stop the socket. The runtime logs the
/// panic and completes the close without this callback's actions. The worker
/// stops, so a [`Sender`](#sender) for this join cannot deliver more messages.
///
/// ## Examples
///
/// ```gleam
/// import beryl/channel
/// import gleam/json
///
/// let _leaving_handler =
///   channel.handler("room:*", fn(join) {
///     channel.accept(join.socket_id)
///     |> channel.on_terminate(fn(socket_id, _reason) {
///       [
///         channel.broadcast_from(
///           "member_left",
///           json.object([#("socket_id", json.string(socket_id))]),
///         ),
///       ]
///     })
///   })
/// ```
pub fn on_terminate(
  result: JoinResult(state, info),
  handle: fn(state, socket.StopReason) -> List(Action(Closing)),
) -> JoinResult(state, info) {
  case result {
    JoinRejected(_) -> result
    JoinAccepted(callbacks: callbacks, ..) ->
      JoinAccepted(
        ..result,
        callbacks: Callbacks(..callbacks, terminate: handle),
      )
  }
}

/// Sets the JSON `reply` payload returned in the `"ok"` join response. No-op
/// when `result` is rejected.
pub fn with_reply(
  result: JoinResult(state, info),
  reply: json.Json,
) -> JoinResult(state, info) {
  case result {
    JoinRejected(_) -> result
    JoinAccepted(state: state, callbacks: callbacks, actions: actions, ..) ->
      JoinAccepted(
        state: state,
        callbacks: callbacks,
        reply: option.Some(reply),
        actions: actions,
      )
  }
}

/// Add ordered actions to an accepted join.
///
/// The runtime emits the actions with the acknowledgment and applies them
/// after it. The socket is therefore already subscribed to the topic. A
/// [`push`](#push) cannot overtake its own join reply. If an action becomes an
/// asynchronous presence effect, the runtime may process other sockets
/// while this socket waits. A check followed by
/// [`presence_track`](#presence_track) is not an atomic cross-socket capacity
/// reservation.
///
/// Use this function instead of notifying the channel from `join`:
/// [`notify`](#notify) schedules a *later* input, while actions preserve
/// their declared position immediately after the join acknowledgment.
///
/// Existing actions stay before the actions added here. A refused join has no
/// topic, so this function returns [`reject`](#reject) results unchanged.
pub fn with_actions(
  result: JoinResult(state, info),
  actions: List(Action(Active)),
) -> JoinResult(state, info) {
  case result {
    JoinRejected(_) -> result
    JoinAccepted(
      state: state,
      callbacks: callbacks,
      reply: reply,
      actions: existing,
    ) ->
      JoinAccepted(
        state: state,
        callbacks: callbacks,
        reply: reply,
        actions: list.append(existing, actions),
      )
  }
}

/// Track this connection and send a Phoenix-compatible presence snapshot
/// after an accepted join.
///
/// Returning the two presence actions described below does the same work.
/// Diff delivery and automatic cleanup are the same whichever form you use.
///
/// Requires a running presence actor attached with `beryl.with_presence_handle`.
/// Without a handle, the runtime logs warnings and drops the presence actions;
/// it does not reject the join.
///
/// Appends [`presence_track`](#presence_track), then
/// [`push_presence`](#push_presence) with event `presence_state` and
/// `beryl/presence/wire.encode_state`. The snapshot includes the new entry
/// after tracking succeeds. Existing join actions stay before these actions.
/// A rejected join remains unchanged.
///
/// Tracking broadcasts a `presence_diff`, which can arrive before the initial
/// snapshot. Phoenix Presence clients buffer diffs until `presence_state`.
/// The runtime removes this connection's entries when the topic closes.
/// Connections with the same key remain separate entries under that key.
///
/// To replace metadata later, return [`presence_track`](#presence_track) with
/// the same key from a callback. This builder does not observe state changes
/// or register server-side callbacks for presence changes; use
/// [`on_presence`](#on_presence) for those callbacks. Use the actions
/// directly for a custom snapshot event name or encoder. Neither approach
/// reserves room capacity.
///
/// ## Examples
///
/// ```gleam
/// import beryl/channel
/// import gleam/json
///
/// let _tracked_handler =
///   channel.handler("room:*", fn(join) {
///     channel.accept(Nil)
///     |> channel.with_presence(
///       key: join.socket_id,
///       metadata: json.object([#("online", json.bool(True))]),
///     )
///   })
/// ```
pub fn with_presence(
  result: JoinResult(state, info),
  key key: String,
  metadata metadata: json.Json,
) -> JoinResult(state, info) {
  with_actions(result, [
    presence_track(key, metadata),
    push_presence("presence_state", presence_wire.encode_state),
  ])
}

/// Rejects a client join request with JSON error `reason`.
pub fn reject(reason: json.Json) -> JoinResult(state, info) {
  JoinRejected(reason: reason)
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

/// A registered channel: a topic pattern plus its sealed `join` callback.
///
/// `Handler` is not generic. The closure contains the channel's sealed `state`
/// and `info` types. A single `List(Handler)` can therefore hold channels
/// with unrelated types.
pub opaque type Handler {
  Handler(
    pattern: String,
    open: fn(socket.WorkerContext, List(String)) -> socket.WorkerOutcome,
  )
}

/// Register a channel for every topic matching `pattern`.
///
/// `pattern` uses beryl's topic pattern syntax (`"room:lobby"`,
/// `"room:*"`, `"document:*:ops"`, `"*"`) and is validated when the
/// handler table is used by `channel.supervised`.
///
/// `join` receives one [`JoinContext`](#joincontext) containing connection
/// data, the concrete topic, wildcard captures, and the payload.
///
/// ## Examples
///
/// ```gleam
/// import beryl/channel
/// import gleam/json
///
/// let _room_handler =
///   channel.handler("room:*", fn(join) {
///     case join.parameters {
///       [room_id] ->
///         channel.accept(room_id)
///         |> channel.with_reply(json.object([#("room", json.string(room_id))]))
///       _ ->
///         channel.reject(
///           json.object([#("reason", json.string("invalid topic"))]),
///         )
///     }
///   })
/// ```
pub fn handler(
  pattern: String,
  join: fn(JoinContext(info)) -> JoinResult(state, info),
) -> Handler {
  Handler(pattern: pattern, open: fn(context: socket.WorkerContext, parameters) {
    // Private to this join's worker; empty between turns and deleted on death.
    let handoff = table.new() |> table.with_access(table.Private) |> table.build
    let sender =
      Sender(
        send: fn(message) {
          context.deliver(fn() {
            case table.delete_first(handoff) {
              Ok(#(_, Awaiting)) ->
                table.insert(handoff, Nil, Delivered(message))
                |> handoff_result(context.topic)
              // Another join has not armed this handoff, so cannot open mail.
              Error(Nil) -> Nil
              Ok(#(_, Delivered(_))) ->
                handoff_result(Error(Nil), context.topic)
            }
          })
        },
        snapshot: context.queue_snapshot,
      )
    let join_context =
      JoinContext(
        socket_id: context.socket_id,
        seed: context.seed,
        self: sender,
        topic: context.topic,
        parameters: parameters,
        payload: context.payload,
      )

    case join(join_context) {
      JoinRejected(reason) -> {
        table.drop(handoff) |> handoff_result(context.topic)
        socket.WorkerRejected(reason: reason)
      }
      JoinAccepted(state, callbacks, reply, actions) ->
        socket.WorkerAccepted(
          reply: reply,
          effects: effects(context.topic, actions),
          worker: live(seal(state, callbacks), handoff, context.topic),
        )
    }
  })
}

// ---------------------------------------------------------------------------
// Worker interface
//
// The runtime uses the package-internal types below. Each accepted join has
// one non-generic `socket.Worker`. The runtime runs it in the process for that
// join. The worker contract does not carry a typed `info` value.
// ---------------------------------------------------------------------------

/// Seal an accepted channel into the runtime's worker contract.
///
/// Arm only the current join's handoff, then consume its typed value before
/// invoking the current callback. A callback failure leaves no stored payload.
fn live(
  channel: SealedChannel(info),
  handoff: table.Table(Nil, Handoff(info)),
  topic: String,
) -> socket.Worker {
  socket.Worker(
    on_message: fn(event, payload, reply) {
      Message(event: event, payload: payload, reply: reply)
      |> channel.on_message
      |> step(handoff, topic)
    },
    on_info: fn(mail) { dispatch_info(channel, handoff, topic, mail) },
    on_presence: option.map(channel.on_presence, fn(handle) {
      fn(event) { step(handle(event), handoff, topic) }
    }),
    on_terminate: fn(reason) {
      table.drop(handoff) |> handoff_result(topic)
      effects(topic, channel.on_terminate(reason))
    },
  )
}

fn dispatch_info(
  channel: SealedChannel(info),
  handoff: table.Table(Nil, Handoff(info)),
  topic: String,
  mail: socket.Mail,
) -> socket.WorkerStep {
  case table.insert(handoff, Nil, Awaiting) {
    Error(Nil) -> {
      handoff_result(Error(Nil), topic)
      socket.WorkerClose(effects: [])
    }
    Ok(Nil) -> {
      mail()
      case table.delete_first(handoff) {
        Ok(#(_, Delivered(message))) ->
          step(channel.on_info(message), handoff, topic)
        // Mail for a different join cannot fill the armed handoff.
        Ok(#(_, Awaiting)) ->
          socket.WorkerContinue(
            next: live(channel, handoff, topic),
            effects: [],
          )
        Error(Nil) -> {
          handoff_result(Error(Nil), topic)
          socket.WorkerClose(effects: [])
        }
      }
    }
  }
}

fn step(
  continuation: Continuation(info),
  handoff: table.Table(Nil, Handoff(info)),
  topic: String,
) -> socket.WorkerStep {
  case continuation {
    ContinueWith(next, actions) ->
      socket.WorkerContinue(
        next: live(next, handoff, topic),
        effects: effects(topic, actions),
      )
    CloseWith(actions) -> socket.WorkerClose(effects: effects(topic, actions))
  }
}

type Handoff(info) {
  Awaiting
  Delivered(info)
}

fn handoff_result(result: Result(Nil, Nil), topic: String) -> Nil {
  case result {
    Ok(Nil) -> Nil
    Error(Nil) ->
      palabres.error("Channel info handoff unavailable")
      |> palabres.string("topic", topic)
      |> palabres.log
  }
}

/// Lower actions to core effects, preserving strict left-to-right order.
///
/// Reply actions with no reference lower to zero effects.
@internal
pub fn effects(
  topic: String,
  actions: List(Action(phase)),
) -> List(socket.Effect) {
  list.flat_map(actions, fn(action) { effect(topic, action) })
}

fn effect(topic: String, action: Action(phase)) -> List(socket.Effect) {
  case action {
    PushAction(event: event, payload: payload, ..) -> [
      socket.Push(topic: topic, event: event, payload: payload),
    ]
    BroadcastAction(event: event, payload: payload) -> [
      socket.Broadcast(topic: topic, event: event, payload: payload),
    ]
    BroadcastFromAction(event: event, payload: payload) -> [
      socket.BroadcastFrom(topic: topic, event: event, payload: payload),
    ]
    ReplyOkAction(reply: option.None, ..)
    | ReplyErrorAction(reply: option.None, ..)
    | DiscardReplyAction(reply: option.None, ..) -> []
    ReplyOkAction(reply: option.Some(reply), payload: payload, ..) -> [
      socket.ReplyOk(reference: reply, payload: payload),
    ]
    ReplyErrorAction(reply: option.Some(reply), payload: payload, ..) -> [
      socket.ReplyError(reference: reply, payload: payload),
    ]
    DiscardReplyAction(reply: option.Some(reply), ..) -> [
      socket.DiscardReply(reference: reply),
    ]
    PresenceTrackAction(key: key, metadata: metadata, ..) -> [
      socket.PresenceTrack(topic: topic, key: key, metadata: metadata),
    ]
    PresenceUntrackAction(key: key) -> [
      socket.PresenceUntrack(topic: topic, key: key),
    ]
    PushPresenceAction(event: event, encode: encode, ..) -> [
      socket.PushPresence(topic: topic, event: event, encode: encode),
    ]
    BroadcastPresenceAction(event: event, encode: encode) -> [
      socket.BroadcastPresence(topic: topic, event: event, encode: encode),
    ]
  }
}

// ---------------------------------------------------------------------------
// Handler table
// ---------------------------------------------------------------------------

/// A handler with its topic pattern parsed once, at table build time.
type Registered {
  Registered(pattern: topic.TopicPattern, handler: Handler)
}

/// Parse every handler's pattern once, preserving registration order —
/// routing takes the first match, so order is the routing rule.
fn table(handlers: List(Handler)) -> List(Registered) {
  list.map(handlers, fn(handler) {
    Registered(pattern: topic.parse_pattern(handler.pattern), handler: handler)
  })
}

/// Refuse an unmatched topic before the runtime starts a worker.
///
/// Uses the same table and match as `open_topic`, so the two agree on
/// every topic name.
fn accepts_topic(
  handlers: List(Registered),
) -> fn(String) -> Result(Nil, json.Json) {
  fn(name) {
    case select(handlers, name) {
      Ok(_) -> Ok(Nil)
      Error(Nil) -> Error(unmatched_topic())
    }
  }
}

/// Open a handler table in each new topic worker.
///
/// The first match wins. The runtime rejects an unmatched topic and gives
/// the reason to the client.
fn open_topic(
  handlers: List(Registered),
) -> fn(socket.WorkerContext) -> socket.WorkerOutcome {
  fn(context: socket.WorkerContext) {
    case select(handlers, context.topic) {
      Error(Nil) -> socket.WorkerRejected(unmatched_topic())
      Ok(#(handler, parameters)) -> open(handler, context, parameters)
    }
  }
}

fn select(
  handlers: List(Registered),
  name: String,
) -> Result(#(Handler, List(String)), Nil) {
  case handlers {
    [] -> Error(Nil)
    [registered, ..rest] ->
      case topic.matches(registered.pattern, name) {
        False -> select(rest, name)
        True -> {
          let parameters =
            topic.extract_wildcards(registered.pattern, name)
            |> result.unwrap([])
          Ok(#(registered.handler, parameters))
        }
      }
  }
}

fn unmatched_topic() -> json.Json {
  json.object([#("reason", json.string("unmatched topic"))])
}

/// Run a handler's sealed `join` for one join attempt in the calling process.
///
/// The runtime calls this function from a topic worker during initialization.
/// Tests call it directly.
@internal
pub fn open(
  handler: Handler,
  context: socket.WorkerContext,
  parameters: List(String),
) -> socket.WorkerOutcome {
  handler.open(context, parameters)
}
