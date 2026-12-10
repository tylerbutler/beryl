import beryl
import beryl/channel
import beryl/overload
import beryl/socket
import beryl/transport
import beryl/wire
import beryl/wire/codec
import gleam/erlang/process
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/otp/static_supervisor
import gleam/string
import gleeunit
import gleeunit/should
import livebook_widget/widget
import livebook_widget/widget_wire

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn custom_codec_emits_scoped_phoenix_kind_zero_with_annotated_bytes_test() -> Nil {
  let bytes = <<0, 255, 128, 13, 10>>
  let assert Ok(payload) = widget_wire.download("12", bytes)
  let assert Ok(codec.BinaryFrame(frame)) =
    codec.apply_encode_push(
      widget_wire.new(),
      "js_view",
      "event:fixture-ref",
      payload,
    )
  let assert <<
    0,
    2,
    7,
    17,
    "12":utf8,
    "js_view":utf8,
    "event:fixture-ref":utf8,
    size:32,
    metadata:bytes-size(size),
    file:bytes,
  >> = frame
  metadata |> should.equal(<<"[[\"download_content\"],{}]":utf8>>)
  file |> should.equal(bytes)
}

pub fn invalid_credentials_do_not_attach_and_actor_replies_keep_connect_order_test() -> Nil {
  let session = start()
  route(
    session,
    "[\"1\",\"1\",\"js_view\",\"phx_join\",{\"session_token\":\"wrong\"}]",
  )
  expect_text(
    session,
    "[\"1\",\"1\",\"js_view\",\"phx_reply\",{\"status\":\"error\",\"response\":{\"reason\":\"invalid token\"}}]",
  )

  join(session, "2")
  route(
    session,
    "[\"2\",\"3\",\"js_view\",\"connect\",{\"connect_token\":\"wrong\",\"ref\":\"fixture-ref\",\"id\":\"bad\"}]",
  )
  expect_text(
    session,
    "[\"2\",\"3\",\"js_view\",\"phx_reply\",{\"status\":\"error\",\"response\":{\"reason\":\"invalid widget connection\"}}]",
  )
  route(
    session,
    "[\"2\",\"4\",\"js_view\",\"connect\",{\"connect_token\":\"fixture-connect\",\"ref\":\"other\",\"id\":\"bad\"}]",
  )
  expect_text(
    session,
    "[\"2\",\"4\",\"js_view\",\"phx_reply\",{\"status\":\"error\",\"response\":{\"reason\":\"invalid widget connection\"}}]",
  )

  connect(session, "2", "5", "first")
  connect(session, "2", "6", "second")
  let first = await_connect(session)
  let second = await_connect(session)
  process.receive(session.frames, 0) |> should.equal(Error(Nil))

  channel.notify(first, widget.Init("first.bin", "First")) |> should.be_ok
  channel.notify(second, widget.Init("second.bin", "Second")) |> should.be_ok
  expect_text(
    session,
    "[\"2\",null,\"js_view\",\"init:fixture-ref:first\",{\"root\":[[true],{\"filename\":\"first.bin\",\"label\":\"First\"}]}]",
  )
  expect_text(
    session,
    "[\"2\",null,\"js_view\",\"init:fixture-ref:second\",{\"root\":[[true],{\"filename\":\"second.bin\",\"label\":\"Second\"}]}]",
  )
  stop(session)
}

pub fn actor_down_fails_pending_init_and_ignores_late_completion_test() -> Nil {
  let session = start()
  join(session, "1")
  connect(session, "1", "2", "lost")
  let sender = await_connect(session)
  process.kill(session.actor)
  expect_text(
    session,
    "[\"1\",null,\"js_view\",\"init:fixture-ref:lost\",{\"root\":[[false],null]}]",
  )

  channel.notify(sender, widget.Init("late.bin", "Late")) |> should.be_ok
  connect(session, "1", "3", "next")
  expect_text(
    session,
    "[\"1\",null,\"js_view\",\"init:fixture-ref:next\",{\"root\":[[false],null]}]",
  )
  stop(session)
}

pub fn leave_closes_the_old_sender_and_a_fresh_join_uses_its_own_scope_test() -> Nil {
  let session = start()
  join(session, "1")
  connect(session, "1", "2", "old")
  let old = await_connect(session)

  route(session, "[\"1\",\"3\",\"js_view\",\"phx_leave\",{}]")
  expect_reply(session, "1", "3")
  expect_frame(session, wire.channel_close(Some("1"), "js_view"))

  join(session, "4")
  connect(session, "4", "5", "fresh")
  let current = await_connect(session)
  case channel.notify(old, widget.Init("stale.bin", "Stale")) {
    Error(overload.Closed) | Error(overload.Unavailable) -> Nil
    result ->
      panic as {
        "stale sender unexpectedly admitted: " <> string.inspect(result)
      }
  }
  channel.notify(current, widget.Init("fresh.bin", "Fresh")) |> should.be_ok
  expect_text(
    session,
    "[\"4\",null,\"js_view\",\"init:fixture-ref:fresh\",{\"root\":[[true],{\"filename\":\"fresh.bin\",\"label\":\"Fresh\"}]}]",
  )
  stop(session)
}

type Session {
  Session(
    sockets: beryl.Sockets,
    actor: process.Pid,
    requests: process.Subject(widget.Request),
    frames: process.Subject(codec.Frame),
  )
}

fn start() -> Session {
  let requests = process.new_subject()
  let ready = process.new_subject()
  let owner = process.self()
  let actor =
    process.spawn_unlinked(fn() {
      let subject = process.new_subject()
      let watch = process.monitor(owner)
      let selector =
        process.new_selector()
        |> process.select_map(subject, Some)
        |> process.select_specific_monitor(watch, fn(_) { None })
      process.send(ready, subject)
      forward(selector, requests)
    })
  let assert Ok(subject) = process.receive(ready, 1000)
  let assert Ok(#(sockets, specification)) =
    channel.supervised(beryl.config(widget_wire.new()), handlers: [
      widget.handler(subject),
    ])
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()
  let assert Ok(runtime) = transport.runtime_pid(sockets)
  let frames = process.new_subject()
  let assert Ok(Nil) =
    transport.admit_socket(
      sockets:,
      owner: runtime,
      socket_id: "widget-test",
      send: fn(text) {
        process.send(frames, codec.TextFrame(text))
        Ok(Nil)
      },
      send_binary: fn(bytes) {
        process.send(frames, codec.BinaryFrame(bytes))
        Ok(Nil)
      },
      codec: None,
      seed: socket.empty_seed(),
      close: fn() { Nil },
    )
  Session(sockets, actor, requests, frames)
}

fn forward(
  selector: process.Selector(Option(widget.Request)),
  requests: process.Subject(widget.Request),
) -> Nil {
  case process.selector_receive_forever(selector) {
    Some(request) -> {
      process.send(requests, request)
      forward(selector, requests)
    }
    None -> Nil
  }
}

fn route(session: Session, raw: String) -> Nil {
  let assert Ok(frame) = codec.apply_decode_text(widget_wire.new(), raw)
  let assert Ok(Nil) =
    transport.route_decoded(session.sockets, "widget-test", frame)
  Nil
}

fn join(session: Session, ref: String) -> Nil {
  route(
    session,
    "[\""
      <> ref
      <> "\",\""
      <> ref
      <> "\",\"js_view\",\"phx_join\",{\"session_token\":\"fixture-session\"}]",
  )
  expect_reply(session, ref, ref)
}

fn connect(session: Session, join_ref: String, ref: String, id: String) -> Nil {
  route(
    session,
    "[\""
      <> join_ref
      <> "\",\""
      <> ref
      <> "\",\"js_view\",\"connect\",{\"connect_token\":\"fixture-connect\",\"ref\":\"fixture-ref\",\"id\":\""
      <> id
      <> "\"}]",
  )
}

fn await_connect(session: Session) -> channel.Sender(widget.Info) {
  let assert Ok(widget.Connect(sender)) =
    process.receive(session.requests, 1000)
  sender
}

fn expect_reply(session: Session, join_ref: String, ref: String) -> Nil {
  expect_frame(
    session,
    wire.reply_json(
      Some(join_ref),
      Some(ref),
      "js_view",
      codec.StatusOk,
      json.object([]),
    ),
  )
}

fn expect_text(session: Session, text: String) -> Nil {
  expect_frame(session, codec.TextFrame(text))
}

fn expect_frame(session: Session, frame: codec.Frame) -> Nil {
  process.receive(session.frames, 1000) |> should.equal(Ok(frame))
}

fn stop(session: Session) -> Nil {
  let assert Ok(Nil) = beryl.stop(session.sockets)
  process.kill(session.actor)
}
