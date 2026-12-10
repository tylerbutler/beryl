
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

pub type ChildSpecificationError {
  InvalidPattern(pattern: String, reason: topic.TopicError)
  DuplicatePattern(pattern: String)
  InvalidConfig(reason: beryl.ConfigError)
}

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

pub opaque type Sender(info) {
  Sender(
    send: fn(info) -> Result(Nil, overload.AdmissionError),
    snapshot: fn() -> Result(overload.Occupancy, overload.AdmissionError),
  )
}

pub fn queue_snapshot(
  sender: Sender(info),
) -> Result(overload.Occupancy, overload.AdmissionError) {
  sender.snapshot()
}

pub fn notify(
  sender: Sender(info),
  message: info,
) -> Result(Nil, overload.AdmissionError) {
  sender.send(message)
}

pub type JoinContext(info) {
  JoinContext(
    socket_id: String,
    seed: socket.ConnectSeed,
    self: Sender(info),
    topic: String,
    parameters: List(String),
    payload: dynamic.Dynamic,
  )
}

// ---------------------------------------------------------------------------
// Inputs
// ---------------------------------------------------------------------------

pub type Message {
  Message(
    event: String,
    payload: dynamic.Dynamic,
    reply: option.Option(socket.ReplyReference),
  )
}

// ---------------------------------------------------------------------------
// Action builders
// ---------------------------------------------------------------------------

pub opaque type Active {
  Active
}

pub opaque type Closing {
  Closing
}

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

pub fn push(event: String, payload: json.Json) -> Action(Active) {
  PushAction(Active, event, payload)
}

pub fn broadcast(event: String, payload: json.Json) -> Action(phase) {
  BroadcastAction(event, payload)
}

pub fn broadcast_from(event: String, payload: json.Json) -> Action(phase) {
  BroadcastFromAction(event, payload)
}

pub fn reply_ok(
  reply: option.Option(socket.ReplyReference),
  payload: json.Json,
) -> Action(Active) {
  ReplyOkAction(Active, reply, payload)
}

pub fn reply_error(
  reply: option.Option(socket.ReplyReference),
  payload: json.Json,
) -> Action(Active) {
  ReplyErrorAction(Active, reply, payload)
}

pub fn discard_reply(
  reply: option.Option(socket.ReplyReference),
) -> Action(Active) {
  DiscardReplyAction(Active, reply)
}

pub fn presence_track(key: String, metadata: json.Json) -> Action(Active) {
  PresenceTrackAction(Active, key, metadata)
}

pub fn presence_untrack(key: String) -> Action(phase) {
  PresenceUntrackAction(key)
}

pub fn push_presence(
  event: String,
  encode: fn(List(presence.PresenceEntry)) -> json.Json,
) -> Action(Active) {
  PushPresenceAction(Active, event, encode)
}

pub fn broadcast_presence(
  event: String,
  encode: fn(List(presence.PresenceEntry)) -> json.Json,
) -> Action(phase) {
  BroadcastPresenceAction(event, encode)
}

// ---------------------------------------------------------------------------
// Callback results
// ---------------------------------------------------------------------------

pub opaque type Next(state) {
  NextContinue(state: state, actions: List(Action(Active)))
  NextClose(actions: List(Action(Active)))
}

pub fn next(state: state, actions: List(Action(Active))) -> Next(state) {
  NextContinue(state: state, actions: actions)
}

pub fn stay(state: state) -> Next(state) {
  NextContinue(state: state, actions: [])
}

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

pub opaque type JoinResult(state, info) {
  JoinAccepted(
    state: state,
    callbacks: Callbacks(state, info),
    reply: option.Option(json.Json),
    actions: List(Action(Active)),
  )
  JoinRejected(reason: json.Json)
}

pub fn accept(state: state) -> JoinResult(state, info) {
  JoinAccepted(
    state: state,
    callbacks: callbacks(),
    reply: option.None,
    actions: [],
  )
}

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

pub fn reject(reason: json.Json) -> JoinResult(state, info) {
  JoinRejected(reason: reason)
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

pub opaque type Handler {
  Handler(
    pattern: String,
    open: fn(socket.WorkerContext, List(String)) -> socket.WorkerOutcome,
  )
}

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

@internal
pub fn open(
  handler: Handler,
  context: socket.WorkerContext,
  parameters: List(String),
) -> socket.WorkerOutcome {
  handler.open(context, parameters)
}
