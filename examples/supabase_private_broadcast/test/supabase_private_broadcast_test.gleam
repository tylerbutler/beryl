import beryl/pubsub
import beryl/wire
import beryl/wire/codec
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should
import gluegun/connection
import gluegun/error
import gluegun/message
import gluegun/websocket
import supabase_private_broadcast.{type Fixture}
import supabase_private_broadcast/broadcast
import unitest

const amber_route = "private:amber:realtime:updates"

const indigo_route = "private:indigo:realtime:updates"

pub fn main() -> Nil {
  unitest.main()
}

pub fn identical_wire_topics_keep_each_tenants_broadcasts_private_test() -> Nil {
  use fixture <- with_fixture
  let amber_sender = connect(fixture, "demo-amber-writer")
  let amber_peer = connect(fixture, "demo-amber-writer")
  let indigo_sender = connect(fixture, "demo-indigo-writer")
  let indigo_peer = connect(fixture, "demo-indigo-writer")

  join(amber_sender, "amber-sender", config(ack: True, include_sender: False))
  join(amber_peer, "amber-peer", private_config(True))
  join(indigo_sender, "indigo-sender", config(ack: False, include_sender: True))
  join(indigo_peer, "indigo-peer", private_config(True))
  pubsub.subscriber_count(fixture.bus, amber_route)
  |> should.equal(Ok(2))
  pubsub.subscriber_count(fixture.bus, indigo_route)
  |> should.equal(Ok(2))

  let amber_message = envelope("amber-send")
  let spoofed =
    json.object([
      #("type", json.string("broadcast")),
      #("event", json.string("update")),
      #("payload", json.string("amber-send")),
      #("tenant", json.string("indigo")),
    ])
  publish(amber_sender, "amber-sender", "send-a", spoofed)
  expect_reply(amber_sender, "amber-sender", "send-a", "ok", json.object([]))
  expect_broadcast(amber_peer, amber_message)

  let indigo_message = envelope("indigo-send")
  publish(indigo_sender, "indigo-sender", "send-b", indigo_message)
  expect_broadcast(indigo_sender, indigo_message)
  expect_broadcast(indigo_peer, indigo_message)

  let default_message = envelope("default-send")
  publish(amber_peer, "amber-peer", "send-default", default_message)
  expect_broadcast(amber_sender, default_message)

  // Only the private routes have app subscribers, not the wire topic.
  publish_to_bus(fixture, broadcast.topic, envelope("wire-topic"))
  let amber_bus_message = envelope("amber-pubsub")
  let indigo_bus_message = envelope("indigo-pubsub")
  publish_to_bus(fixture, amber_route, amber_bus_message)
  publish_to_bus(fixture, indigo_route, indigo_bus_message)
  expect_broadcast(amber_sender, amber_bus_message)
  expect_broadcast(amber_peer, amber_bus_message)
  expect_broadcast(indigo_sender, indigo_bus_message)
  expect_broadcast(indigo_peer, indigo_bus_message)

  [amber_sender, amber_peer, indigo_sender, indigo_peer]
  |> list.each(expect_live_and_quiet)
  close_all([amber_sender, amber_peer, indigo_sender, indigo_peer])
}

pub fn private_join_and_publish_require_independent_grants_test() -> Nil {
  use fixture <- with_fixture
  let amber = #("authorization", "Bearer demo-amber-writer")
  let indigo = #("authorization", "Bearer demo-indigo-writer")
  assert_upgrade_denied(fixture, [])
  assert_upgrade_denied(fixture, [#("authorization", "Bearer unknown")])
  assert_upgrade_denied(fixture, [amber, indigo])

  let writer = connect(fixture, "demo-amber-writer")
  let reader = connect(fixture, "demo-amber-reader")
  let silent_reader = connect(fixture, "demo-amber-reader")
  let write_only = connect(fixture, "demo-amber-write-only")

  send_join(writer, broadcast.topic, "not-private", private_config(False))
  expect_reply(
    writer,
    "not-private",
    "not-private",
    "error",
    reason("private_required"),
  )

  let unknown_topic = "realtime:indigo:updates"
  send_join(writer, unknown_topic, "other-topic", private_config(True))
  let refusal = receive(writer)
  codec.inbound_topic(refusal) |> should.equal(unknown_topic)
  assert_reply(refusal, "other-topic", "other-topic", "error")

  send_join(write_only, broadcast.topic, "write-only", private_config(True))
  expect_reply(
    write_only,
    "write-only",
    "write-only",
    "error",
    reason("unauthorized"),
  )
  pubsub.subscriber_count(fixture.bus, amber_route)
  |> should.equal(Ok(0))

  join(writer, "writer", config(ack: True, include_sender: False))
  join(reader, "reader", config(ack: True, include_sender: True))
  join(silent_reader, "silent", private_config(True))

  publish(reader, "reader", "denied", envelope("denied"))
  expect_reply(reader, "reader", "denied", "error", send_error("unauthorized"))
  publish(silent_reader, "silent", "denied-silent", envelope("denied-silent"))

  publish(writer, "writer", "malformed", json.object([]))
  expect_reply(
    writer,
    "writer",
    "malformed",
    "error",
    send_error("invalid_broadcast"),
  )

  let allowed = envelope("allowed")
  publish(writer, "writer", "allowed", allowed)
  expect_reply(writer, "writer", "allowed", "ok", json.object([]))
  expect_broadcast(reader, allowed)
  expect_broadcast(silent_reader, allowed)
  [writer, reader, silent_reader, write_only]
  |> list.each(expect_live_and_quiet)
  close_all([writer, reader, silent_reader, write_only])
}

pub fn leave_and_disconnect_release_the_app_subscription_test() -> Nil {
  use fixture <- with_fixture
  let client = connect(fixture, "demo-amber-writer")
  join(client, "first", config(ack: True, include_sender: True))
  pubsub.subscriber_count(fixture.bus, amber_route)
  |> should.equal(Ok(1))

  let last = envelope("before-leave")
  publish(client, "first", "last-send", last)
  websocket.send_text(
    client,
    "[\"first\",null,\"realtime:updates\",\"phx_leave\",{}]",
  )
  |> should.equal(Ok(Nil))
  expect_broadcast(client, last)
  expect_reply(client, "first", "last-send", "ok", json.object([]))
  let left = receive(client)
  codec.inbound_topic(left) |> should.equal(broadcast.topic)
  codec.inbound_join_reference(left) |> should.equal(Some("first"))
  codec.inbound_kind(left) |> should.equal(codec.Event("phx_close"))
  wait_for_no_subscribers(fixture.bus, amber_route, 100)
  publish_to_bus(fixture, amber_route, envelope("after-leave"))

  join(client, "second", private_config(True))
  let fresh = envelope("second-join")
  publish_to_bus(fixture, amber_route, fresh)
  expect_broadcast(client, fresh)
  expect_live_and_quiet(client)

  close_all([client])
  wait_for_no_subscribers(fixture.bus, amber_route, 100)
}

fn with_fixture(run: fn(Fixture) -> Nil) -> Nil {
  let done = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      let assert Ok(fixture) = supabase_private_broadcast.start()
      // The fixed scope can still be removing relays from the previous case.
      wait_for_no_subscribers(fixture.bus, amber_route, 100)
      wait_for_no_subscribers(fixture.bus, indigo_route, 100)
      run(fixture)
      process.send(done, Nil)
      process.sleep_forever()
    })
  let monitor = process.monitor(owner)
  let outcome =
    process.new_selector()
    |> process.select_map(done, Ok)
    |> process.select_specific_monitor(monitor, Error)
    |> process.selector_receive(15_000)
  process.demonitor_process(monitor)
  process.send_abnormal_exit(owner, atom.create("shutdown"))
  outcome |> should.equal(Ok(Ok(Nil)))
}

fn open(
  fixture: Fixture,
  headers: List(#(String, String)),
) -> Result(websocket.Socket, error.GluegunError) {
  let assert Ok(timeout) = connection.milliseconds(750)
  websocket.connect(
    host: "127.0.0.1",
    port: fixture.port,
    path: "/socket/websocket?vsn=2.0.0",
    options: websocket.options()
      |> websocket.with_timeout(timeout)
      |> websocket.with_headers(headers),
  )
}

fn connect(fixture: Fixture, token: String) -> websocket.Socket {
  let assert Ok(client) =
    open(fixture, [#("authorization", "Bearer " <> token)])
  client
}

fn assert_upgrade_denied(
  fixture: Fixture,
  headers: List(#(String, String)),
) -> Nil {
  let assert Error(error.InvalidMessage(_)) = open(fixture, headers)
  Nil
}

fn close_all(clients: List(websocket.Socket)) -> Nil {
  list.each(clients, fn(client) {
    websocket.close(client) |> should.equal(Ok(Nil))
  })
}

fn send(
  client: websocket.Socket,
  join_ref: Option(String),
  reference: String,
  topic: String,
  event: String,
  payload: json.Json,
) -> Nil {
  let join_ref = case join_ref {
    None -> json.null()
    Some(value) -> json.string(value)
  }
  json.array(
    [
      join_ref,
      json.string(reference),
      json.string(topic),
      json.string(event),
      payload,
    ],
    fn(value) { value },
  )
  |> json.to_string
  |> websocket.send_text(client, _)
  |> should.equal(Ok(Nil))
}

fn receive(client: websocket.Socket) -> codec.Inbound {
  let assert Ok(message.Text(text)) = websocket.receive_app_frame(client)
  let assert Ok(frame) = wire.decode_message(text)
  frame
}

fn join(client: websocket.Socket, reference: String, config: json.Json) -> Nil {
  send_join(client, broadcast.topic, reference, config)
  expect_reply(client, reference, reference, "ok", json.object([]))
}

fn send_join(
  client: websocket.Socket,
  topic: String,
  reference: String,
  config: json.Json,
) -> Nil {
  send(client, Some(reference), reference, topic, "phx_join", config)
}

fn publish(
  client: websocket.Socket,
  join_ref: String,
  reference: String,
  payload: json.Json,
) -> Nil {
  send(client, Some(join_ref), reference, broadcast.topic, "broadcast", payload)
}

fn publish_to_bus(fixture: Fixture, topic: String, payload: json.Json) -> Nil {
  pubsub.broadcast(fixture.bus, topic, "broadcast", payload)
  |> should.equal(Ok(Nil))
}

fn config(ack ack: Bool, include_sender include_sender: Bool) -> json.Json {
  json.object([
    #(
      "config",
      json.object([
        #("private", json.bool(True)),
        #(
          "broadcast",
          json.object([
            #("ack", json.bool(ack)),
            #("self", json.bool(include_sender)),
          ]),
        ),
      ]),
    ),
  ])
}

fn private_config(enabled: Bool) -> json.Json {
  json.object([#("config", json.object([#("private", json.bool(enabled))]))])
}

fn reason(reason: String) -> json.Json {
  json.object([#("reason", json.string(reason))])
}

fn send_error(reason: String) -> json.Json {
  json.object([#("error", json.string(reason))])
}

fn envelope(marker: String) -> json.Json {
  json.object([
    #("type", json.string("broadcast")),
    #("event", json.string("update")),
    #("payload", json.string(marker)),
  ])
}

fn assert_reply(
  frame: codec.Inbound,
  join_ref: String,
  reference: String,
  status: String,
) -> Nil {
  codec.inbound_kind(frame) |> should.equal(codec.Event("phx_reply"))
  codec.inbound_join_reference(frame) |> should.equal(Some(join_ref))
  codec.inbound_reference(frame) |> should.equal(Some(reference))
  let decoder = {
    use status <- decode.field("status", decode.string)
    decode.success(status)
  }
  decode.run(codec.inbound_payload(frame), decoder)
  |> should.equal(Ok(status))
}

fn expect_reply(
  client: websocket.Socket,
  join_ref: String,
  reference: String,
  status: String,
  response: json.Json,
) -> Nil {
  let frame = receive(client)
  codec.inbound_topic(frame) |> should.equal(broadcast.topic)
  assert_reply(frame, join_ref, reference, status)
  codec.inbound_payload(frame)
  |> assert_payload(
    json.object([#("status", json.string(status)), #("response", response)]),
  )
}

fn expect_broadcast(client: websocket.Socket, payload: json.Json) -> Nil {
  let frame = receive(client)
  codec.inbound_topic(frame) |> should.equal(broadcast.topic)
  codec.inbound_kind(frame) |> should.equal(codec.Event("broadcast"))
  codec.inbound_join_reference(frame) |> should.equal(None)
  codec.inbound_reference(frame) |> should.equal(None)
  codec.inbound_payload(frame) |> assert_payload(payload)
}

fn assert_payload(actual: Dynamic, expected: json.Json) -> Nil {
  let assert Ok(expected) = json.parse(json.to_string(expected), decode.dynamic)
  actual |> should.equal(expected)
}

fn expect_live_and_quiet(client: websocket.Socket) -> Nil {
  send(client, None, "alive", "phoenix", "heartbeat", json.object([]))
  let frame = receive(client)
  codec.inbound_topic(frame) |> should.equal("phoenix")
  codec.inbound_kind(frame) |> should.equal(codec.Event("phx_reply"))
  codec.inbound_reference(frame) |> should.equal(Some("alive"))
  websocket.receive_app_frame(client) |> should.equal(Error(error.Timeout))
}

fn wait_for_no_subscribers(
  bus: pubsub.Pubsub(json.Json),
  route: String,
  attempts: Int,
) -> Nil {
  case pubsub.subscriber_count(bus, route) {
    Ok(0) -> Nil
    Ok(_) if attempts > 0 -> {
      process.sleep(10)
      wait_for_no_subscribers(bus, route, attempts - 1)
    }
    other ->
      panic as { "expected no subscribers, got " <> string.inspect(other) }
  }
}
