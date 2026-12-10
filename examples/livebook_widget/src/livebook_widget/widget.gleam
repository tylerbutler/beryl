import beryl/channel
import beryl/overload
import beryl/wire/codec
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/json
import gleam/list
import gleam/otp/actor
import livebook_widget/widget_wire

const widget_ref = "fixture-ref"

const max_pending = 8

pub type Request {
  Connect(channel.Sender(Info))
  Download(channel.Sender(Info))
}

pub type Info {
  Init(filename: String, label: String)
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
    sender: channel.Sender(Info),
    actor: process.Subject(Request),
    actor_pid: process.Pid,
    registration: Registration,
  )
}

/// Start the example's single fixture actor.
pub fn start() -> actor.StartResult(process.Subject(Request)) {
  actor.new(Nil)
  |> actor.on_message(fn(_, request) {
    case request {
      Connect(sender) -> notify(sender, Init("widget.bin", "Download"))
      Download(sender) -> notify(sender, DownloadReady(<<0, 255, 128, 13, 10>>))
    }
    actor.continue(Nil)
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
        channel.accept(State(join_ref, context.self, target, actor_pid, Waiting))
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
          case bit_array.byte_size(bit_array.from_string(id)) <= 64 {
            True -> connect(state, message, id)
            False -> invalid(state, message, "widget id too long")
          }
        _ -> invalid(state, message, "invalid widget connection")
      }
    "event" ->
      case state.registration, decode.run(message.payload, event_decoder()) {
        Watching(ready: True, ..), Ok(["download", "fixture-ref"]) -> {
          process.send(state.actor, Download(state.sender))
          channel.next(state, [channel.discard_reply(message.reply)])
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
      let watcher = watch_actor(state.actor_pid, state.sender)
      process.send(state.actor, Connect(state.sender))
      channel.next(
        State(..state, registration: Watching(watcher, [id], False)),
        discard,
      )
    }
    Watching(watcher, pending, ready) -> {
      case list.length(pending) < max_pending && !list.contains(pending, id) {
        True -> {
          process.send(state.actor, Connect(state.sender))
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
  case state.registration, info {
    Watching(watcher, [id, ..rest], _), Init(filename, label) -> {
      let data =
        json.object([
          #("filename", json.string(filename)),
          #("label", json.string(label)),
        ])
      channel.next(State(..state, registration: Watching(watcher, rest, True)), [
        init_action(state, id, True, data),
      ])
    }
    Watching(ready: True, ..), DownloadReady(bytes) -> {
      case widget_wire.download(state.join_ref, bytes) {
        Ok(envelope) ->
          channel.next(state, [channel.push("event:" <> widget_ref, envelope)])
        Error(error) -> {
          io.println_error(codec.format_encode_error(error))
          channel.close([])
        }
      }
    }
    Watching(pending: pending, ..), ActorDown ->
      channel.next(
        State(..state, registration: Unavailable),
        list.map(pending, fn(id) { init_action(state, id, False, json.null()) }),
      )
    _, _ -> channel.stay(state)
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

fn watch_actor(
  target: process.Pid,
  sender: channel.Sender(Info),
) -> process.Pid {
  let worker = process.self()
  process.spawn_unlinked(fn() {
    let down =
      process.new_selector()
      |> process.select_specific_monitor(process.monitor(target), fn(_) { True })
      |> process.select_specific_monitor(process.monitor(worker), fn(_) {
        False
      })
      |> process.selector_receive_forever
    case down {
      True -> notify(sender, ActorDown)
      False -> Nil
    }
  })
}

fn notify(sender: channel.Sender(Info), message: Info) -> Nil {
  case channel.notify(sender, message) {
    Ok(Nil) | Error(overload.Closed) -> Nil
    Error(error) -> io.println_error(overload.describe(error))
  }
}
