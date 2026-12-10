
import beryl
import beryl/channel
import beryl/overload
import beryl/socket
import beryl/transport
import beryl/wire
import beryl/wire/codec
import gleam/erlang/process
import gleam/option.{None}
import gleam/otp/static_supervisor
import gleeunit/should

pub type Frames =
  process.Subject(String)

pub fn start(
  config: beryl.Config,
  handlers handlers: List(channel.Handler),
) -> beryl.Sockets {
  let assert Ok(#(sockets, child_specification)) =
    channel.supervised(config, handlers: handlers)
    as "the handler table and config are valid"
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(child_specification)
    |> static_supervisor.start()
    as "the channel supervision tree starts"
  sockets
}

pub fn connect(
  channels: beryl.Sockets,
  socket_id: String,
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
    seed: socket.empty_seed(),
    close: fn() { Nil },
  )
  |> should.equal(Ok(Nil))
  sent
}

pub fn text_only_codec() -> codec.Codec {
  let phoenix = wire.phoenix_codec()
  codec.new(
    decode_text: wire.decode_message,
    encode_reply: codec.encode_reply(phoenix),
    encode_push: codec.encode_push(phoenix),
    encode_heartbeat_reply: codec.encode_heartbeat_reply(phoenix),
  )
  |> codec.with_close_encoder(fn(join_reference, topic) {
    Ok(wire.channel_close(join_reference, topic))
  })
  |> codec.with_error_encoder(fn(join_reference, topic) {
    Ok(wire.channel_error(join_reference, topic))
  })
}

pub fn reason_name(reason: socket.StopReason) -> String {
  case reason {
    socket.Normal -> "normal"
    socket.Shutdown -> "shutdown"
    socket.HeartbeatTimeout -> "heartbeat_timeout"
    socket.Errored(detail) -> "errored:" <> detail
    socket.AdmissionRejected(error) ->
      "admission_rejected:" <> overload.describe(error)
    socket.EncodingFailed(error) ->
      "encoding_failed:" <> codec.format_encode_error(error)
  }
}

pub fn disconnect(channels: beryl.Sockets, socket_id: String) -> Nil {
  transport.socket_disconnected(channels, socket_id)
}

pub fn route(channels: beryl.Sockets, socket_id: String, raw: String) -> Nil {
  let assert Ok(decoded) =
    codec.decode_text(transport.active_codec(channels))(raw)
    as "the test frame is valid phoenix wire format"
  transport.route_decoded(channels, socket_id, decoded)
  |> should.equal(Ok(Nil))
}

pub fn route_binary(
  channels: beryl.Sockets,
  socket_id: String,
  data: BitArray,
) -> Nil {
  transport.route_binary(channels, socket_id, data)
  |> should.equal(Ok(Nil))
}

pub fn join(
  channels: beryl.Sockets,
  socket_id: String,
  topic_name: String,
  join_reference: String,
  ref: String,
) -> Nil {
  join_with(channels, socket_id, topic_name, join_reference, ref, "{}")
}

pub fn join_with(
  channels: beryl.Sockets,
  socket_id: String,
  topic_name: String,
  join_reference: String,
  ref: String,
  payload: String,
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
      <> "\",\"phx_join\","
      <> payload
      <> "]",
  )
}

pub fn leave(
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
      <> "\",\"phx_leave\",{}]",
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

pub fn recv(frames: process.Subject(String)) -> String {
  let assert Ok(frame) = process.receive(frames, 500) as "a frame was sent"
  frame
}

pub fn recv_none(frames: process.Subject(String)) -> Nil {
  process.receive(frames, 100) |> should.be_error
  Nil
}

pub fn next_trace(trace: process.Subject(String)) -> String {
  let assert Ok(line) = process.receive(trace, 500) as "a trace was recorded"
  line
}

pub fn no_trace(trace: process.Subject(String)) -> Nil {
  process.receive(trace, 100) |> should.be_error
  Nil
}
