//// Behavioural tests for per-channel rate-limit bucket accounting on the
//// app runtime: buckets are only created for joined topics, are capped per
//// socket, survive topic leave/rejoin, and are released on socket teardown.

import app_test_helper
import beryl
import beryl/snapshot
import beryl/socket.{AcceptJoin, Binary, Closed, Info, Join, Message, Next}
import beryl/wire
import gleam/erlang/process
import gleam/int
import gleam/option
import gleeunit/should
import test_helper

/// Start an app that accepts every join and forwards events to the
/// observer, with a generous channel rate but a small bucket cap.
fn start_capped_app(
  max_keys: Int,
  events: process.Subject(socket.Input(Nil)),
) -> beryl.Sockets {
  start_capped_app_with(max_keys, events, beryl.config(wire.phoenix_codec()))
}

fn start_capped_app_with(
  max_keys: Int,
  events: process.Subject(socket.Input(Nil)),
  base: beryl.Config,
) -> beryl.Sockets {
  let assert Ok(channels) =
    app_test_helper.start_app(
      base
        |> beryl.with_channel_rate(per_second: 1000, burst: 1000)
        |> beryl.with_channel_rate_max_keys_per_socket(max_keys: max_keys),
      init: fn(_info) { #(Nil, []) },
      update: fn(model, input) {
        process.send(events, input)
        case input {
          Join(_, _, ref) -> Next(model, [AcceptJoin(ref, option.None)])
          Message(..) | Binary(..) | Closed(..) | Info(..) -> Next(model, [])
        }
      },
    )
  channels
}

/// Wait for a `Message` event on the given topic, skipping other events.
fn expect_handled(
  events: process.Subject(socket.Input(Nil)),
  topic: String,
) -> Nil {
  case process.receive(events, 500) {
    Ok(Message(received_topic, _, _, _)) if received_topic == topic -> Nil
    Ok(_other) -> expect_handled(events, topic)
    Error(Nil) -> should.fail()
  }
}

/// Assert that no `Message` event for the topic arrives.
fn expect_dropped(
  events: process.Subject(socket.Input(Nil)),
  topic: String,
) -> Nil {
  case process.receive(events, 100) {
    Ok(Message(received_topic, _, _, _)) if received_topic == topic ->
      should.fail()
    Ok(_other) -> expect_dropped(events, topic)
    Error(Nil) -> Nil
  }
}

/// Discard everything currently queued on the observer.
fn drain_events(events: process.Subject(socket.Input(Nil))) -> Nil {
  case process.receive(events, 0) {
    Ok(_) -> drain_events(events)
    Error(Nil) -> Nil
  }
}

fn event_frame(
  channels: beryl.Sockets,
  socket_id: String,
  topic: String,
  ref: String,
) -> Nil {
  app_test_helper.route(
    channels,
    socket_id,
    "[null,\"" <> ref <> "\",\"" <> topic <> "\",\"client_event\",{}]",
  )
}

fn leave(
  channels: beryl.Sockets,
  socket_id: String,
  topic: String,
  ref: String,
) -> Nil {
  app_test_helper.route(
    channels,
    socket_id,
    "[\"join-"
      <> topic
      <> "\",\""
      <> ref
      <> "\",\""
      <> topic
      <> "\",\"phx_leave\",{}]",
  )
}

fn join(channels: beryl.Sockets, socket_id: String, topic: String) -> Nil {
  app_test_helper.join(
    channels,
    socket_id,
    topic,
    "join-" <> topic,
    "join-" <> topic,
  )
}

pub fn unjoined_events_do_not_consume_channel_bucket_cap_test() -> Nil {
  let events = process.new_subject()
  let channels = start_capped_app(1, events)

  let _frames = app_test_helper.connect(channels, "socket-131")

  // A flood of events for never-joined topics must not create buckets and
  // must not consume the per-socket cap.
  send_unjoined_events(channels, 50)
  process.sleep(50)
  drain_events(events)

  // The single cap slot is still available for a legitimately joined topic.
  join(channels, "socket-131", "room:one")
  event_frame(channels, "socket-131", "room:one", "ref-one")
  expect_handled(events, "room:one")

  let assert Ok(Nil) = beryl.stop(channels)
  Nil
}

pub fn joined_topics_cannot_exceed_channel_bucket_cap_test() -> Nil {
  let events = process.new_subject()
  let channels = start_capped_app(2, events)

  let _frames = app_test_helper.connect(channels, "socket-cap")
  join(channels, "socket-cap", "room:one")
  join(channels, "socket-cap", "room:two")
  join(channels, "socket-cap", "room:three")

  event_frame(channels, "socket-cap", "room:one", "ref-one")
  expect_handled(events, "room:one")
  event_frame(channels, "socket-cap", "room:two", "ref-two")
  expect_handled(events, "room:two")

  // The third topic would need a third bucket, over the cap: dropped.
  event_frame(channels, "socket-cap", "room:three", "ref-three")
  expect_dropped(events, "room:three")

  let assert Ok(Nil) = beryl.stop(channels)
  Nil
}

pub fn channel_bucket_cap_is_isolated_per_socket_test() -> Nil {
  let events = process.new_subject()
  let channels = start_capped_app(1, events)

  let _frames_one = app_test_helper.connect(channels, "socket-one")
  let _frames_two = app_test_helper.connect(channels, "socket-two")
  join(channels, "socket-one", "room:one")
  join(channels, "socket-two", "room:two")
  drain_events(events)

  event_frame(channels, "socket-one", "room:one", "ref-one")
  expect_handled(events, "room:one")
  event_frame(channels, "socket-two", "room:two", "ref-two")
  expect_handled(events, "room:two")

  let assert Ok(Nil) = beryl.stop(channels)
  Nil
}

pub fn heartbeat_eviction_releases_channel_buckets_test() -> Nil {
  let events = process.new_subject()
  let channels =
    start_capped_app_with(
      1,
      events,
      beryl.config(wire.phoenix_codec())
        |> beryl.with_heartbeat(timeout_milliseconds: 40),
    )

  let _frames = app_test_helper.connect(channels, "socket-heartbeat")
  join(channels, "socket-heartbeat", "room:one")
  event_frame(channels, "socket-heartbeat", "room:one", "ref-one")
  expect_handled(events, "room:one")

  // Wait for eviction and the router's removal before reusing the socket id.
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = snapshot.get(channels)
      snapshot.connected_sockets(current) == 0
    },
    1000,
    5,
  )

  // A reconnect under the same socket id starts with a free cap: if the old
  // bucket had leaked, this event would exceed max_keys_per_socket = 1.
  let _frames = app_test_helper.connect(channels, "socket-heartbeat")
  join(channels, "socket-heartbeat", "room:two")
  drain_events(events)
  event_frame(channels, "socket-heartbeat", "room:two", "ref-two")
  expect_handled(events, "room:two")

  let assert Ok(Nil) = beryl.stop(channels)
  Nil
}

pub fn leave_preserves_channel_buckets_and_their_cap_test() -> Nil {
  let events = process.new_subject()
  let channels = start_capped_app(2, events)

  let _frames = app_test_helper.connect(channels, "socket-leave")
  join(channels, "socket-leave", "room:one")
  join(channels, "socket-leave", "room:two")
  event_frame(channels, "socket-leave", "room:one", "ref-one")
  expect_handled(events, "room:one")
  event_frame(channels, "socket-leave", "room:two", "ref-two")
  expect_handled(events, "room:two")

  // A left topic still occupies its bucket slot for this socket's lifetime.
  leave(channels, "socket-leave", "room:one", "leave-one")
  join(channels, "socket-leave", "room:three")
  event_frame(channels, "socket-leave", "room:three", "ref-three")
  // The existing topic can still use its bucket after the failed allocation.
  event_frame(channels, "socket-leave", "room:two", "barrier")
  let assert Closed("room:one", socket.Normal) =
    app_test_helper.next_event(events)
  let assert Join("room:three", _, _) = app_test_helper.next_event(events)
  let assert Message("room:two", "client_event", _, _) =
    app_test_helper.next_event(events)
  process.receive(events, 0) |> should.be_error

  let assert Ok(Nil) = beryl.stop(channels)
  Nil
}

fn send_unjoined_events(channels: beryl.Sockets, remaining: Int) -> Nil {
  case remaining <= 0 {
    True -> Nil
    False -> {
      let topic = "room:unjoined-" <> int.to_string(remaining)
      app_test_helper.route(
        channels,
        "socket-131",
        "[null,\"ref-"
          <> int.to_string(remaining)
          <> "\",\""
          <> topic
          <> "\",\"event\",{}]",
      )
      send_unjoined_events(channels, remaining - 1)
    }
  }
}
