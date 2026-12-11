//// Presence effects: `PresenceTrack`/`PresenceUntrack` update the actor
//// and broadcast `presence_diff`s; `PushPresence`/`BroadcastPresence`
//// encode their snapshot at apply time (after earlier presence effects in
//// the same list); leftover tracked keys are auto-untracked when their
//// topic closes.

import app_test_helper
import beryl
import beryl/presence
import beryl/socket.{
  AcceptJoin, BroadcastPresence, Join, Message, Next, PresenceTrack,
  PresenceUntrack, PushPresence,
}
import beryl/wire
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import test_helper
import unitest

pub fn main() -> Nil {
  unitest.main()
}

/// Encode presence entries as `{session_id: meta}` — the examples'
/// `presence_list` format.
fn encode_users(entries: List(presence.PresenceEntry)) -> json.Json {
  json.object(
    list.map(entries, fn(entry) { #(entry.session_id, entry.metadata) }),
  )
}

/// Joins track the socket under "user:1" and broadcast an apply-time
/// snapshot; "untrack" untracks and re-broadcasts; "who" pushes a snapshot
/// to the requesting socket only.
fn start_system(presence_handle: presence.Presence) -> beryl.Sockets {
  start_system_with_metadata(
    presence_handle,
    json.object([#("status", json.string("online"))]),
  )
}

fn start_system_with_metadata(
  presence_handle: presence.Presence,
  metadata: json.Json,
) -> beryl.Sockets {
  let assert Ok(channels) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_presence_handle(presence_handle),
      init: fn(_info) { #(Nil, []) },
      update: fn(model, event) {
        case event {
          Join(topic, _payload, ref) ->
            Next(model, [
              AcceptJoin(ref, None),
              PresenceTrack(topic, "user:1", metadata),
              BroadcastPresence(topic, "presence_list", encode_users),
            ])
          Message(topic, "untrack", _payload, _ref) ->
            Next(model, [
              PresenceUntrack(topic, "user:1"),
              BroadcastPresence(topic, "presence_list", encode_users),
            ])
          Message(topic, "who", _payload, _ref) ->
            Next(model, [PushPresence(topic, "who_list", encode_users)])
          Message(..)
          | socket.Binary(..)
          | socket.Closed(..)
          | socket.Info(..) -> Next(model, [])
        }
      },
    )
  channels
}

pub fn deep_presence_metadata_keeps_sessions_distinct_and_rejects_overflow_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let assert Ok(tracker) =
    presence.start(presence.default_config("deep-runtime-metadata"))
  let nested =
    list.fold(list.repeat(Nil, 64), json.string("leaf"), fn(value, _) {
      json.object([#("nested", value)])
    })
  let metadata =
    json.object([
      #("phx_ref", json.string("client-ref")),
      #("value", nested),
    ])
  let channels = start_system_with_metadata(tracker, metadata)
  let first = app_test_helper.connect(channels, "s1")
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _reply = app_test_helper.recv(first)
  let first_join = app_test_helper.recv(first)
  let _snapshot = app_test_helper.recv(first)
  let second = app_test_helper.connect(channels, "s2")
  app_test_helper.join(channels, "s2", "room:a", "jr-2", "r-2")
  let _reply = app_test_helper.recv(second)
  let _diff = app_test_helper.recv(second)
  let _snapshot = app_test_helper.recv(second)
  let second_join = app_test_helper.recv(first)
  let _snapshot = app_test_helper.recv(first)
  let first_refs = diff_refs(first_join, "joins")
  let second_refs = diff_refs(second_join, "joins")
  let assert [first_ref] = first_refs
  let assert [second_ref] = second_refs
  { first_ref != second_ref } |> should.be_true
  first_ref |> should.not_equal("client-ref")
  second_ref |> should.not_equal("client-ref")

  let invalid =
    start_system_with_metadata(
      tracker,
      json.object([
        #("phx_ref", json.string("client-ref")),
        #("value", json.object([#("nested", nested)])),
      ]),
    )
  let rejected = app_test_helper.connect(invalid, "rejected")
  app_test_helper.join(invalid, "rejected", "room:a", "jr-bad", "r-bad")
  let _reply = app_test_helper.recv(rejected)
  let snapshot = app_test_helper.recv(rejected)
  snapshot |> string.contains("presence_list") |> should.be_true
  presence_entries(tracker, "room:a") |> list.length |> should.equal(2)
  app_test_helper.recv_none(first)
  app_test_helper.recv_none(second)
  app_test_helper.recv_none(rejected)

  app_test_helper.route(
    channels,
    "s1",
    "[\"jr-1\",\"r-leave\",\"room:a\",\"phx_leave\",{}]",
  )
  let leave = app_test_helper.recv(second)
  diff_refs(leave, "leaves") |> should.equal(first_refs)
  diff_refs(leave, "joins") |> should.equal([])
  let assert [remaining] = presence_entries(tracker, "room:a")
  json.parse(
    json.to_string(remaining.metadata),
    decode.field("phx_ref", decode.string, decode.success),
  )
  |> should.equal(Ok(second_ref))
  beryl.stop(invalid) |> should.equal(Ok(Nil))
  beryl.stop(channels) |> should.equal(Ok(Nil))
  test_helper.wait_until(
    fn() { presence_entries(tracker, "room:a") == [] },
    1000,
    5,
  )
  test_helper.kill_presence(tracker)
}

fn diff_refs(frame: String, side: String) -> List(String) {
  let assert Ok(refs) =
    json.parse(frame, {
      use refs <- decode.field(4, {
        use refs <- decode.field(side, {
          use refs <- decode.optional_field(
            "user:1",
            [],
            decode.field(
              "metas",
              decode.list(decode.field("phx_ref", decode.string, decode.success)),
              decode.success,
            ),
          )
          decode.success(refs)
        })
        decode.success(refs)
      })
      decode.success(refs)
    })
  refs
}

pub fn presence_track_updates_actor_and_broadcasts_diff_test() -> Nil {
  let assert Ok(presence_handle) =
    presence.start(presence.default_config("node1"))
  let channels = start_system(presence_handle)
  let frames = app_test_helper.connect(channels, "s1")
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")

  // Join ack first, then the presence_diff broadcast (self is subscribed
  // by then, so it sees its own join diff).
  let reply = app_test_helper.recv(frames)
  reply |> string.contains("phx_reply") |> should.be_true
  let diff = app_test_helper.recv(frames)
  diff |> string.contains("presence_diff") |> should.be_true
  diff |> string.contains("user:1") |> should.be_true
  diff |> string.contains("online") |> should.be_true

  // The presence actor has the entry.
  test_helper.wait_until(
    fn() { list.length(presence_entries(presence_handle, "room:a")) == 1 },
    2000,
    20,
  )
  let assert [entry] = presence_entries(presence_handle, "room:a")
  entry.key |> should.equal("user:1")
}

pub fn broadcast_presence_snapshot_sees_same_list_track_test() -> Nil {
  let assert Ok(presence_handle) =
    presence.start(presence.default_config("node1"))
  let channels = start_system(presence_handle)
  let frames = app_test_helper.connect(channels, "s1")
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")

  let _reply = app_test_helper.recv(frames)
  let _diff = app_test_helper.recv(frames)
  // The snapshot was encoded AFTER the PresenceTrack earlier in the same
  // effects list, so it already contains the joining user — the exact
  // staleness a payload built inside `update` would have.
  let snapshot = app_test_helper.recv(frames)
  snapshot |> string.contains("presence_list") |> should.be_true
  snapshot |> string.contains("s1") |> should.be_true
  snapshot |> string.contains("online") |> should.be_true
}

pub fn presence_untrack_broadcasts_leave_and_empty_snapshot_test() -> Nil {
  let assert Ok(presence_handle) =
    presence.start(presence.default_config("node1"))
  let channels = start_system(presence_handle)
  let frames = app_test_helper.connect(channels, "s1")
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _reply = app_test_helper.recv(frames)
  let _join_diff = app_test_helper.recv(frames)
  let _join_snapshot = app_test_helper.recv(frames)

  let assert [entry] = presence_entries(presence_handle, "room:a")
  let assert Ok(runtime_ref) =
    json.parse(
      json.to_string(entry.metadata),
      decode.field("phx_ref", decode.string, decode.success),
    )
  presence.untrack(presence_handle, runtime_ref) |> should.equal(Ok(Nil))
  presence_entries(presence_handle, "room:a") |> should.equal([entry])

  app_test_helper.push(channels, "s1", "room:a", "untrack", "r-2")

  let leave_diff = app_test_helper.recv(frames)
  leave_diff |> string.contains("presence_diff") |> should.be_true
  leave_diff |> string.contains("leaves") |> should.be_true
  leave_diff |> string.contains("user:1") |> should.be_true

  // The snapshot after the untrack no longer contains the socket.
  let snapshot = app_test_helper.recv(frames)
  snapshot |> string.contains("presence_list") |> should.be_true
  snapshot |> string.contains("s1\":") |> should.be_false

  test_helper.wait_until(
    fn() { presence_entries(presence_handle, "room:a") == [] },
    2000,
    20,
  )
}

pub fn push_presence_goes_only_to_requester_test() -> Nil {
  let assert Ok(presence_handle) =
    presence.start(presence.default_config("node1"))
  let channels = start_system(presence_handle)
  let frames1 = app_test_helper.connect(channels, "s1")
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _reply1 = app_test_helper.recv(frames1)
  let _diff1 = app_test_helper.recv(frames1)
  let _snapshot1 = app_test_helper.recv(frames1)
  let frames2 = app_test_helper.connect(channels, "s2")
  app_test_helper.join(channels, "s2", "room:a", "jr-2", "r-2")
  let _reply2 = app_test_helper.recv(frames2)
  // s1 sees s2's join diff + snapshot; drain them.
  let _diff_s2 = app_test_helper.recv(frames1)
  let _snapshot_s2 = app_test_helper.recv(frames1)
  let _diff2 = app_test_helper.recv(frames2)
  let _snapshot2 = app_test_helper.recv(frames2)

  app_test_helper.push(channels, "s1", "room:a", "who", "r-3")

  // Only the requesting socket receives the pushed snapshot.
  let who = app_test_helper.recv(frames1)
  who |> string.contains("who_list") |> should.be_true
  app_test_helper.recv_none(frames2)
}

pub fn leftover_presence_is_untracked_when_topic_closes_test() -> Nil {
  let assert Ok(presence_handle) =
    presence.start(presence.default_config("node1"))
  let channels = start_system(presence_handle)

  // A second socket stays in the room to observe the leave diff.
  let frames_watcher = app_test_helper.connect(channels, "watcher")
  app_test_helper.join(channels, "watcher", "room:a", "jr-w", "r-w")
  let _watcher_reply = app_test_helper.recv(frames_watcher)
  let _watcher_diff = app_test_helper.recv(frames_watcher)
  let _watcher_snapshot = app_test_helper.recv(frames_watcher)

  let frames = app_test_helper.connect(channels, "s1")
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _reply = app_test_helper.recv(frames)
  // Watcher sees s1's join diff + snapshot.
  let _s1_join_diff = app_test_helper.recv(frames_watcher)
  let _s1_join_snapshot = app_test_helper.recv(frames_watcher)

  test_helper.wait_until(
    fn() { list.length(presence_entries(presence_handle, "room:a")) == 2 },
    2000,
    20,
  )

  // s1 leaves without untracking: the runtime auto-untracks and the
  // watcher sees the leave diff.
  app_test_helper.route(
    channels,
    "s1",
    "[\"jr-1\",\"r-2\",\"room:a\",\"phx_leave\",{}]",
  )

  let leave_diff = app_test_helper.recv(frames_watcher)
  leave_diff |> string.contains("presence_diff") |> should.be_true
  leave_diff |> string.contains("leaves") |> should.be_true

  test_helper.wait_until(
    fn() { list.length(presence_entries(presence_handle, "room:a")) == 1 },
    2000,
    20,
  )
}

pub fn presence_effects_without_handle_are_dropped_test() -> Nil {
  // No with_presence_handle: track and snapshot effects are dropped with
  // warnings and the join still succeeds.
  let assert Ok(channels) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: fn(_info) { #(Nil, []) },
      update: fn(model: Nil, event: socket.Input(Nil)) {
        case event {
          Join(topic, _payload, ref) ->
            Next(model, [
              AcceptJoin(ref, Some(json.object([]))),
              PresenceTrack(topic, "user:1", json.object([])),
              BroadcastPresence(topic, "presence_list", encode_users),
            ])
          socket.Message(..)
          | socket.Binary(..)
          | socket.Closed(..)
          | socket.Info(..) -> Next(model, [])
        }
      },
    )
  let frames = app_test_helper.connect(channels, "s1")
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let reply = app_test_helper.recv(frames)
  reply |> string.contains("\"status\":\"ok\"") |> should.be_true
  app_test_helper.recv_none(frames)
}

fn presence_entries(
  tracker: presence.Presence,
  topic: String,
) -> List(presence.PresenceEntry) {
  let assert Ok(entries) = presence.list(tracker, topic)
  entries
}
