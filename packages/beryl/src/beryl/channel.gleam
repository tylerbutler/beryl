//// Per-topic typed channel composition API built on top of `beryl`.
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

/// Validation errors returned by `supervised`.
pub type ChildSpecificationError {
  /// A handler's topic `pattern` failed `beryl/topic.validate_pattern`.
  InvalidPattern(pattern: String, reason: topic.TopicError)
  /// Two handlers registered the exact same topic `pattern`.
  DuplicatePattern(pattern: String)
  /// The underlying `beryl.Config` failed `beryl.validate_config`.
  InvalidConfig(reason: beryl.ConfigError)
}

/// Validates `handlers` and `config` and builds a supervised channel runtime
/// returning `#(beryl.Sockets, ChildSpecification)`.
///
/// Handlers are matched in list order against each client join topic; the
/// first matching pattern handles the join, and unmatched topics are rejected
/// with `{"reason": "unmatched topic"}`.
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
/// let _started =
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

/// Opaque, admission-controlled handle for delivering typed `info` messages to
/// a single joined channel instance's `on_info` callback.
///
/// Each join owns a private handoff channel so messages sent to a prior or
/// sibling join are never delivered to another worker.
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

/// Enqueues `message` to be delivered to the joined channel's `on_info`
/// callback.
///
/// Returns `Error(overload.AdmissionError)` if the channel worker is closed,
/// unavailable, or overloaded.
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

/// Context passed to a `Handler`'s join callback when a client requests to
/// join a matching topic.
pub type JoinContext(info) {
  JoinContext(
    /// Unique identifier for the client's WebSocket connection.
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

/// Client message delivered to a joined channel's `on_message` callback.
pub type Message {
  Message(
    /// Event name sent by the client.
    event: String,
    /// Decoded JSON payload sent by the client.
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

/// Declarative channel side effect scoped to this joined topic and restricted
/// by lifecycle `phase` (`Active` or `Closing`).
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

/// Sends an `"ok"` reply with `payload` when `reply` is `Some`, or does
/// nothing when `reply` is `None`.
pub fn reply_ok(
  reply: option.Option(socket.ReplyReference),
  payload: json.Json,
) -> Action(Active) {
  ReplyOkAction(Active, reply, payload)
}

/// Sends an `"error"` reply with `payload` when `reply` is `Some`, or does
/// nothing when `reply` is `None`.
pub fn reply_error(
  reply: option.Option(socket.ReplyReference),
  payload: json.Json,
) -> Action(Active) {
  ReplyErrorAction(Active, reply, payload)
}

/// Releases `reply` without sending a response frame when `reply` is `Some`,
/// or does nothing when `None`.
pub fn discard_reply(
  reply: option.Option(socket.ReplyReference),
) -> Action(Active) {
  DiscardReplyAction(Active, reply)
}

/// Tracks `key` with `metadata` on the joined topic in the runtime's
/// configured `Presence` actor.
pub fn presence_track(key: String, metadata: json.Json) -> Action(Active) {
  PresenceTrackAction(Active, key, metadata)
}

/// Untracks `key` on the joined topic from the runtime's configured `Presence`
/// actor. Valid in both active and `on_terminate` callbacks.
pub fn presence_untrack(key: String) -> Action(phase) {
  PresenceUntrackAction(key)
}

/// Reads current presence entries on the joined topic, encodes them with
/// `encode`, and pushes `event` directly to this socket.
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

/// Opaque transition returned from `on_message`, `on_decoded_message`,
/// `on_info`, and `on_presence` callbacks.
///
/// Construct with `next`, `stay`, or `close`.
pub opaque type Next(state) {
  NextContinue(state: state, actions: List(Action(Active)))
  NextClose(actions: List(Action(Active)))
}

/// Continues running the channel with `state` and executes `actions` in order.
pub fn next(state: state, actions: List(Action(Active))) -> Next(state) {
  NextContinue(state: state, actions: actions)
}

/// Continues running the channel with `state` and no actions.
pub fn stay(state: state) -> Next(state) {
  NextContinue(state: state, actions: [])
}

/// Executes `actions` and closes this socket's membership on the topic.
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

/// Opaque result returned by a `Handler`'s join callback.
///
/// Start with `accept(initial_state)` and chain callback and startup builders
/// (`on_message`, `on_decoded_message`, `on_info`, `on_presence`,
/// `on_terminate`, `with_reply`, `with_actions`, `with_presence`), or refuse
/// the join with `reject(reason)`.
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

/// Registers the callback invoked for client `Message` frames on this joined
/// topic. No-op when `result` is rejected.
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

/// Registers a decoding message handler on `result`.
///
/// Calls `decode(message.event, message.payload)` for each inbound message,
/// forwarding `Ok(command)` to `handle` and `Error(error)` to `on_error`.
/// No-op when `result` is rejected.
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

/// Subscribes this joined topic worker to `presence.Event` updates (`Snapshot`
/// followed by incremental `Changed` batches) from the runtime's configured
/// `Presence` actor. No-op when `result` is rejected.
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

/// Registers the cleanup callback invoked with the final `state` and
/// `socket.StopReason` when this topic membership closes.
///
/// Only `Action(Closing)` actions (`broadcast`, `broadcast_from`,
/// `presence_untrack`, `broadcast_presence`) may be returned. No-op when
/// `result` is rejected.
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

/// Appends startup `actions` executed immediately after join acceptance.
/// Calling `with_actions` multiple times appends in order. No-op when `result`
/// is rejected.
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

/// Convenience helper appending `presence_track(key, metadata)` and
/// `push_presence("presence_state", presence_wire.encode_state)` to `result`'s
/// startup actions. No-op when `result` is rejected.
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

/// Opaque topic pattern handler created by `handler` and registered with
/// `supervised`.
///
/// Erases the handler's concrete `state` and `info` types so handlers for
/// different topics can be combined in a single `List(Handler)`.
pub opaque type Handler {
  Handler(
    pattern: String,
    open: fn(socket.WorkerContext, List(String)) -> socket.WorkerOutcome,
  )
}

/// Binds a topic `pattern` (exact or containing `*` wildcards) to a `join`
/// callback producing a `JoinResult(state, info)`.
///
/// Pattern syntax and uniqueness are validated when passed to `supervised`.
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

/// Translates channel `actions` scoped to `topic` into `socket.Effect` values.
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

type Registered {
  Registered(pattern: topic.TopicPattern, handler: Handler)
}

fn table(handlers: List(Handler)) -> List(Registered) {
  list.map(handlers, fn(handler) {
    Registered(pattern: topic.parse_pattern(handler.pattern), handler: handler)
  })
}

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

/// Invokes `handler`'s join closure with `context` and captured wildcard
/// `parameters`.
@internal
pub fn open(
  handler: Handler,
  context: socket.WorkerContext,
  parameters: List(String),
) -> socket.WorkerOutcome {
  handler.open(context, parameters)
}
