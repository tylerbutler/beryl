
import beryl
import beryl/socket
import beryl/transport
import beryl/wire/codec
import gleam/erlang/process
import gleam/option.{None}
import gleam/otp/static_supervisor
import gleam/result
import gleam/string
import gleeunit/should

pub fn accepting_init(
  _info: socket.ConnectInfo(Nil),
) -> #(Nil, List(socket.Effect)) {
  #(Nil, [])
}

pub fn accepting_update(
  model: Nil,
  input: socket.Input(Nil),
) -> socket.Next(Nil) {
  case input {
    socket.Join(_, _, ref) -> socket.Next(model, [socket.AcceptJoin(ref, None)])
    socket.Message(..)
    | socket.Binary(..)
    | socket.Closed(..)
    | socket.Info(..) -> socket.Next(model, [])
  }
}

pub fn start_app(
  config: beryl.Config,
  init init: fn(socket.ConnectInfo(message)) -> #(model, List(socket.Effect)),
  update update: fn(model, socket.Input(message)) -> socket.Next(model),
) -> Result(beryl.Sockets, beryl.ConfigError) {
  use #(sockets, spec) <- result.try(beryl.supervised(config, init:, update:))
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(spec)
    |> static_supervisor.start()
  Ok(sockets)
}

pub fn start_observed(
  config: beryl.Config,
  inputs: process.Subject(socket.Input(Nil)),
) -> beryl.Sockets {
  let assert Ok(sockets) =
    start_app(config, init: accepting_init, update: fn(model, input) {
      process.send(inputs, input)
      accepting_update(model, input)
    })
  sockets
}

pub fn runtime_pid(sockets: beryl.Sockets) -> process.Pid {
  let assert Ok(pid) = beryl.app_runtime_pid(sockets)
  pid
}

pub fn connect(
  channels: beryl.Sockets,
  socket_id: String,
) -> process.Subject(String) {
  connect_with_seed_and_close(channels, socket_id, socket.empty_seed(), fn() {
    Nil
  })
}

pub fn connect_with_close(
  channels: beryl.Sockets,
  socket_id: String,
  close: fn() -> Nil,
) -> process.Subject(String) {
  connect_with_seed_and_close(channels, socket_id, socket.empty_seed(), close)
}

fn connect_with_seed_and_close(
  channels: beryl.Sockets,
  socket_id: String,
  seed: socket.ConnectSeed,
  close: fn() -> Nil,
) -> process.Subject(String) {
  let sent = process.new_subject()
  let assert Ok(owner) = transport.runtime_pid(channels)
  transport.admit_socket(
    sockets: channels,
    owner: owner,
    socket_id: socket_id,
    send: fn(message) {
      process.send(sent, message)
      Ok(Nil)
    },
    send_binary: fn(_data) { Ok(Nil) },
    codec: None,
    seed: seed,
    close: close,
  )
  |> should.equal(Ok(Nil))
  sent
}

pub fn route(channels: beryl.Sockets, socket_id: String, raw: String) -> Nil {
  let assert Ok(message) =
    codec.decode_text(transport.active_codec(channels))(raw)
  transport.route_decoded(channels, socket_id, message)
  |> should.equal(Ok(Nil))
}

pub fn join(
  channels: beryl.Sockets,
  socket_id: String,
  topic_name: String,
  join_reference: String,
  ref: String,
) -> Nil {
  route(
    channels,
    socket_id,
    "[\""
      <> join_reference
      <> "\",\""
      <> ref
      <> "\",\""
      <> topic_name
      <> "\",\"phx_join\",{}]",
  )
}

pub fn push(
  channels: beryl.Sockets,
  socket_id: String,
  topic_name: String,
  event_name: String,
  ref: String,
) -> Nil {
  route(
    channels,
    socket_id,
    "[null,\""
      <> ref
      <> "\",\""
      <> topic_name
      <> "\",\""
      <> event_name
      <> "\",{}]",
  )
}

pub fn join_ok(
  channels: beryl.Sockets,
  frames: process.Subject(String),
  socket_id: String,
  topic_name: String,
  join_reference: String,
  ref: String,
) -> Nil {
  join(channels, socket_id, topic_name, join_reference, ref)
  recv(frames) |> string.contains("\"status\":\"ok\"") |> should.be_true
}

pub fn recv(frames: process.Subject(String)) -> String {
  let assert Ok(frame) = process.receive(frames, 500)
  frame
}

pub fn recv_none(frames: process.Subject(String)) -> Nil {
  process.receive(frames, 100)
  |> should.be_error
  Nil
}

pub fn next_event(
  events: process.Subject(socket.Input(message)),
) -> socket.Input(message) {
  let assert Ok(event) = process.receive(events, 500)
  event
}
