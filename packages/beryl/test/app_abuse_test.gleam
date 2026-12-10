//// Abuse controls for app-side dispatch: the join-rate limiter rejects
//// excess joins, the message-rate limiter (runtime, post-decode) sheds
//// flooded messages and protocol frames without ever consuming a token for
//// joins, the per-socket topic cap rejects extra joins, and the
//// channel-rate bucket cap bounds the number of distinct topic buckets a
//// socket may allocate (retained until socket teardown, isolated per socket).
//// These tests drive the runtime directly through `transport.route_decoded`
//// (via the `app_test_helper` wrappers), the same path any transport uses
//// after decoding a frame; frame-rate edge admission is covered separately
//// in `transport_server_rate_test.gleam`.

import app_test_helper
import beryl
import beryl/socket.{Join, Message}
import beryl/transport
import beryl/wire
import beryl/wire/codec
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import test_helper

fn join_ok(
  channels: beryl.Sockets,
  events: process.Subject(socket.Input(Nil)),
  frames: process.Subject(String),
  socket_id: String,
  topic_name: String,
  join_reference: String,
) -> Nil {
  app_test_helper.join_ok(
    channels,
    frames,
    socket_id,
    topic_name,
    join_reference,
    "r-join",
  )
  let assert Ok(Join(_, _, _)) = process.receive(events, 500)
  Nil
}

// ── Join rate ───────────────────────────────────────────────────────────────

pub fn join_rate_limit_rejects_excess_joins_test() -> Nil {
  let events = process.new_subject()
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_join_rate(per_second: 1, burst: 1)
  let channels = app_test_helper.start_observed(config, events)
  let frames = app_test_helper.connect(channels, "s1")

  // Burst of 1: the first join is accepted, the second is rejected before
  // reaching the app with a rate_limited error reply.
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  app_test_helper.recv(frames)
  |> string.contains("\"status\":\"ok\"")
  |> should.be_true
  let assert Ok(Join(_, _, _)) = process.receive(events, 500)

  app_test_helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  let reply = app_test_helper.recv(frames)
  reply |> string.contains("\"status\":\"error\"") |> should.be_true
  reply |> string.contains("rate_limited") |> should.be_true
  process.receive(events, 100) |> should.be_error
}

// ── Message / protocol flood ─────────────────────────────────────────────────

pub fn message_rate_limit_sheds_flood_test() -> Nil {
  let events = process.new_subject()
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_message_rate(per_second: 1, burst: 1)
  let channels = app_test_helper.start_observed(config, events)
  let frames = app_test_helper.connect(channels, "s1")
  join_ok(channels, events, frames, "s1", "room:a", "jr-1")

  // Burst of 1: the first message is delivered, the second is shed by the
  // runtime's message-rate limiter (post-decode).
  app_test_helper.push(channels, "s1", "room:a", "message", "r-2")
  app_test_helper.push(channels, "s1", "room:a", "message", "r-3")
  let assert Ok(Message("room:a", "message", _, _)) =
    process.receive(events, 500)
  process.receive(events, 100) |> should.be_error
}

pub fn heartbeat_flood_is_message_rate_limited_test() -> Nil {
  let events = process.new_subject()
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_message_rate(per_second: 1, burst: 1)
  let channels = app_test_helper.start_observed(config, events)
  let frames = app_test_helper.connect(channels, "s1")

  // The message limiter also guards protocol frames: only one heartbeat in
  // the burst gets a reply.
  app_test_helper.route(
    channels,
    "s1",
    "[null,\"hb-1\",\"phoenix\",\"heartbeat\",{}]",
  )
  app_test_helper.route(
    channels,
    "s1",
    "[null,\"hb-2\",\"phoenix\",\"heartbeat\",{}]",
  )
  let reply = app_test_helper.recv(frames)
  reply |> string.contains("hb-1") |> should.be_true
  app_test_helper.recv_none(frames)
}

pub fn joins_do_not_consume_message_rate_token_test() -> Nil {
  // Regression: joins never touch the message-rate bucket. A message-rate
  // burst of exactly 1 stays fully available after two joins, so it still
  // gates on the first post-join message rather than being pre-spent.
  let events = process.new_subject()
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_message_rate(per_second: 1, burst: 1)
  let channels = app_test_helper.start_observed(config, events)
  let frames = app_test_helper.connect(channels, "s1")
  join_ok(channels, events, frames, "s1", "room:a", "jr-1")
  join_ok(channels, events, frames, "s1", "room:b", "jr-2")

  // The single message token is still available: the first message lands.
  app_test_helper.push(channels, "s1", "room:a", "message", "r-1")
  let assert Ok(Message("room:a", "message", _, _)) =
    process.receive(events, 500)

  // The second message spends the token the joins never touched.
  app_test_helper.push(channels, "s1", "room:b", "message", "r-2")
  process.receive(events, 100) |> should.be_error
}

pub fn invalid_decoded_event_consumes_message_rate_token_test() -> Nil {
  // Regression: a decoded event with a semantically invalid topic/event
  // still consumes a message-rate token, even though it never reaches the
  // app. With a burst of 1, the invalid envelope spends the only token, so
  // a following valid message is shed too.
  let events = process.new_subject()
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_message_rate(per_second: 1, burst: 1)
  let channels = app_test_helper.start_observed(config, events)
  let frames = app_test_helper.connect(channels, "s1")
  join_ok(channels, events, frames, "s1", "room:a", "jr-1")

  // A control-character topic on a Message frame is decoded successfully
  // but rejected as an invalid topic before dispatch.
  app_test_helper.route(
    channels,
    "s1",
    "[null,\"r-bad\",\"room:\\nbad\",\"client_event\",{}]",
  )
  // The valid follow-up message finds the bucket already spent.
  app_test_helper.push(channels, "s1", "room:a", "message", "r-good")
  process.receive(events, 200) |> should.be_error
}

pub fn direct_route_decoded_enforces_message_rate_test() -> Nil {
  // `beryl/transport.route_decoded` is the direct SPI entry a custom
  // transport calls after decoding a frame itself; it goes through the
  // same runtime message-rate enforcement as the `app_test_helper.route`
  // wrapper used elsewhere in this file (which forwards to it).
  let events = process.new_subject()
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_message_rate(per_second: 1, burst: 1)
  let channels = app_test_helper.start_observed(config, events)
  let frames = app_test_helper.connect(channels, "s1")
  join_ok(channels, events, frames, "s1", "room:a", "jr-1")

  let assert Ok(first) =
    codec.decode_text(transport.active_codec(channels))(
      "[null,\"r-1\",\"room:a\",\"message\",{}]",
    )
  let assert Ok(_) = transport.route_decoded(channels, "s1", first)
  let assert Ok(Message("room:a", "message", _, _)) =
    process.receive(events, 500)

  let assert Ok(second) =
    codec.decode_text(transport.active_codec(channels))(
      "[null,\"r-2\",\"room:a\",\"message\",{}]",
    )
  let assert Ok(_) = transport.route_decoded(channels, "s1", second)
  process.receive(events, 100) |> should.be_error
}

// ── Per-socket topic cap ─────────────────────────────────────────────────────

pub fn topic_cap_rejects_excess_join_test() -> Nil {
  let events = process.new_subject()
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_max_joined_topics_per_socket(1)
  let channels = app_test_helper.start_observed(config, events)
  let frames = app_test_helper.connect(channels, "s1")
  join_ok(channels, events, frames, "s1", "room:a", "jr-1")

  // The second distinct topic exceeds the cap and is rejected.
  app_test_helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  let reply = app_test_helper.recv(frames)
  reply |> string.contains("\"status\":\"error\"") |> should.be_true
  reply |> string.contains("too_many_topics") |> should.be_true
  process.receive(events, 100) |> should.be_error
}

// ── Channel-rate bucket cap ──────────────────────────────────────────────────

fn capped_config() -> beryl.Config {
  beryl.config(wire.phoenix_codec())
  |> beryl.with_channel_rate(per_second: 100, burst: 100)
  |> beryl.with_channel_rate_max_keys_per_socket(2)
}

pub fn channel_bucket_cap_bounds_distinct_topics_test() -> Nil {
  let events = process.new_subject()
  let channels = app_test_helper.start_observed(capped_config(), events)
  let frames = app_test_helper.connect(channels, "s1")
  join_ok(channels, events, frames, "s1", "room:a", "jr-a")
  join_ok(channels, events, frames, "s1", "room:b", "jr-b")
  join_ok(channels, events, frames, "s1", "room:c", "jr-c")

  // A message on each of the first two topics allocates a bucket; the third
  // distinct topic exceeds the bucket cap and its message is dropped.
  app_test_helper.push(channels, "s1", "room:a", "m", "r-a")
  let assert Ok(Message("room:a", _, _, _)) = process.receive(events, 500)
  app_test_helper.push(channels, "s1", "room:b", "m", "r-b")
  let assert Ok(Message("room:b", _, _, _)) = process.receive(events, 500)
  app_test_helper.push(channels, "s1", "room:c", "m", "r-c")
  process.receive(events, 200) |> should.be_error
}

pub fn channel_bucket_cap_retains_left_topics_and_reuses_existing_buckets_test() -> Nil {
  let mailbox_before = test_helper.mailbox_length(process.self())
  let events = process.new_subject()
  let channels = app_test_helper.start_observed(capped_config(), events)
  let frames = app_test_helper.connect(channels, "s1")
  join_ok(channels, events, frames, "s1", "room:a", "jr-a")
  join_ok(channels, events, frames, "s1", "room:b", "jr-b")
  join_ok(channels, events, frames, "s1", "room:c", "jr-c")
  app_test_helper.push(channels, "s1", "room:a", "m", "r-a")
  let assert Ok(Message("room:a", _, _, _)) = process.receive(events, 500)
  app_test_helper.push(channels, "s1", "room:b", "m", "r-b")
  let assert Ok(Message("room:b", _, _, _)) = process.receive(events, 500)

  // Leaving room:a retains its bucket, so room:c still cannot allocate one.
  app_test_helper.route(
    channels,
    "s1",
    "[\"jr-a\",\"r-leave\",\"room:a\",\"phx_leave\",{}]",
  )
  let _leave_reply = app_test_helper.recv(frames)
  let assert Ok(socket.Closed("room:a", _)) = process.receive(events, 500)
  let _close_frame = app_test_helper.recv(frames)

  app_test_helper.push(channels, "s1", "room:c", "m", "r-c")
  app_test_helper.push(
    channels,
    "s1",
    "room:b",
    "existing_bucket",
    "r-existing",
  )
  let assert Ok(Message("room:b", "existing_bucket", _, _)) =
    process.receive(events, 500)

  // Rejoining reuses room:a's bucket without freeing a slot for room:c.
  join_ok(channels, events, frames, "s1", "room:a", "jr-a2")
  app_test_helper.push(channels, "s1", "room:c", "m", "r-c2")
  app_test_helper.push(channels, "s1", "room:a", "reused_bucket", "r-reused")
  let assert Ok(Message("room:a", "reused_bucket", _, _)) =
    process.receive(events, 500)
  process.receive(events, 0) |> should.be_error
  beryl.stop(channels) |> should.equal(Ok(Nil))
  list.repeat(Nil, 3)
  |> list.map(fn(_) {
    let assert Ok(socket.Closed(topic, socket.Shutdown)) =
      process.receive(events, 500)
    topic
  })
  |> list.sort(string.compare)
  |> should.equal(["room:a", "room:b", "room:c"])
  list.repeat(Nil, 3)
  |> list.map(fn(_) { app_test_helper.recv(frames) })
  |> list.sort(string.compare)
  |> should.equal([
    "[\"jr-a2\",\"jr-a2\",\"room:a\",\"phx_close\",{}]",
    "[\"jr-b\",\"jr-b\",\"room:b\",\"phx_close\",{}]",
    "[\"jr-c\",\"jr-c\",\"room:c\",\"phx_close\",{}]",
  ])
  test_helper.mailbox_length(process.self()) |> should.equal(mailbox_before)
}

pub fn channel_bucket_cap_is_isolated_per_socket_test() -> Nil {
  let events = process.new_subject()
  let channels = app_test_helper.start_observed(capped_config(), events)
  let frames1 = app_test_helper.connect(channels, "s1")
  let frames2 = app_test_helper.connect(channels, "s2")
  join_ok(channels, events, frames1, "s1", "room:a", "jr-a")
  join_ok(channels, events, frames1, "s1", "room:b", "jr-b")
  join_ok(channels, events, frames2, "s2", "room:x", "jr-x")
  join_ok(channels, events, frames2, "s2", "room:y", "jr-y")

  // s1 fills its cap; s2's independent cap is unaffected.
  app_test_helper.push(channels, "s1", "room:a", "m", "r-a")
  let assert Ok(Message("room:a", _, _, _)) = process.receive(events, 500)
  app_test_helper.push(channels, "s1", "room:b", "m", "r-b")
  let assert Ok(Message("room:b", _, _, _)) = process.receive(events, 500)
  app_test_helper.push(channels, "s2", "room:x", "m", "r-x")
  let assert Ok(Message("room:x", _, _, _)) = process.receive(events, 500)
  app_test_helper.push(channels, "s2", "room:y", "m", "r-y")
  let assert Ok(Message("room:y", _, _, _)) = process.receive(events, 500)
  Nil
}

pub fn unjoined_events_do_not_consume_channel_bucket_cap_test() -> Nil {
  // Regression: messages on never-joined topics must not allocate a rate-limit
  // bucket slot, so a socket that is flooded before joining a legitimate topic
  // still has its full cap available.
  let events = process.new_subject()
  let channels =
    app_test_helper.start_observed(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_channel_rate(per_second: 100, burst: 100)
        |> beryl.with_channel_rate_max_keys_per_socket(1),
      events,
    )
  let frames = app_test_helper.connect(channels, "s-sec")

  // Flood 50 messages on never-joined topics; none should create a bucket.
  flood_unjoined(channels, "s-sec", 50)
  process.sleep(50)

  // The single cap slot is still available for a legitimately joined topic.
  join_ok(channels, events, frames, "s-sec", "room:real", "jr-real")
  app_test_helper.push(channels, "s-sec", "room:real", "client_event", "r-real")
  let assert Ok(Message("room:real", _, _, _)) = process.receive(events, 500)
  Nil
}

fn flood_unjoined(channels: beryl.Sockets, socket_id: String, n: Int) -> Nil {
  case n <= 0 {
    True -> Nil
    False -> {
      // Use null ref so the runtime does not enqueue an error reply frame;
      // the flood should only probe whether bucket slots are consumed.
      app_test_helper.route(
        channels,
        socket_id,
        "[null,null,\"room:unjoined-"
          <> int.to_string(n)
          <> "\",\"client_event\",{}]",
      )
      flood_unjoined(channels, socket_id, n - 1)
    }
  }
}
