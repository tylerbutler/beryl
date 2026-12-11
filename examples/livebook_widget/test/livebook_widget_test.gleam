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

pub fn join_ref_must_fit_the_binary_header_in_utf8_bytes_test() -> Nil {
  let valid = string.repeat("é", 127) <> "x"
  let assert Ok(frame) = decode_join(valid)
  codec.inbound_join_reference(frame) |> should.equal(Some(valid))
  decode_join(valid <> "x")
  |> should.equal(
    Error(codec.InvalidFormat("js_view join reference exceeds 255 bytes")),
  )
}

fn decode_join(ref: String) -> Result(codec.Inbound, codec.DecodeError) {
  codec.apply_decode_text(
    widget_wire.new(),
    "[\"" <> ref <> "\",\"1\",\"js_view\",\"phx_join\",{}]",
  )
}

pub fn invalid_credentials_do_not_attach_and_actor_replies_match_ids_test() -> Nil {
  use <- isolated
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
  let first = await_connect(session, "first")
  let second = await_connect(session, "second")
  process.receive(session.frames, 0) |> should.equal(Error(Nil))

  widget.deliver(second, widget.Init("second", "second.bin", "Second"))
  widget.deliver(first, widget.Init("first", "first.bin", "First"))
  expect_text(
    session,
    "[\"2\",null,\"js_view\",\"init:fixture-ref:second\",{\"root\":[[true],{\"filename\":\"second.bin\",\"label\":\"Second\"}]}]",
  )
  expect_text(
    session,
    "[\"2\",null,\"js_view\",\"init:fixture-ref:first\",{\"root\":[[true],{\"filename\":\"first.bin\",\"label\":\"First\"}]}]",
  )
  stop(session)
}

pub fn actor_down_fails_pending_init_and_ignores_late_completion_test() -> Nil {
  use <- isolated
  let session = start()
  join(session, "1")
  connect(session, "1", "2", "lost")
  let recipient = await_connect(session, "lost")
  process.kill(session.actor)
  expect_text(
    session,
    "[\"1\",null,\"js_view\",\"init:fixture-ref:lost\",{\"root\":[[false],null]}]",
  )

  widget.deliver(recipient, widget.Init("lost", "late.bin", "Late"))
  connect(session, "1", "3", "next")
  expect_text(
    session,
    "[\"1\",null,\"js_view\",\"init:fixture-ref:next\",{\"root\":[[false],null]}]",
  )
  stop(session)
}

pub fn killing_the_real_fixture_leaves_the_server_running_test() -> Nil {
  use <- isolated
  let assert Ok(fixture) = widget.start()
  let session =
    start_session(
      beryl.config(widget_wire.new()),
      widget.handler(fixture.data),
      fixture.pid,
      process.new_subject(),
    )
  join(session, "1")
  let monitor = process.monitor(fixture.pid)
  process.kill(fixture.pid)
  let assert Ok(process.ProcessDown(..)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
  connect(session, "1", "2", "lost")
  expect_text(
    session,
    "[\"1\",null,\"js_view\",\"init:fixture-ref:lost\",{\"root\":[[false],null]}]",
  )
  stop(session)
}

pub fn rejected_actor_down_retires_the_join_test() -> Nil {
  use <- isolated
  let assert Ok(limits) = overload.limits(items: 1, bytes: 1024)
  let joined = process.new_subject()
  let blocked = process.new_subject()
  let handler =
    channel.handler("js_view", fn(context) {
      process.send(joined, widget.Recipient(context.self, process.self()))
      channel.accept(Nil)
      |> channel.on_info(fn(_, _) {
        process.send(blocked, Nil)
        process.sleep_forever()
        channel.stay(Nil)
      })
    })
  let config =
    beryl.config(widget_wire.new()) |> beryl.with_worker_queue_limits(limits)
  let session =
    start_session(config, handler, process.self(), process.new_subject())
  join(session, "1")
  let assert Ok(recipient) = process.receive(joined, 1000)
  channel.notify(
    recipient.sender,
    widget.Init("first", "widget.bin", "Download"),
  )
  |> should.be_ok
  let assert Ok(Nil) = process.receive(blocked, 1000)
  widget.deliver(recipient, widget.ActorDown)
  expect_frame(session, wire.channel_error(Some("1"), "js_view"))
  join(session, "3")
  let assert Ok(_) = process.receive(joined, 1000)
  let assert Ok(Nil) = beryl.stop(session.sockets)
  Nil
}

pub fn actor_down_ends_the_pending_download_and_ignores_late_bytes_test() -> Nil {
  use <- isolated
  let session = start()
  join(session, "1")
  connect(session, "1", "2", "widget")
  let recipient = await_connect(session, "widget")
  widget.deliver(recipient, widget.Init("widget", "widget.bin", "Download"))
  expect_text(
    session,
    "[\"1\",null,\"js_view\",\"init:fixture-ref:widget\",{\"root\":[[true],{\"filename\":\"widget.bin\",\"label\":\"Download\"}]}]",
  )
  download(session, "3")
  let assert Ok(widget.Download(_)) = process.receive(session.requests, 1000)
  download(session, "4")
  expect_text(
    session,
    "[\"1\",\"4\",\"js_view\",\"phx_reply\",{\"status\":\"error\",\"response\":{\"reason\":\"widget download already pending\"}}]",
  )
  process.receive(session.requests, 0) |> should.equal(Error(Nil))

  process.kill(session.actor)
  expect_text(
    session,
    "[\"1\",null,\"js_view\",\"event:fixture-ref\",{\"root\":[[\"unavailable\"],null]}]",
  )
  widget.deliver(recipient, widget.DownloadReady(<<0, 255>>))
  download(session, "5")
  expect_text(
    session,
    "[\"1\",\"5\",\"js_view\",\"phx_reply\",{\"status\":\"error\",\"response\":{\"reason\":\"invalid widget event\"}}]",
  )
  stop(session)
}

pub fn leave_closes_the_old_sender_and_a_fresh_join_uses_its_own_scope_test() -> Nil {
  use <- isolated
  let session = start()
  join(session, "1")
  connect(session, "1", "2", "old")
  let old = await_connect(session, "old")

  route(session, "[\"1\",\"3\",\"js_view\",\"phx_leave\",{}]")
  expect_reply(session, "1", "3")
  expect_frame(session, wire.channel_close(Some("1"), "js_view"))

  join(session, "4")
  connect(session, "4", "5", "fresh")
  let current = await_connect(session, "fresh")
  case channel.notify(old.sender, widget.Init("old", "stale.bin", "Stale")) {
    Error(overload.Closed) | Error(overload.Unavailable) -> Nil
    result ->
      panic as {
        "stale sender unexpectedly admitted: " <> string.inspect(result)
      }
  }
  widget.deliver(current, widget.Init("fresh", "fresh.bin", "Fresh"))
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
  start_session(
    beryl.config(widget_wire.new()),
    widget.handler(subject),
    actor,
    requests,
  )
}

fn start_session(
  config: beryl.Config,
  handler: channel.Handler,
  actor: process.Pid,
  requests: process.Subject(widget.Request),
) -> Session {
  let assert Ok(#(sockets, specification)) =
    channel.supervised(config, handlers: [handler])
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

fn await_connect(session: Session, expected: String) -> widget.Recipient {
  let assert Ok(widget.Connect(recipient, id)) =
    process.receive(session.requests, 1000)
  id |> should.equal(expected)
  recipient
}

fn download(session: Session, ref: String) -> Nil {
  route(
    session,
    "[\"1\",\""
      <> ref
      <> "\",\"js_view\",\"event\",{\"root\":[[\"download\",\"fixture-ref\"],{}]}]",
  )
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

fn isolated(run: fn() -> Nil) -> Nil {
  let completed = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      run()
      process.send(completed, Nil)
      process.sleep_forever()
    })
  let monitor = process.monitor(caller)
  let result =
    process.new_selector()
    |> process.select_map(completed, fn(_) { Ok(Nil) })
    |> process.select_specific_monitor(monitor, Error)
    |> process.selector_receive(3500)
  process.kill(caller)
  case result {
    Ok(Error(_)) -> Nil
    Ok(Ok(Nil)) | Error(Nil) -> {
      let assert Ok(_) =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(down) { down })
        |> process.selector_receive(1000)
      Nil
    }
  }
  process.demonitor_process(monitor)
  case process.receive(completed, 0) {
    Ok(Nil) | Error(Nil) -> Nil
  }
  result |> should.equal(Ok(Ok(Nil)))
}
