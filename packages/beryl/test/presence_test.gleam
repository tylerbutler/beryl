import beryl/overload
import beryl/presence
import beryl/wire
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/static_supervisor
import gleam/result
import gleam/string
import gleeunit/should
import test_helper
import unitest

type ReadTableWriteError {
  ReadTableUnavailable
}

@external(erlang, "beryl_presence_read_test_ffi", "delete_absent_topic")
fn delete_absent_topic() -> Result(Nil, ReadTableWriteError)

@external(erlang, "beryl_presence_read_test_ffi", "delete_gone_table")
fn delete_gone_table() -> Result(Nil, ReadTableWriteError)

@external(erlang, "beryl_presence_read_test_ffi", "delete_unowned_table")
fn delete_unowned_table() -> Result(Nil, ReadTableWriteError)

@external(erlang, "beryl_presence_read_test_ffi", "put_topic")
fn put_topic(
  entries: List(presence.PresenceEntry),
) -> Result(Nil, ReadTableWriteError)

@external(erlang, "beryl_presence_read_test_ffi", "put_gone_table")
fn put_gone_table(
  entries: List(presence.PresenceEntry),
) -> Result(Nil, ReadTableWriteError)

@external(erlang, "beryl_presence_read_test_ffi", "put_unowned_table")
fn put_unowned_table(
  entries: List(presence.PresenceEntry),
) -> Result(Nil, ReadTableWriteError)

pub fn main() -> Nil {
  unitest.main()
}

fn test_config(replica: String) -> presence.Config {
  presence.default_config(replica)
}

@external(erlang, "beryl_presence_metadata_ffi", "normalize")
fn normalize_metadata(
  encoded: String,
  reference: String,
) -> Result(Option(json.Json), Nil)

// Keep the previous typed conversion as an exact canonical-output oracle.
fn canonical_metadata(encoded: String, reference: String) -> json.Json {
  let assert Ok(fields) =
    json.parse(encoded, decode.dict(decode.string, decode.dynamic))
  let assert Ok(converted) =
    fields
    |> dict.delete("phx_ref")
    |> dict.to_list
    |> list.try_map(fn(field) {
      wire.dynamic_to_json(field.1)
      |> result.map(fn(value) { #(field.0, value) })
    })
  converted
  |> list.append([#("phx_ref", json.string(reference))])
  |> json.object
}

pub fn metadata_normalization_matches_typed_conversion_test() -> Nil {
  let reference = "server-\"ref\\\nλ"
  let large_object =
    int.range(0, 40, [], fn(fields, index) {
      [#(string.repeat("k", index), json.int(index)), ..fields]
    })
    |> json.object
    |> json.to_string
  list.each(
    [
      "{}",
      "{\"phx_ref\":\"old\",\"integer\":1,\"float\":1.0,\"exponent\":1e2,\"negative_zero\":-0.0,\"large\":123456789012345678901234567890}",
      "{\"text\":\"\\u03bb\\n\\\"\\\\\",\"empty_object\":{},\"empty_array\":[],\"values\":[true,false,null,0,0.0]}",
      "{\"duplicate\":0,\"duplicate\":1.0,\"nested\":{\"key\":false,\"key\":null},\"phx_ref\":1,\"phx_ref\":[]}",
      large_object,
    ],
    fn(encoded) {
      let assert Ok(Some(normalized)) = normalize_metadata(encoded, reference)
      json.to_string(normalized)
      |> should.equal(json.to_string(canonical_metadata(encoded, reference)))
    },
  )
}

pub fn metadata_normalization_checks_json_before_non_object_fallback_test() -> Nil {
  list.each(["", "{", "[", "null trailing", "{\"phx_ref\":}"], fn(encoded) {
    normalize_metadata(encoded, "server") |> should.equal(Error(Nil))
  })
  list.each(
    [" null ", "true", "123", "1.0", "\"\\u03bb\"", "[1,{\"a\":2}]"],
    fn(encoded) {
      normalize_metadata(encoded, "server") |> should.equal(Ok(None))
    },
  )
}

pub fn metadata_normalization_enforces_per_field_container_budget_test() -> Nil {
  list.each(["[", "{\"nested\":"], fn(open) {
    let close = case open {
      "[" -> "]"
      _ -> "}"
    }
    let boundary = string.repeat(open, 64) <> "null" <> string.repeat(close, 64)
    let too_deep = open <> boundary <> close
    // OTP's first duplicate wins, and phx_ref is removed before validation.
    let encoded =
      "{\"value\":"
      <> boundary
      <> ",\"value\":"
      <> too_deep
      <> ",\"phx_ref\":"
      <> too_deep
      <> "}"
    let assert Ok(Some(normalized)) = normalize_metadata(encoded, "server")
    json.to_string(normalized)
    |> should.equal(json.to_string(canonical_metadata(encoded, "server")))
    normalize_metadata("{\"value\":" <> too_deep <> "}", "server")
    |> should.equal(Error(Nil))
  })
}

pub fn non_object_metadata_retains_original_json_value_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let assert Ok(tracker) = presence.start(test_config("original-metadata"))
  let deep_array =
    list.fold(list.repeat(Nil, 65), json.null(), fn(value, _) {
      json.preprocessed_array([value])
    })
  list.each(
    [
      json.null(),
      json.bool(True),
      json.int(1),
      json.float(1.0),
      json.string("λ\n"),
      json.preprocessed_array([json.object([#("x", json.int(1))])]),
      deep_array,
    ],
    fn(metadata) {
      let assert Ok(reference) =
        presence.track(tracker, "room:original", "user", "session", metadata)
      let assert Ok([entry]) = presence.list(tracker, "room:original")
      entry.metadata |> should.equal(metadata)
      presence.untrack(tracker, reference) |> should.equal(Ok(Nil))
    },
  )
  test_helper.kill_presence(tracker)
}

pub fn topic_projection_preserves_duplicate_metas_and_batch_order_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let diffs = process.new_subject()
  let assert Ok(tracker) =
    presence.start(
      test_config("topic-projection")
      |> presence.with_on_diff(fn(diff) { process.send(diffs, diff) }),
    )
  let assert Ok(first) =
    presence.track(tracker, "room:hot", "same", "session", json.null())
  let assert Ok(second) =
    presence.track(tracker, "room:hot", "same", "session", json.null())
  let assert Ok(third) =
    presence.track(tracker, "room:hot", "third", "session", json.null())
  let assert Ok(unrelated) =
    presence.track(tracker, "room:other", "other", "session", json.null())
  list.each(list.repeat(Nil, 4), fn(_) {
    let assert Ok(_) = process.receive(diffs, 1000)
    Nil
  })
  presence.count(tracker, "room:hot") |> should.equal(Ok(3))
  let assert Ok(entries) = presence.list(tracker, "room:hot")
  entries
  |> list.filter(fn(entry) { entry.key == "same" })
  |> list.length
  |> should.equal(2)
  let reply = process.new_subject()
  presence.untrack_async(
    tracker,
    [third, first, third, "absent"],
    "ordered",
    1,
    reply,
  )
  |> should.equal(Ok(Nil))
  process.receive(reply, 1000)
  |> should.equal(Ok(presence.MutationAck("ordered", 1, presence.Untracked)))
  let assert Ok(removed) = process.receive(diffs, 1000)
  presence.diff_leaves(removed, "room:hot")
  |> list.map(fn(entry) { entry.key })
  |> should.equal(["third", "same"])
  presence.count(tracker, "room:hot") |> should.equal(Ok(1))
  let assert Ok([remaining]) = presence.list(tracker, "room:hot")
  remaining.key |> should.equal("same")
  presence.count(tracker, "room:other") |> should.equal(Ok(1))
  presence.untrack_all(tracker, "session") |> should.equal(Ok(Nil))
  let assert Ok(_) = process.receive(diffs, 1000)
  list.each([first, second, third, unrelated], fn(reference) {
    presence.untrack(tracker, reference) |> should.equal(Ok(Nil))
  })
  presence.list(tracker, "room:hot") |> should.equal(Ok([]))
  presence.list(tracker, "room:other") |> should.equal(Ok([]))
  process.receive(diffs, 0) |> should.equal(Error(Nil))
  test_helper.kill_presence(tracker)
}

pub fn deep_metadata_rejection_does_not_publish_or_replace_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let diffs = process.new_subject()
  let assert Ok(tracker) =
    presence.start(
      test_config("metadata-depth")
      |> presence.with_on_diff(fn(diff) { process.send(diffs, diff) }),
    )
  let nested =
    list.fold(list.repeat(Nil, 65), json.string("leaf"), fn(value, _) {
      json.object([#("nested", value)])
    })
  let metadata =
    json.object([
      #("phx_ref", nested),
      #("value", nested),
    ])
  // Every field is convertible at depth 64, but not at depth 65.
  let boundary =
    list.fold(list.repeat(Nil, 64), json.string("leaf"), fn(value, _) {
      json.object([#("nested", value)])
    })
  let assert Ok(reference) =
    presence.track(
      tracker,
      "room:lobby",
      "user",
      "session",
      json.object([
        #("phx_ref", json.string("client-ref")),
        #("value", boundary),
      ]),
    )
  let assert Ok(_) = process.receive(diffs, 1000)
  let before = presence.list(tracker, "room:lobby")
  let assert Ok([entry]) = before
  json.parse(
    json.to_string(entry.metadata),
    decode.field("phx_ref", decode.string, decode.success),
  )
  |> should.equal(Ok(reference))
  presence.track(tracker, "room:lobby", "user", "other-session", metadata)
  |> should.equal(Error(presence.TrackInvalidMetadata))
  presence.update(tracker, reference, metadata)
  |> should.equal(Error(presence.UpdateInvalidMetadata))
  presence.list(tracker, "room:lobby") |> should.equal(before)
  process.receive(diffs, 0) |> should.equal(Error(Nil))
  presence.untrack(tracker, reference) |> should.equal(Ok(Nil))
  let assert Ok(_) = process.receive(diffs, 1000)
  test_helper.kill_presence(tracker)
}

pub fn track_replies_when_the_local_clock_is_missing_test() -> Nil {
  let diffs = process.new_subject()
  let assert Ok(tracker) =
    presence.start(
      test_config("missing-clock")
      |> presence.with_local_clock_lookup(fn(_, _) { Error(Nil) })
      |> presence.with_on_diff(fn(diff) { process.send(diffs, diff) }),
    )
  presence.track(tracker, "room:lobby", "user", "session", json.null())
  |> should.equal(Error(presence.TrackInvalidCrdtState))
  presence.list(tracker, "room:lobby") |> should.equal(Ok([]))
  process.receive(diffs, 0) |> should.equal(Error(Nil))
  test_helper.kill_presence(tracker)
}

pub fn update_rejection_preserves_the_old_ref_and_entry_test() -> Nil {
  let diffs = process.new_subject()
  let assert Ok(tracker) =
    presence.start(
      test_config("missing-clock")
      |> presence.with_local_clock_lookup(first_clock_only)
      |> presence.with_on_diff(fn(diff) { process.send(diffs, diff) }),
    )
  let assert Ok(ref) =
    presence.track(tracker, "room:lobby", "user", "session", json.null())
  let assert Ok(_) = process.receive(diffs, 1000)
  let before = presence.list(tracker, "room:lobby")
  presence.update(tracker, ref, json.string("replacement"))
  |> should.equal(Error(presence.UpdateInvalidCrdtState))
  presence.list(tracker, "room:lobby") |> should.equal(before)
  process.receive(diffs, 0) |> should.equal(Error(Nil))
  presence.untrack(tracker, ref) |> should.equal(Ok(Nil))
  presence.list(tracker, "room:lobby") |> should.equal(Ok([]))
  let assert Ok(_) = process.receive(diffs, 1000)
  test_helper.kill_presence(tracker)
}

fn first_clock_only(
  clocks: dict.Dict(String, Int),
  replica: String,
) -> Result(Int, Nil) {
  case dict.get(clocks, replica) {
    Ok(1) -> Ok(1)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

pub fn async_clock_failure_acknowledges_once_and_preserves_owner_monitors_test() -> Nil {
  let assert Ok(tracker) =
    presence.start(
      test_config("missing-clock")
      |> presence.with_local_clock_lookup(first_clock_only),
    )
  let owner = idle_owner()
  let unused_owner = idle_owner()
  let reply = process.new_subject()
  presence.track_async(
    tracker,
    "room:lobby",
    "user",
    "session",
    json.null(),
    None,
    owner,
    "first",
    1,
    reply,
  )
  |> should.equal(Ok(Nil))
  let assert Ok(presence.MutationAck(
    tag: "first",
    operation_id: 1,
    outcome: presence.Tracked(ref, _),
  )) = process.receive(reply, 1000)
  test_helper.wait_until(
    fn() { test_helper.monitored_by_count(owner) == 1 },
    1000,
    5,
  )
  let before = presence.list(tracker, "room:lobby")
  list.each([#(owner, 2), #(unused_owner, 3)], fn(attempt) {
    presence.track_async(
      tracker,
      "room:lobby",
      "user",
      "session",
      json.string("replacement"),
      Some(ref),
      attempt.0,
      "failed",
      attempt.1,
      reply,
    )
    |> should.equal(Ok(Nil))
    process.receive(reply, 1000)
    |> should.equal(
      Ok(presence.MutationAck(
        "failed",
        attempt.1,
        presence.TrackFailed(Some(ref)),
      )),
    )
    presence.list(tracker, "room:lobby") |> should.equal(before)
    process.receive(reply, 0) |> should.equal(Error(Nil))
  })
  test_helper.monitored_by_count(owner) |> should.equal(1)
  test_helper.wait_until(
    fn() { test_helper.monitored_by_count(unused_owner) == 1 },
    1000,
    5,
  )
  process.kill(unused_owner)
  process.kill(owner)
  test_helper.wait_until(
    fn() {
      let assert Ok(queue) = presence.queue_snapshot(tracker)
      presence.list(tracker, "room:lobby") == Ok([]) && queue.items == 0
    },
    1000,
    5,
  )
  test_helper.kill_presence(tracker)
}

fn idle_owner() -> process.Pid {
  process.spawn_unlinked(fn() {
    let stop: process.Subject(Nil) = process.new_subject()
    process.receive_forever(stop)
  })
}

pub fn indexed_replacement_and_old_owner_cleanup_stay_isolated_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let diffs = process.new_subject()
  let assert Ok(tracker) =
    presence.start(
      test_config("indexed-owners")
      |> presence.with_on_diff(fn(diff) { process.send(diffs, diff) }),
    )
  let old_owner = idle_owner()
  let new_owner = idle_owner()
  process.link(old_owner)
  process.link(new_owner)
  let old_ref =
    track_runtime_ref(tracker, old_owner, "room:a", "user", "same", None, 1)
  let other_key =
    track_runtime_ref(tracker, old_owner, "room:a", "other", "same", None, 2)
  let other_topic =
    track_runtime_ref(tracker, new_owner, "room:b", "user", "same", None, 3)
  let assert Ok(public_ref) =
    presence.track(tracker, "room:a", "user", "same", json.null())
  let assert Ok(second_public_ref) =
    presence.track(tracker, "room:a", "user", "same", json.null())
  list.each(list.repeat(Nil, 5), fn(_) {
    let assert Ok(_) = process.receive(diffs, 1000)
    Nil
  })

  // A replacement owner has no previous ref; logical identity still supersedes.
  let replacement =
    track_runtime_ref(tracker, new_owner, "room:a", "user", "same", None, 4)
  let assert Ok(replaced) = process.receive(diffs, 1000)
  presence.diff_leaves(replaced, "room:a")
  |> list.length
  |> should.equal(1)
  presence.diff_joins(replaced, "room:a")
  |> list.length
  |> should.equal(1)
  presence.count(tracker, "room:a") |> should.equal(Ok(4))
  presence.count(tracker, "room:b") |> should.equal(Ok(1))

  let updated =
    track_runtime_ref(
      tracker,
      new_owner,
      "room:a",
      "user",
      "same",
      Some(replacement),
      5,
    )
  let assert Ok(_) = process.receive(diffs, 1000)
  let reply = process.new_subject()
  presence.untrack_async(
    tracker,
    [old_ref, replacement, old_ref, "unknown"],
    "compensate",
    6,
    reply,
  )
  |> should.equal(Ok(Nil))
  process.receive(reply, 1000)
  |> should.equal(Ok(presence.MutationAck("compensate", 6, presence.Untracked)))
  process.receive(diffs, 0) |> should.equal(Error(Nil))

  process.unlink(old_owner)
  process.kill(old_owner)
  test_helper.wait_until(
    fn() { presence.count(tracker, "room:a") == Ok(3) },
    1000,
    5,
  )
  let assert Ok(cleaned) = process.receive(diffs, 1000)
  let assert [left] = presence.diff_leaves(cleaned, "room:a")
  left.key |> should.equal("other")
  presence.diff_joins(cleaned, "room:a") |> should.equal([])
  presence.count(tracker, "room:b") |> should.equal(Ok(1))

  presence.untrack_all(tracker, "same") |> should.equal(Ok(Nil))
  let assert Ok(batch) = process.receive(diffs, 1000)
  presence.diff_leaves(batch, "room:a") |> list.length |> should.equal(3)
  presence.diff_leaves(batch, "room:b") |> list.length |> should.equal(1)
  presence.list(tracker, "room:a") |> should.equal(Ok([]))
  presence.list(tracker, "room:b") |> should.equal(Ok([]))
  presence.untrack_all(tracker, "same") |> should.equal(Ok(Nil))
  presence.untrack_async(
    tracker,
    [updated, other_key, other_topic, public_ref, second_public_ref],
    "stale",
    7,
    reply,
  )
  |> should.equal(Ok(Nil))
  process.receive(reply, 1000)
  |> should.equal(Ok(presence.MutationAck("stale", 7, presence.Untracked)))
  process.receive(diffs, 0) |> should.equal(Error(Nil))
  test_helper.kill_presence(tracker)
  process.unlink(new_owner)
  process.kill(new_owner)
}

fn track_runtime_ref(
  tracker: presence.Presence,
  owner: process.Pid,
  topic: String,
  key: String,
  session: String,
  replace: option.Option(String),
  operation: Int,
) -> String {
  let reply = process.new_subject()
  presence.track_async(
    tracker,
    topic,
    key,
    session,
    json.object([]),
    replace,
    owner,
    "indexed",
    operation,
    reply,
  )
  |> should.equal(Ok(Nil))
  let assert Ok(presence.MutationAck(
    tag: "indexed",
    operation_id: received_operation,
    outcome: presence.Tracked(ref, _),
  )) = process.receive(reply, 1000)
  received_operation |> should.equal(operation)
  process.receive(reply, 0) |> should.equal(Error(Nil))
  ref
}

pub fn indexed_public_update_and_batch_cleanup_preserve_other_sessions_test() -> Nil {
  let diffs = process.new_subject()
  let assert Ok(tracker) =
    presence.start(
      test_config("indexed-public")
      |> presence.with_on_diff(fn(diff) { process.send(diffs, diff) }),
    )
  let assert Ok(first) =
    presence.track(tracker, "room:a", "user", "same", json.null())
  let assert Ok(second) =
    presence.track(tracker, "room:a", "user", "same", json.null())
  let assert Ok(third) =
    presence.track(tracker, "room:b", "user", "same", json.null())
  let assert Ok(survivor) =
    presence.track(tracker, "room:a", "user", "unrelated", json.null())
  let assert Ok(updated) = presence.update(tracker, first, json.null())
  list.each(list.repeat(Nil, 5), fn(_) {
    let assert Ok(_) = process.receive(diffs, 1000)
    Nil
  })
  let reply = process.new_subject()
  presence.untrack_async(
    tracker,
    [first, updated, updated, third, "unknown"],
    "batch",
    1,
    reply,
  )
  |> should.equal(Ok(Nil))
  process.receive(reply, 1000)
  |> should.equal(Ok(presence.MutationAck("batch", 1, presence.Untracked)))
  let assert Ok(batch) = process.receive(diffs, 1000)
  presence.diff_leaves(batch, "room:a") |> list.length |> should.equal(1)
  presence.diff_leaves(batch, "room:b") |> list.length |> should.equal(1)
  presence.untrack_all(tracker, "same") |> should.equal(Ok(Nil))
  let assert Ok(_) = process.receive(diffs, 1000)
  presence.count(tracker, "room:a") |> should.equal(Ok(1))
  presence.list(tracker, "room:b") |> should.equal(Ok([]))
  presence.update(tracker, second, json.null())
  |> should.equal(Error(presence.UnknownReference(second)))
  presence.untrack_all(tracker, "same") |> should.equal(Ok(Nil))
  process.receive(diffs, 0) |> should.equal(Error(Nil))
  presence.untrack(tracker, survivor) |> should.equal(Ok(Nil))
  let assert Ok(_) = process.receive(diffs, 1000)
  test_helper.kill_presence(tracker)
}

pub fn explicitly_constructed_diffs_have_cluster_scope_test() -> Nil {
  presence.diff(joins: [], leaves: [])
  |> presence.diff_scope
  |> should.equal(presence.Cluster)
}

pub fn application_mutation_diffs_have_cluster_scope_test() -> Nil {
  let scopes = process.new_subject()
  let assert Ok(tracker) =
    presence.start(
      test_config("application-diffs")
      |> presence.with_on_diff(fn(diff) {
        process.send(scopes, presence.diff_scope(diff))
      }),
    )
  let assert Ok(ref) =
    presence.track(tracker, "room:lobby", "user", "session", json.object([]))
  let assert Ok(updated) = presence.update(tracker, ref, json.object([]))
  let assert Ok(Nil) = presence.untrack(tracker, updated)
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user", "session", json.object([]))
  let assert Ok(Nil) = presence.untrack_all(tracker, "session")
  list.each(list.repeat(presence.Cluster, 5), fn(scope) {
    process.receive(scopes, 1000) |> should.equal(Ok(scope))
  })
  process.receive(scopes, 0) |> should.equal(Error(Nil))
  test_helper.kill_presence(tracker)
}

pub fn presence_start_test() -> Nil {
  let #(tracker, spec) = presence.supervised(test_config("node1"))
  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(spec)
    |> static_supervisor.start()
  presence.list(tracker, "room:lobby") |> should.equal(Ok([]))
}

pub fn presence_handle_and_reads_survive_supervised_restart_test() -> Nil {
  let #(tracker, spec) = presence.supervised(test_config("node1"))
  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(spec)
    |> static_supervisor.start()
  let assert Ok(_ref) =
    presence.track(tracker, "room:lobby", "user:old", "socket-old", json.null())
  let assert Ok(old_pid) = process.subject_owner(presence.subject(tracker))

  process.kill(old_pid)
  test_helper.wait_until(
    fn() {
      case process.subject_owner(presence.subject(tracker)) {
        Ok(pid) -> pid != old_pid
        Error(Nil) -> False
      }
    },
    2000,
    10,
  )

  presence.list(tracker, "room:lobby") |> should.equal(Ok([]))
  let assert Ok(_ref) =
    presence.track(tracker, "room:lobby", "user:new", "socket-new", json.null())
  let assert Ok([entry]) = presence.list(tracker, "room:lobby")
  entry.key |> should.equal("user:new")
}

pub fn presence_track_and_list_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let meta = json.object([#("status", json.string("online"))])
  let assert Ok(_ref) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", meta)

  let entries = presence_entries(tracker, "room:lobby")
  list.length(entries) |> should.equal(1)

  let assert [entry] = entries
  entry.session_id |> should.equal("socket-1")
  entry.key |> should.equal("user:1")
}

pub fn presence_track_multiple_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(_) =
    presence.track(
      tracker,
      "room:lobby",
      "user:1",
      "socket-1",
      json.string("meta1"),
    )
  let assert Ok(_) =
    presence.track(
      tracker,
      "room:lobby",
      "user:2",
      "socket-2",
      json.string("meta2"),
    )

  let entries = presence_entries(tracker, "room:lobby")
  list.length(entries) |> should.equal(2)
}

pub fn presence_untrack_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(ref) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) = presence.untrack(tracker, ref)

  let entries = presence_entries(tracker, "room:lobby")
  list.length(entries) |> should.equal(0)
}

pub fn presence_track_returns_ref_distinct_from_pid_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(ref) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())

  // The returned ref must be a server-generated handle, not the passed pid.
  ref |> should.not_equal("socket-1")
}

pub fn presence_track_yields_distinct_refs_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(ref1) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(ref2) =
    presence.track(tracker, "room:lobby", "user:2", "socket-2", json.null())

  ref1 |> should.not_equal(ref2)
}

pub fn presence_untrack_removes_only_that_ref_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(ref1) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_ref2) =
    presence.track(tracker, "room:lobby", "user:2", "socket-2", json.null())

  // Untracking ref1 removes exactly that presence, leaving ref2's intact.
  let assert Ok(_) = presence.untrack(tracker, ref1)

  let entries = presence_entries(tracker, "room:lobby")
  list.length(entries) |> should.equal(1)
  let assert [entry] = entries
  entry.session_id |> should.equal("socket-2")
}

pub fn presence_untrack_same_tuple_ref_preserves_other_ref_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(ref1) =
    presence.track(
      tracker,
      "room:lobby",
      "user:1",
      "socket-1",
      json.object([#("device", json.string("desktop"))]),
    )
  let assert Ok(ref2) =
    presence.track(
      tracker,
      "room:lobby",
      "user:1",
      "socket-1",
      json.object([#("device", json.string("mobile"))]),
    )

  presence_count(tracker, "room:lobby") |> should.equal(2)
  let assert Ok(_) = presence.untrack(tracker, ref1)

  let assert [remaining] = presence_entries(tracker, "room:lobby")
  let remaining_meta = json.to_string(remaining.metadata)
  remaining_meta |> string.contains(ref2) |> should.be_true
  remaining_meta |> string.contains(ref1) |> should.be_false

  let assert Ok(_) = presence.untrack(tracker, ref1)
  presence_count(tracker, "room:lobby") |> should.equal(1)
  let assert Ok(_) = presence.untrack(tracker, ref2)
  presence_count(tracker, "room:lobby") |> should.equal(0)
}

pub fn presence_untrack_unknown_ref_is_noop_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  // An unknown/stale ref is a harmless no-operation.
  let assert Ok(_) = presence.untrack(tracker, "does-not-exist")

  list.length(presence_entries(tracker, "room:lobby"))
  |> should.equal(1)
}

pub fn presence_update_replaces_one_ref_in_one_diff_test() -> Nil {
  let diff_subject = process.new_subject()
  let config =
    presence.default_config("node1")
    |> presence.with_on_diff(fn(diff) { process.send(diff_subject, diff) })
  let assert Ok(tracker) = presence.start(config)

  let assert Ok(old_ref) =
    presence.track(
      tracker,
      "room:lobby",
      "user:1",
      "socket-1",
      json.object([#("device", json.string("desktop"))]),
    )
  let assert Ok(other_ref) =
    presence.track(
      tracker,
      "room:lobby",
      "user:1",
      "socket-1",
      json.object([#("device", json.string("mobile"))]),
    )
  let assert Ok(_) = process.receive(diff_subject, 1000)
  let assert Ok(_) = process.receive(diff_subject, 1000)

  let assert Ok(new_ref) =
    presence.update(
      tracker,
      old_ref,
      json.object([#("device", json.string("tablet"))]),
    )
  new_ref |> should.not_equal(old_ref)
  new_ref |> should.not_equal(other_ref)

  let assert Ok(diff) = process.receive(diff_subject, 1000)
  process.receive(diff_subject, 0) |> should.be_error
  let assert [joined] = presence.diff_joins(diff, "room:lobby")
  let assert [left] = presence.diff_leaves(diff, "room:lobby")
  json.to_string(joined.metadata) |> string.contains("tablet") |> should.be_true
  json.to_string(joined.metadata) |> string.contains(new_ref) |> should.be_true
  json.to_string(left.metadata) |> string.contains("desktop") |> should.be_true
  json.to_string(left.metadata) |> string.contains(old_ref) |> should.be_true

  presence_count(tracker, "room:lobby") |> should.equal(2)
  let metas =
    presence_metas(tracker, "room:lobby", "user:1")
    |> list.map(fn(entry) { json.to_string(entry.1) })
    |> string.join(",")
  metas |> string.contains("tablet") |> should.be_true
  metas |> string.contains("mobile") |> should.be_true
  metas |> string.contains("desktop") |> should.be_false
}

pub fn presence_update_unknown_or_stale_ref_is_error_test() -> Nil {
  let diff_subject = process.new_subject()
  let config =
    presence.default_config("node1")
    |> presence.with_on_diff(fn(diff) { process.send(diff_subject, diff) })
  let assert Ok(tracker) = presence.start(config)
  let assert Ok(ref) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) = process.receive(diff_subject, 1000)

  presence.update(tracker, "does-not-exist", json.null())
  |> should.equal(Error(presence.UnknownReference("does-not-exist")))
  process.receive(diff_subject, 0) |> should.be_error

  let assert Ok(new_ref) = presence.update(tracker, ref, json.null())
  let assert Ok(_) = process.receive(diff_subject, 1000)
  presence.update(tracker, ref, json.null())
  |> should.equal(Error(presence.UnknownReference(ref)))
  presence.untrack(tracker, new_ref)
  |> should.equal(Ok(Nil))
}

pub fn public_mutations_preserve_runtime_owned_refs_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))
  let reply = process.new_subject()
  let assert Ok(_) =
    presence.track_async(
      tracker,
      "room:lobby",
      "user:1",
      "socket-1",
      json.object([#("status", json.string("online"))]),
      None,
      process.self(),
      "test",
      1,
      reply,
    )
  let assert Ok(presence.MutationAck(
    outcome: presence.Tracked(runtime_ref, runtime_meta),
    ..,
  )) = process.receive(reply, 1000)

  let runtime_entry = presence.PresenceEntry("socket-1", "user:1", runtime_meta)
  let assert Ok(public_ref) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  presence_entries(tracker, "room:lobby")
  |> list.contains(runtime_entry)
  |> should.be_true

  let assert Ok(updated_ref) =
    presence.update(tracker, public_ref, json.string("public"))
  let public_entry =
    presence.PresenceEntry("socket-1", "user:1", json.string("public"))
  let entries = presence_entries(tracker, "room:lobby")
  entries |> list.contains(runtime_entry) |> should.be_true
  entries |> list.contains(public_entry) |> should.be_true
  list.length(entries) |> should.equal(2)

  presence.update(tracker, runtime_ref, json.null())
  |> should.equal(Error(presence.UnknownReference(runtime_ref)))
  presence_entries(tracker, "room:lobby") |> should.equal(entries)

  presence.untrack(tracker, runtime_ref) |> should.equal(Ok(Nil))
  presence_entries(tracker, "room:lobby") |> should.equal(entries)

  presence.untrack(tracker, updated_ref) |> should.equal(Ok(Nil))
  presence_entries(tracker, "room:lobby") |> should.equal([runtime_entry])

  presence.untrack(tracker, updated_ref) |> should.equal(Ok(Nil))
  presence_entries(tracker, "room:lobby") |> should.equal([runtime_entry])

  presence.untrack(tracker, "unknown") |> should.equal(Ok(Nil))
  presence_entries(tracker, "room:lobby") |> should.equal([runtime_entry])

  presence.untrack_all(tracker, "socket-1") |> should.equal(Ok(Nil))
  presence_entries(tracker, "room:lobby") |> should.equal([])
  test_helper.kill_presence(tracker)
}

pub fn presence_untrack_all_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) =
    presence.track(tracker, "room:general", "user:1", "socket-1", json.null())

  // Both topics have entries from socket-1
  list.length(presence_entries(tracker, "room:lobby"))
  |> should.equal(1)
  list.length(presence_entries(tracker, "room:general"))
  |> should.equal(1)

  // Untrack all for socket-1
  let assert Ok(_) = presence.untrack_all(tracker, "socket-1")

  list.length(presence_entries(tracker, "room:lobby"))
  |> should.equal(0)
  list.length(presence_entries(tracker, "room:general"))
  |> should.equal(0)
}

pub fn dead_owner_cleanup_reclaims_capacity_when_presence_is_full_test() -> Nil {
  let assert Ok(limits) = overload.limits(items: 2, bytes: 8192)
  let assert Ok(tracker) =
    presence.start(test_config("node1") |> presence.with_queue_limits(limits))
  let owner =
    process.spawn_unlinked(fn() {
      let stop: process.Subject(Nil) = process.new_subject()
      process.receive_forever(stop)
    })
  let reply = process.new_subject()
  presence.track_async(
    tracker,
    "room:lobby",
    "user:1",
    "socket-1",
    json.null(),
    None,
    owner,
    "track",
    1,
    reply,
  )
  |> should.equal(Ok(Nil))
  let assert Ok(presence.MutationAck(outcome: presence.Tracked(..), ..)) =
    process.receive(reply, 1000)
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = presence.queue_snapshot(tracker)
      current.items == 1 && test_helper.monitored_by_count(owner) == 1
    },
    1000,
    10,
  )

  let assert Ok(presence_pid) = process.subject_owner(presence.subject(tracker))
  test_helper.suspend_process(presence_pid)
  presence.untrack_async(tracker, [], "untrack", 2, reply)
  |> should.equal(Ok(Nil))
  let assert Ok(full) = presence.queue_snapshot(tracker)
  full.items |> should.equal(2)
  process.kill(owner)
  test_helper.resume_process(presence_pid)
  let assert Ok(presence.MutationAck(outcome: presence.Untracked, ..)) =
    process.receive(reply, 1000)
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = presence.queue_snapshot(tracker)
      current.items == 0 && current.bytes == 0
    },
    1000,
    10,
  )
  presence.list(tracker, "room:lobby") |> should.equal(Ok([]))
  let assert Ok(drained) = presence.queue_snapshot(tracker)
  drained.high_items |> should.equal(2)
  test_helper.kill_presence(tracker)
}

pub fn presence_untrack_all_leaves_no_dangling_refs_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(ref1) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_ref2) =
    presence.track(tracker, "room:general", "user:1", "socket-1", json.null())

  let assert Ok(_) = presence.untrack_all(tracker, "socket-1")

  // A fresh track re-populates state.
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:2", "socket-2", json.null())
  list.length(presence_entries(tracker, "room:lobby"))
  |> should.equal(1)

  // Replaying a ref that untrack_all should have dropped must be a no-operation and
  // must not disturb the surviving presence.
  let assert Ok(_) = presence.untrack(tracker, ref1)
  list.length(presence_entries(tracker, "room:lobby"))
  |> should.equal(1)
  let assert [entry] = presence_entries(tracker, "room:lobby")
  entry.session_id |> should.equal("socket-2")
}

pub fn presence_get_by_key_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let meta1 = json.object([#("device", json.string("desktop"))])
  let meta2 = json.object([#("device", json.string("mobile"))])
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", meta1)
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-2", meta2)

  let entries = presence_metas(tracker, "room:lobby", "user:1")
  list.length(entries) |> should.equal(2)
}

pub fn presence_different_topics_isolated_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) =
    presence.track(tracker, "room:other", "user:2", "socket-2", json.null())

  list.length(presence_entries(tracker, "room:lobby"))
  |> should.equal(1)
  list.length(presence_entries(tracker, "room:other"))
  |> should.equal(1)
  list.length(presence_entries(tracker, "room:empty"))
  |> should.equal(0)
}

pub fn presence_empty_list_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))
  let entries = presence_entries(tracker, "room:empty")
  list.length(entries) |> should.equal(0)
}

// ── count ────────────────────────────────────────────────────────────────

pub fn presence_count_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:2", "socket-2", json.null())

  presence_count(tracker, "room:lobby") |> should.equal(2)
}

pub fn presence_count_matches_list_length_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:2", "socket-2", json.null())
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:3", "socket-3", json.null())

  presence_count(tracker, "room:lobby")
  |> should.equal(list.length(presence_entries(tracker, "room:lobby")))
}

pub fn presence_count_missing_topic_is_zero_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  presence_count(tracker, "room:never-touched") |> should.equal(0)
}

pub fn presence_count_empty_after_untrack_all_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) = presence.untrack_all(tracker, "socket-1")

  presence_count(tracker, "room:lobby") |> should.equal(0)
}

// ── get_by_key on a missing topic ───────────────────────────────────────────

pub fn presence_get_by_key_missing_topic_returns_empty_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  presence_metas(tracker, "room:never-touched", "user:1")
  |> should.equal([])
}

// ── track/untrack/untrack_all read-after-write consistency ─────────────────
//
// `list`, `get_by_key`, and `count` read a materialized snapshot from an
// ETS table, not the actor's CRDT directly. These calls check for immediate
// (not eventual) consistency: no `wait_until` polling, proving `track` only
// replies after its read-model snapshot has already been published.

pub fn track_is_immediately_visible_to_all_readers_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let meta = json.object([#("status", json.string("online"))])
  let assert Ok(_ref) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", meta)

  presence_count(tracker, "room:lobby") |> should.equal(1)
  list.length(presence_entries(tracker, "room:lobby"))
  |> should.equal(1)
  list.length(presence_metas(tracker, "room:lobby", "user:1"))
  |> should.equal(1)
}

pub fn untrack_is_immediately_visible_to_all_readers_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(ref) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) = presence.untrack(tracker, ref)

  presence_count(tracker, "room:lobby") |> should.equal(0)
  presence_entries(tracker, "room:lobby") |> should.equal([])
  presence_metas(tracker, "room:lobby", "user:1") |> should.equal([])
}

pub fn untrack_all_is_immediately_visible_across_topics_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) =
    presence.track(tracker, "room:general", "user:1", "socket-1", json.null())

  let assert Ok(_) = presence.untrack_all(tracker, "socket-1")

  presence_count(tracker, "room:lobby") |> should.equal(0)
  presence_count(tracker, "room:general") |> should.equal(0)
}

pub fn presence_default_config_test() -> Nil {
  let assert Ok(tracker) = presence.start(presence.default_config("my-node"))
  let assert Ok(_) =
    presence.track(tracker, "room:default", "user:1", "socket-1", json.null())

  presence_entries(tracker, "room:default")
  |> list.length
  |> should.equal(1)
}

pub fn diff_topics_deduplicates_topics_in_joins_and_leaves_test() -> Nil {
  let diff =
    presence.diff(joins: [#("room:lobby", [])], leaves: [#("room:lobby", [])])

  presence.diff_topics(diff)
  |> should.equal(["room:lobby"])
}

// ── on_diff callback tests ──────────────────────────────────────────────────

pub fn on_diff_callback_receives_local_track_diff_test() -> Nil {
  let diff_subject = process.new_subject()

  let config =
    presence.default_config("node1")
    |> presence.with_on_diff(fn(diff) { process.send(diff_subject, diff) })

  let assert Ok(tracker) = presence.start(config)

  let assert Ok(_) =
    presence.track(
      tracker,
      "room:lobby",
      "user:1",
      "socket-1",
      json.object([#("status", json.string("online"))]),
    )

  let assert Ok(diff) = process.receive(diff_subject, 1000)
  presence.diff_topics(diff)
  |> should.equal(["room:lobby"])
  let assert [entry] = presence.diff_joins(diff, "room:lobby")
  entry.session_id |> should.equal("socket-1")
  entry.key |> should.equal("user:1")
  // The tracked meta carries the original fields plus the injected phx_ref
  let encoded_meta = json.to_string(entry.metadata)
  encoded_meta
  |> string.contains("\"status\":\"online\"")
  |> should.be_true
  encoded_meta
  |> string.contains("phx_ref")
  |> should.be_true
  presence.diff_leaves(diff, "room:lobby") |> should.equal([])
}

pub fn on_diff_callback_receives_local_untrack_diff_test() -> Nil {
  let diff_subject = process.new_subject()

  let config =
    presence.default_config("node1")
    |> presence.with_on_diff(fn(diff) { process.send(diff_subject, diff) })

  let assert Ok(tracker) = presence.start(config)
  let assert Ok(ref) =
    presence.track(
      tracker,
      "room:lobby",
      "user:1",
      "socket-1",
      json.object([#("status", json.string("online"))]),
    )
  let assert Ok(_) = process.receive(diff_subject, 1000)

  let assert Ok(_) = presence.untrack(tracker, ref)

  let assert Ok(diff) = process.receive(diff_subject, 1000)
  presence.diff_topics(diff)
  |> should.equal(["room:lobby"])
  presence.diff_joins(diff, "room:lobby") |> should.equal([])
  let assert [entry] = presence.diff_leaves(diff, "room:lobby")
  entry.session_id |> should.equal("socket-1")
  entry.key |> should.equal("user:1")
  // The leave carries the same meta the track stored, including its phx_ref
  let encoded_meta = json.to_string(entry.metadata)
  encoded_meta
  |> string.contains("\"status\":\"online\"")
  |> should.be_true
  encoded_meta
  |> string.contains("phx_ref")
  |> should.be_true
}

pub fn on_diff_callback_receives_all_rapid_diffs_test() -> Nil {
  let diff_subject = process.new_subject()

  let config =
    presence.default_config("node1")
    |> presence.with_on_diff(fn(diff) { process.send(diff_subject, diff) })

  let assert Ok(tracker) = presence.start(config)

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:2", "socket-2", json.null())
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:3", "socket-3", json.null())

  // Both diffs should have been delivered (no overwrite)
  let assert Ok(diff1) = process.receive(diff_subject, 1000)
  let assert Ok(diff2) = process.receive(diff_subject, 1000)

  // First diff: user:2 joined
  let joins1 = presence.diff_joins(diff1, "room:lobby")
  list.length(joins1) |> should.equal(1)

  // Second diff: user:3 joined
  let joins2 = presence.diff_joins(diff2, "room:lobby")
  list.length(joins2) |> should.equal(1)
}

pub fn on_diff_panic_is_reported_without_blocking_ack_or_owner_test() -> Nil {
  use <- unitest.tag("serial")
  use selector <- test_helper.with_capture()
  let assert Ok(tracker) =
    presence.start(
      presence.default_config("callback-panic")
      |> presence.with_on_diff(fn(_) { panic as "expected on_diff failure" }),
    )
  let assert Ok(owner_before) = process.subject_owner(presence.subject(tracker))
  let reply = process.new_subject()

  presence.track_async(
    tracker,
    "room:panic",
    "user:1",
    "socket-1",
    json.null(),
    None,
    process.self(),
    "track",
    1,
    reply,
  )
  |> should.equal(Ok(Nil))

  let assert Ok(presence.MutationAck(
    outcome: presence.Tracked(..),
    tag: "track",
    operation_id: 1,
  )) = process.receive(reply, 1000)
  presence_count(tracker, "room:panic") |> should.equal(1)
  test_helper.receive_log(selector, "Presence on_diff callback failed", 5)
  |> should.be_ok

  let assert Ok(_) =
    presence.track(tracker, "room:unrelated", "user:2", "socket-2", json.null())
  presence_count(tracker, "room:unrelated") |> should.equal(1)
  process.subject_owner(presence.subject(tracker))
  |> should.equal(Ok(owner_before))

  test_helper.stop_capture()
  test_helper.kill_presence(tracker)
}

pub fn diff_accessors_return_empty_lists_for_unmentioned_topics_test() -> Nil {
  let diff =
    presence.diff(
      joins: [
        #("room:lobby", [
          presence.PresenceEntry(
            session_id: "socket-1",
            key: "user:1",
            metadata: json.null(),
          ),
        ]),
      ],
      leaves: [],
    )

  presence.diff_joins(diff, "room:missing") |> should.equal([])
  presence.diff_leaves(diff, "room:missing") |> should.equal([])
}

// ── read model lifetime: reads fail explicitly after the actor dies ────────
//
// `list`, `get_by_key`, and `count` read an ETS table owned by the presence
// actor process; the table is destroyed automatically when that process
// stops. These checks prove a dead actor's reads panic loudly instead of
// silently falling back to an empty/default result, which would be
// indistinguishable from a topic that simply has no presences.

/// Run `operation` in an unlinked process and confirm it crashes (any reason other
/// than a normal exit) rather than returning normally. Unlinked + monitored
/// so the panic inside `operation` cannot bring down the test process itself.
fn assert_crashes(operation: fn() -> Nil) -> Nil {
  let pid = process.spawn_unlinked(operation)
  let monitor = process.monitor(pid)
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })

  case process.selector_receive(selector, 1000) {
    Ok(process.ProcessDown(reason: process.Normal, ..)) -> should.fail()
    Ok(process.ProcessDown(..)) -> Nil
    Ok(process.PortDown(..)) -> should.fail()
    Error(Nil) -> should.fail()
  }
}

pub fn list_fails_after_presence_terminated_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())

  test_helper.kill_presence(tracker)

  assert_crashes(fn() {
    let _ = presence_entries(tracker, "room:lobby")
    Nil
  })
}

pub fn get_by_key_fails_after_presence_terminated_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())

  test_helper.kill_presence(tracker)

  assert_crashes(fn() {
    let _ = presence_metas(tracker, "room:lobby", "user:1")
    Nil
  })
}

pub fn count_fails_after_presence_terminated_test() -> Nil {
  let assert Ok(tracker) = presence.start(test_config("node1"))
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())

  test_helper.kill_presence(tracker)

  assert_crashes(fn() {
    presence_count(tracker, "room:lobby") |> should.equal(0)
  })
}

pub fn count_fails_after_presence_terminated_even_for_untouched_topic_test() -> Nil {
  // A topic that was never tracked reads as count 0 while the actor is
  // alive (see `presence_count_missing_topic_is_zero_test`); once the
  // actor is gone, `count` must still fail explicitly rather than reusing
  // that same "0" default, since the two situations are not the same.
  let assert Ok(tracker) = presence.start(test_config("node1"))

  test_helper.kill_presence(tracker)

  assert_crashes(fn() {
    presence_count(tracker, "room:never-touched") |> should.equal(0)
  })
}

pub fn unavailable_presence_returns_a_typed_error_test() -> Nil {
  let config =
    presence.default_config("node1")
    |> presence.with_call_timeout(20)
  let #(tracker, _spec) = presence.supervised(config)

  presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  |> should.equal(
    Error(
      presence.TrackRequestFailed(overload.AdmissionRejected(
        overload.Unavailable,
      )),
    ),
  )
  presence.update(tracker, "missing", json.null())
  |> should.equal(
    Error(
      presence.RequestFailed(overload.AdmissionRejected(overload.Unavailable)),
    ),
  )
}

pub fn configured_call_timeout_is_used_test() -> Nil {
  let entered = process.new_subject()
  let config =
    presence.default_config("node1")
    |> presence.with_call_timeout(20)
    |> presence.with_on_diff(fn(_diff) {
      let gate = process.new_subject()
      process.send(entered, gate)
      process.receive_forever(gate)
    })
  let assert Ok(tracker) = presence.start(config)
  presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
  |> should.equal(Error(presence.TrackRequestFailed(overload.RequestTimedOut)))
  let assert Ok(gate) = process.receive(entered, 1000)
  process.send(gate, Nil)
  test_helper.wait_until(
    fn() { presence.count(tracker, "room:lobby") == Ok(1) },
    1000,
    1,
  )
  test_helper.kill_presence(tracker)
}

pub fn invalid_call_timeouts_do_not_admit_presence_mutations_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  list.each([-1, 0, 4_294_967_296, 5_184_000_000], fn(timeout) {
    let diffs = process.new_subject()
    let assert Ok(tracker) =
      test_config("invalid-timeout")
      |> presence.with_call_timeout(timeout)
      |> presence.with_on_diff(fn(diff) { process.send(diffs, diff) })
      |> presence.start
    let monitors = test_helper.monitor_count(process.self())
    let messages = test_helper.mailbox_length(process.self())
    let assert Ok(before) = presence.queue_snapshot(tracker)
    let failure = overload.RequestInvalidTimeout(timeout)
    presence.track(tracker, "room:lobby", "user", "session", json.null())
    |> should.equal(Error(presence.TrackRequestFailed(failure)))
    presence.update(tracker, "missing", json.null())
    |> should.equal(Error(presence.RequestFailed(failure)))
    presence.untrack(tracker, "missing") |> should.equal(Error(failure))
    presence.untrack_all(tracker, "session") |> should.equal(Error(failure))
    presence.queue_snapshot(tracker) |> should.equal(Ok(before))
    presence.list(tracker, "room:lobby") |> should.equal(Ok([]))
    process.receive(diffs, 0) |> should.equal(Error(Nil))
    test_helper.monitor_count(process.self()) |> should.equal(monitors)
    test_helper.mailbox_length(process.self()) |> should.equal(messages)
    test_helper.kill_presence(tracker)
  })
}

pub fn maximum_call_timeout_allows_presence_mutations_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let assert Ok(tracker) =
    test_config("maximum-timeout")
    |> presence.with_call_timeout(4_294_967_295)
    |> presence.start
  let assert Ok(ref) =
    presence.track(tracker, "room:lobby", "user", "session", json.null())
  let assert Ok(updated) = presence.update(tracker, ref, json.object([]))
  presence.untrack(tracker, updated) |> should.equal(Ok(Nil))
  presence.untrack_all(tracker, "session") |> should.equal(Ok(Nil))
  test_helper.kill_presence(tracker)
}

// ── multiple presence actors: independent, unnamed read tables ─────────────
//
// The read-model ETS table is created unnamed (no `named_table`) so
// concurrent actor starts never collide on a shared table name. These
// checks prove that in practice: several presence actors' reads stay fully
// isolated from one another, and terminating one actor's table has no
// effect on the others.

pub fn deleting_absent_topic_from_valid_read_table_succeeds_test() -> Nil {
  delete_absent_topic() |> should.equal(Ok(Nil))
}

pub fn invalid_read_table_deletions_return_errors_test() -> Nil {
  delete_gone_table() |> should.equal(Error(ReadTableUnavailable))
  delete_unowned_table() |> should.equal(Error(ReadTableUnavailable))
}

pub fn writing_owned_read_table_replaces_the_topic_snapshot_test() -> Nil {
  put_topic([presence.PresenceEntry("session", "user", json.null())])
  |> should.equal(Ok(Nil))
}

pub fn writing_deleted_read_table_returns_error_test() -> Nil {
  put_gone_table([presence.PresenceEntry("session", "user", json.null())])
  |> should.equal(Error(ReadTableUnavailable))
}

pub fn writing_unowned_read_table_returns_error_test() -> Nil {
  put_unowned_table([presence.PresenceEntry("session", "user", json.null())])
  |> should.equal(Error(ReadTableUnavailable))
}

pub fn multiple_presence_actors_have_independent_read_tables_test() -> Nil {
  let assert Ok(tracker1) = presence.start(test_config("node1"))
  let assert Ok(tracker2) = presence.start(test_config("node2"))
  let assert Ok(tracker3) = presence.start(test_config("node3"))

  let assert Ok(_) =
    presence.track(tracker1, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) =
    presence.track(tracker2, "room:lobby", "user:2", "socket-2", json.null())
  let assert Ok(_) =
    presence.track(tracker2, "room:lobby", "user:3", "socket-3", json.null())

  // tracker3 never tracked anything in "room:lobby"; each actor's read model
  // reflects only what was tracked on it, never a peer's entries.
  presence_count(tracker1, "room:lobby") |> should.equal(1)
  presence_count(tracker2, "room:lobby") |> should.equal(2)
  presence_count(tracker3, "room:lobby") |> should.equal(0)
}

pub fn killing_one_presence_actor_does_not_affect_others_test() -> Nil {
  let assert Ok(tracker1) = presence.start(test_config("node1"))
  let assert Ok(tracker2) = presence.start(test_config("node2"))

  let assert Ok(_) =
    presence.track(tracker1, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) =
    presence.track(tracker2, "room:lobby", "user:2", "socket-2", json.null())

  test_helper.kill_presence(tracker1)

  // tracker1's table is gone, but tracker2's is a separate (unnamed) table: its reads
  // keep working exactly as before, untouched by tracker1's death.
  presence_count(tracker2, "room:lobby") |> should.equal(1)
  list.length(presence_entries(tracker2, "room:lobby")) |> should.equal(1)

  assert_crashes(fn() {
    let _ = presence_entries(tracker1, "room:lobby")
    Nil
  })
}

fn presence_entries(
  tracker: presence.Presence,
  topic: String,
) -> List(presence.PresenceEntry) {
  let assert Ok(entries) = presence.list(tracker, topic)
  entries
}

fn presence_count(tracker: presence.Presence, topic: String) -> Int {
  let assert Ok(count) = presence.count(tracker, topic)
  count
}

fn presence_metas(
  tracker: presence.Presence,
  topic: String,
  key: String,
) -> List(#(String, json.Json)) {
  let assert Ok(metas) = presence.get_by_key(tracker, topic, key)
  metas
}
