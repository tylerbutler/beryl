import beryl/channel
import beryl/overload
import beryl/wire/codec
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/json
import gleam/list
import gleam/otp/actor
import gleam/string
import livebook_widget/widget_wire

const widget_ref = "fixture-ref"

const max_pending = 8

pub type Request {
  Connect(Recipient, String)
  Download(Recipient)
}

pub type Recipient {
  Recipient(sender: channel.Sender(Info), worker: process.Pid)
}

type ActorMessage {
  WidgetRequest(Request)
  OwnerDown
}

pub type Info {
  Init(id: String, filename: String, label: String)
  DownloadReady(BitArray)
  ActorDown
}

type Registration {
  Waiting
  Watching(watcher: process.Pid, pending: List(String), ready: Bool)
  Unavailable
}

type State {
  State(
    join_ref: String,
    recipient: Recipient,
    actor: process.Subject(Request),
    actor_pid: process.Pid,
    registration: Registration,
    downloading: Bool,
  )
}

/// Start the example's single fixture actor.
pub fn start() -> actor.StartResult(process.Subject(Request)) {
  let owner = process.self()
  actor.new_with_initialiser(1000, fn(_) {
    let subject = process.new_subject()
    let monitor = process.monitor(owner)
    // The fixture follows the server's lifetime, not the other way around.
    process.unlink(owner)
    let selector =
      process.new_selector()
      |> process.select_map(subject, WidgetRequest)
      |> process.select_specific_monitor(monitor, fn(_) { OwnerDown })
    Ok(
      actor.initialised(Nil)
      |> actor.selecting(selector)
      |> actor.returning(subject),
    )
  })
  |> actor.on_message(fn(_, message) {
    case message {
      WidgetRequest(Connect(recipient, id)) -> {
        deliver(recipient, Init(id, "widget.bin", "Download"))
        actor.continue(Nil)
      }
      WidgetRequest(Download(recipient)) -> {
        deliver(recipient, DownloadReady(<<0, 255, 128, 13, 10>>))
        actor.continue(Nil)
      }
      OwnerDown -> actor.stop()
    }
  })
  |> actor.start
}

/// Bind the Livebook topic to one fixture actor and reference.
pub fn handler(target: process.Subject(Request)) -> channel.Handler {
  channel.handler("js_view", fn(context) {
    let decoder = {
      use join_ref <- decode.field("join_ref", decode.string)
      use token <- decode.subfield(["params", "session_token"], decode.string)
      decode.success(#(join_ref, token))
    }
    case decode.run(context.payload, decoder), process.subject_owner(target) {
      Ok(#(join_ref, "fixture-session")), Ok(actor_pid) ->
        channel.accept(State(
          join_ref:,
          recipient: Recipient(context.self, process.self()),
          actor: target,
          actor_pid:,
          registration: Waiting,
          downloading: False,
        ))
        |> channel.on_message(handle_message)
        |> channel.on_info(handle_info)
        |> channel.on_terminate(fn(state, _) {
          case state.registration {
            Watching(watcher, _, _) -> process.kill(watcher)
            Waiting | Unavailable -> Nil
          }
          []
        })
      _, _ -> channel.reject(reason("invalid token"))
    }
  })
}

fn handle_message(
  state: State,
  message: channel.Message,
) -> channel.Next(State) {
  case message.event {
    "connect" ->
      case decode.run(message.payload, connect_decoder()) {
        Ok(#("fixture-connect", "fixture-ref", id)) if id != "" ->
          case string.byte_size(id) <= 64 {
            True -> connect(state, message, id)
            False -> invalid(state, message, "widget id too long")
          }
        _ -> invalid(state, message, "invalid widget connection")
      }
    "event" ->
      case state.registration, decode.run(message.payload, event_decoder()) {
        Watching(ready: True, ..), Ok(["download", "fixture-ref"]) ->
          case state.downloading {
            True -> invalid(state, message, "widget download already pending")
            False -> {
              process.send(state.actor, Download(state.recipient))
              channel.next(State(..state, downloading: True), [
                channel.discard_reply(message.reply),
              ])
            }
          }
        _, _ -> invalid(state, message, "invalid widget event")
      }
    _ -> invalid(state, message, "unsupported event")
  }
}

fn connect_decoder() -> decode.Decoder(#(String, String, String)) {
  use token <- decode.field("connect_token", decode.string)
  use ref <- decode.field("ref", decode.string)
  use id <- decode.field("id", decode.string)
  decode.success(#(token, ref, id))
}

fn event_decoder() -> decode.Decoder(List(String)) {
  let root = {
    use metadata <- decode.field(0, decode.list(decode.string))
    use _ <- decode.field(1, decode.dict(decode.string, decode.dynamic))
    decode.success(metadata)
  }
  use metadata <- decode.field("root", root)
  decode.success(metadata)
}

fn connect(
  state: State,
  message: channel.Message,
  id: String,
) -> channel.Next(State) {
  let discard = [channel.discard_reply(message.reply)]
  case state.registration {
    Waiting -> {
      let watcher = watch_actor(state.actor_pid, state.recipient)
      process.send(state.actor, Connect(state.recipient, id))
      channel.next(
        State(..state, registration: Watching(watcher, [id], False)),
        discard,
      )
    }
    Watching(watcher, pending, ready) -> {
      case list.length(pending) < max_pending && !list.contains(pending, id) {
        True -> {
          process.send(state.actor, Connect(state.recipient, id))
          channel.next(
            State(
              ..state,
              registration: Watching(watcher, list.append(pending, [id]), ready),
            ),
            discard,
          )
        }
        False ->
          invalid(state, message, "widget init already pending or queue full")
      }
    }
    Unavailable ->
      channel.next(state, [
        init_action(state, id, False, json.null()),
        ..discard
      ])
  }
}

fn handle_info(state: State, info: Info) -> channel.Next(State) {
  case state.registration, info, state.downloading {
    Watching(watcher, pending, _), Init(id, filename, label), _ -> {
      use <- bool.guard(
        when: !list.contains(pending, id),
        return: channel.stay(state),
      )
      let remaining = list.filter(pending, fn(other) { other != id })
      let data =
        json.object([
          #("filename", json.string(filename)),
          #("label", json.string(label)),
        ])
      channel.next(
        State(..state, registration: Watching(watcher, remaining, True)),
        [init_action(state, id, True, data)],
      )
    }
    Watching(ready: True, ..), DownloadReady(bytes), True -> {
      case widget_wire.download(state.join_ref, bytes) {
        Ok(envelope) ->
          channel.next(State(..state, downloading: False), [
            channel.push("event:" <> widget_ref, envelope),
          ])
        Error(error) -> {
          io.println_error(codec.format_encode_error(error))
          channel.close([])
        }
      }
    }
    Watching(pending:, ready:, ..), ActorDown, _ -> {
      let failed =
        list.map(pending, fn(id) { init_action(state, id, False, json.null()) })
      let actions = case ready {
        True -> [
          channel.push(
            "event:" <> widget_ref,
            widget_wire.unavailable(state.join_ref),
          ),
          ..failed
        ]
        False -> failed
      }
      channel.next(
        State(..state, registration: Unavailable, downloading: False),
        actions,
      )
    }
    _, _, _ -> channel.stay(state)
  }
}

fn init_action(
  state: State,
  id: String,
  ok: Bool,
  data: json.Json,
) -> channel.Action(channel.Active) {
  channel.push(
    "init:" <> widget_ref <> ":" <> id,
    widget_wire.init(state.join_ref, ok, data),
  )
}

fn invalid(
  state: State,
  message: channel.Message,
  problem: String,
) -> channel.Next(State) {
  channel.next(state, [channel.reply_error(message.reply, reason(problem))])
}

fn reason(message: String) -> json.Json {
  json.object([#("reason", json.string(message))])
}

fn watch_actor(target: process.Pid, recipient: Recipient) -> process.Pid {
  process.spawn_unlinked(fn() {
    let down =
      process.new_selector()
      |> process.select_specific_monitor(process.monitor(target), fn(_) { True })
      |> process.select_specific_monitor(
        process.monitor(recipient.worker),
        fn(_) { False },
      )
      |> process.selector_receive_forever
    case down {
      True -> deliver(recipient, ActorDown)
      False -> Nil
    }
  })
}

/// Send a fixture notification or retire the join if admission fails.
pub fn deliver(recipient: Recipient, message: Info) -> Nil {
  case channel.notify(recipient.sender, message) {
    Ok(Nil) | Error(overload.Closed) -> Nil
    Error(error) -> {
      let reason = overload.describe(error)
      io.println_error(reason)
      // The worker cannot accept a cleanup message either. Its death retires
      // this join and its pending IDs, and the watcher sees the owner's DOWN.
      process.send_abnormal_exit(recipient.worker, reason)
    }
  }
}
