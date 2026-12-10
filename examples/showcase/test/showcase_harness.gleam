
import beryl
import beryl/channel
import beryl/socket
import beryl/transport
import beryl/wire
import beryl/wire/codec
import collab_document/auth
import collab_document/document_store
import example_helper/broadcast_hub as hub
import example_helper/session_presence
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/otp/static_supervisor
import gleam/string
import gleeunit/should
import showcase

pub type System {
  System(
    sockets: beryl.Sockets,
    secret: BitArray,
    presence: session_presence.Tracker,
  )
}

pub type Frames =
  process.Subject(String)

pub fn start(_replica: String) -> System {
  start_with_config(beryl.config(wire.phoenix_codec()))
}

pub fn start_with_config(config: beryl.Config) -> System {
  let assert Ok(presence_tracker) = session_presence.start()
  let #(groups, groups_specification) = showcase.public_rooms()
  let assert Ok(store) = document_store.start()
  let assert Ok(broadcast_hub) = hub.start()
  let secret = auth.new_secret()

  // Errors only: the runtime's info/warn lines would bury the test output.
  let config =
    config
    |> beryl.with_logging(beryl.logging_config(
      level: beryl.ErrorLevel,
      include_payloads: False,
    ))

  let assert Ok(#(sockets, specification)) =
    channel.supervised(
      config,
      handlers: showcase.handlers(showcase.Dependencies(
        presence: presence_tracker,
        groups: groups,
        store: store,
        secret: secret,
        hub: broadcast_hub,
      )),
    )

  session_presence.configure(presence_tracker, sockets)
  hub.bind(broadcast_hub, sockets)
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(groups_specification)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()

  System(sockets: sockets, secret: secret, presence: presence_tracker)
}

pub fn stop(system: System) -> Nil {
  let assert Ok(Nil) = beryl.stop(system.sockets)
  let assert Ok(Nil) = session_presence.stop(system.presence)
  Nil
}

pub fn presence_is_running(system: System) -> Bool {
  session_presence.is_running(system.presence)
}

pub fn token(system: System, tenant: String) -> String {
  auth.sign_tenant(tenant, system.secret)
}

pub fn connect(system: System, socket_id: String) -> Frames {
  let sent = process.new_subject()
  let assert Ok(owner) = transport.runtime_pid(system.sockets)
  transport.admit_socket(
    sockets: system.sockets,
    owner: owner,
    socket_id: socket_id,
    send: fn(message) {
      process.send(sent, message)
      Ok(Nil)
    },
    send_binary: fn(_data) { Ok(Nil) },
    codec: None,
    seed: socket.empty_seed(),
    close: fn() { Nil },
  )
  |> should.equal(Ok(Nil))
  sent
}

pub fn disconnect(system: System, socket_id: String) -> Nil {
  transport.socket_disconnected(system.sockets, socket_id)
}

pub fn route(system: System, socket_id: String, raw: String) -> Nil {
  let assert Ok(decoded) =
    codec.decode_text(transport.active_codec(system.sockets))(raw)
    as "the test frame is valid phoenix wire format"
  let assert Ok(Nil) =
    transport.route_decoded(system.sockets, socket_id, decoded)
  Nil
}

pub fn join(
  system: System,
  socket_id: String,
  topic: String,
  ref: String,
  payload: String,
) -> Nil {
  frame(system, socket_id, ref, ref, topic, "phx_join", payload)
}

pub fn leave(
  system: System,
  socket_id: String,
  topic: String,
  join_reference: String,
  ref: String,
) -> Nil {
  frame(system, socket_id, join_reference, ref, topic, "phx_leave", "{}")
}

pub fn push(
  system: System,
  socket_id: String,
  topic: String,
  event: String,
  ref: String,
  payload: String,
) -> Nil {
  frame(system, socket_id, "1", ref, topic, event, payload)
}

pub fn push_refless(
  system: System,
  socket_id: String,
  topic: String,
  event: String,
  payload: String,
) -> Nil {
  route(
    system,
    socket_id,
    "[\"1\",null,\"" <> topic <> "\",\"" <> event <> "\"," <> payload <> "]",
  )
}

fn frame(
  system: System,
  socket_id: String,
  join_reference: String,
  ref: String,
  topic: String,
  event: String,
  payload: String,
) -> Nil {
  route(
    system,
    socket_id,
    "[\""
      <> join_reference
      <> "\",\""
      <> ref
      <> "\",\""
      <> topic
      <> "\",\""
      <> event
      <> "\","
      <> payload
      <> "]",
  )
}

pub fn receive(frames: Frames) -> String {
  let assert Ok(sent) = process.receive(frames, 500) as "a frame was sent"
  sent
}

pub fn receive_until(frames: Frames, fragments: List(String)) -> List(String) {
  drain(frames, fragments, [])
}

pub fn expect(frames: Frames, fragments: List(String)) -> String {
  let assert Ok(matched) = list.last(receive_until(frames, fragments))
    as "a matching frame was sent"
  matched
}

pub fn drain_all(frames: Frames) -> List(String) {
  collect(frames, [])
}

fn collect(frames: Frames, seen: List(String)) -> List(String) {
  case process.receive(frames, 200) {
    Error(Nil) -> seen
    Ok(frame) -> collect(frames, list.append(seen, [frame]))
  }
}

pub fn expect_silence(frames: Frames) -> Nil {
  process.receive(frames, 100) |> should.be_error
  Nil
}

pub fn contains(frame: String, fragments: List(String)) -> Bool {
  list.all(fragments, string.contains(frame, _))
}

fn drain(
  frames: Frames,
  fragments: List(String),
  seen: List(String),
) -> List(String) {
  let next = receive(frames)
  let seen = list.append(seen, [next])
  case contains(next, fragments) {
    True -> seen
    False -> drain(frames, fragments, seen)
  }
}
