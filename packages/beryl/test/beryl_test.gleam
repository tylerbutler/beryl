import app_test_helper
import beryl
import beryl/error as beryl_error
import beryl/group
import beryl/internal
import beryl/log
import beryl/topic
import beryl/wire
import beryl/wire/codec
import envoy
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option
import gleam/otp/actor
import gleam/string
import gleeunit/should
import unitest

@external(erlang, "beryl_diagnostic_test_ffi", "rescue_description")
fn rescue_description(class: String, shape: String) -> String

@external(erlang, "beryl_diagnostic_test_ffi", "abnormal_exit_description")
fn abnormal_exit_description(shape: String) -> String

@external(erlang, "beryl_diagnostic_test_ffi", "referenced_byte_size")
fn referenced_byte_size(value: String) -> Int

@external(erlang, "beryl_test_process_ffi", "limit_schedulers")
fn limit_schedulers(maximum: Int) -> Nil

const parallel_scheduler_limit = 4

fn text_frame(frame: codec.Frame) -> String {
  let assert codec.TextFrame(text) = frame
  text
}

pub fn main() -> Nil {
  case envoy.get("BERYL_PARALLEL_TESTS") {
    Ok("1") -> {
      // unitest parallelizes both modules and tests within each module.
      limit_schedulers(parallel_scheduler_limit)
      unitest.Options(
        ..unitest.default_options(),
        ignored_tags: ["serial"],
        execution_mode: unitest.RunParallelAuto,
      )
      |> unitest.run
    }
    Ok(_) | Error(Nil) -> unitest.main()
  }
}

// Topic pattern tests

pub fn parse_exact_pattern_test() -> Nil {
  topic.parse_pattern("room:lobby")
  |> should.equal(topic.Exact("room:lobby"))
}

pub fn parse_wildcard_pattern_test() -> Nil {
  topic.parse_pattern("room:*")
  |> should.equal(topic.Wildcard("room:"))
}

pub fn wildcard_matches_test() -> Nil {
  let pattern = topic.Wildcard("room:")

  topic.matches(pattern, "room:lobby")
  |> should.be_true

  topic.matches(pattern, "room:123")
  |> should.be_true

  topic.matches(pattern, "user:123")
  |> should.be_false
}

pub fn exact_matches_test() -> Nil {
  let pattern = topic.Exact("room:lobby")

  topic.matches(pattern, "room:lobby")
  |> should.be_true

  topic.matches(pattern, "room:other")
  |> should.be_false
}

pub fn parse_mid_segment_wildcard_pattern_test() -> Nil {
  topic.parse_pattern("document:*:ops")
  |> should.equal(topic.SegmentWildcard(["document", "*", "ops"]))
}

pub fn parse_multi_segment_wildcard_pattern_test() -> Nil {
  topic.parse_pattern("document:*:*")
  |> should.equal(topic.SegmentWildcard(["document", "*", "*"]))
}

pub fn single_trailing_wildcard_keeps_prefix_pattern_test() -> Nil {
  topic.parse_pattern("document:tenant-a:*")
  |> should.equal(topic.Wildcard("document:tenant-a:"))
}

pub fn topic_unsupported_wildcards_parse_as_exact_test() -> Nil {
  [
    "room:*:sub*",
    "room:*:*:sub*",
    "room:sub*:*",
    "room:sub*:ops",
    "room:sub**",
    "room:**:ops",
  ]
  |> list.each(fn(pattern) {
    topic.parse_pattern(pattern) |> should.equal(topic.Exact(pattern))
  })
}

pub fn topic_unsupported_wildcards_match_only_the_literal_test() -> Nil {
  let pattern = topic.parse_pattern("room:*:sub*")
  topic.matches(pattern, "room:*:sub*") |> should.be_true
  topic.matches(pattern, "room:*:subscription") |> should.be_false
  topic.matches(pattern, "room:lobby:subscription") |> should.be_false
  topic.extract_id(pattern, "room:*:sub*")
  |> should.equal(Error(topic.NoWildcard))
}

pub fn topic_zero_wildcard_extract_id_returns_no_wildcard_test() -> Nil {
  [topic.SegmentWildcard(["room", "lobby"]), topic.SegmentWildcard([])]
  |> list.each(fn(pattern) {
    ["room:lobby", "room:other", ""]
    |> list.each(fn(name) {
      topic.extract_id(pattern, name) |> should.equal(Error(topic.NoWildcard))
    })
  })
}

pub fn topic_supported_wildcards_keep_their_captures_test() -> Nil {
  [
    #("*", "room:lobby", ["room:lobby"]),
    #("room:sub*", "room:subscription:ops", ["scription:ops"]),
    #("room:*:ops", "room:lobby:ops", ["lobby"]),
    #("room:*:*", "room:lobby:ops", ["lobby", "ops"]),
    #("room:*:*:ops", "room:lobby:sub:ops", ["lobby", "sub"]),
    #("room:*:ops", "room::ops", [""]),
    #("room:*", "room:", [""]),
  ]
  |> list.each(fn(entry) {
    let #(pattern, name, captures) = entry
    let parsed = topic.parse_pattern(pattern)
    topic.matches(parsed, name) |> should.be_true
    topic.extract_wildcards(parsed, name) |> should.equal(Ok(captures))
  })

  topic.extract_wildcards(topic.Exact("room:lobby"), "room:lobby")
  |> should.equal(Ok([]))
  topic.extract_wildcards(topic.Exact("room:lobby"), "room:other")
  |> should.equal(Error(topic.TopicMismatch))
  topic.extract_id(topic.parse_pattern("room:*:ops"), "room:lobby:view")
  |> should.equal(Error(topic.TopicMismatch))
  topic.extract_id(topic.parse_pattern("room:*:*"), "room:lobby:ops")
  |> should.equal(Error(topic.ExpectedOneWildcard(2)))
}

pub fn validate_pattern_rejects_empty_test() -> Nil {
  topic.validate_pattern("")
  |> should.equal(Error(topic.EmptyTopic))
}

pub fn validate_pattern_rejects_control_characters_test() -> Nil {
  topic.validate_pattern("room:\u{0001}*")
  |> should.equal(
    Error(topic.InvalidFormat("pattern contains control characters")),
  )

  topic.validate_pattern("room:\nlobby")
  |> should.equal(
    Error(topic.InvalidFormat("pattern contains control characters")),
  )
}

pub fn validate_pattern_accepts_valid_patterns_test() -> Nil {
  topic.validate_pattern("room:lobby")
  |> should.equal(Ok("room:lobby"))

  topic.validate_pattern("room:*")
  |> should.equal(Ok("room:*"))

  topic.validate_pattern("document:*:ops")
  |> should.equal(Ok("document:*:ops"))
}

pub fn validate_pattern_accepts_bare_catch_all_test() -> Nil {
  // A bare "*" is a documented catch-all matching every topic.
  topic.validate_pattern("*")
  |> should.equal(Ok("*"))

  topic.parse_pattern("*")
  |> should.equal(topic.Wildcard(""))
}

pub fn segment_wildcard_matches_same_shape_topics_test() -> Nil {
  let pattern = topic.parse_pattern("document:*:ops")

  topic.matches(pattern, "document:tenant-a:ops")
  |> should.be_true

  topic.matches(pattern, "document:tenant-b:ops")
  |> should.be_true

  topic.matches(pattern, "document:tenant-a:view")
  |> should.be_false

  topic.matches(pattern, "document:tenant-a:doc-1:ops")
  |> should.be_false
}

pub fn segment_wildcard_preserves_utf_and_empty_segment_matching_test() -> Nil {
  let pattern = topic.SegmentWildcard(["\u{623f}", "*", "ops"])
  [
    #("\u{623f}:\u{1f600}:ops", True),
    #("\u{623f}::ops", True),
    #("\u{623f}:ops", False),
    #("\u{623f}:a:ops:extra", False),
    #("other:a:ops", False),
    #("\u{623f}:a:view", False),
  ]
  |> list.each(fn(input) {
    topic.matches(pattern, input.0) |> should.equal(input.1)
  })
  topic.matches(topic.SegmentWildcard([]), "") |> should.be_false()
  topic.matches(topic.SegmentWildcard(["*"]), "") |> should.be_true()
  topic.extract_wildcards(pattern, "\u{623f}:\u{1f600}:ops")
  |> should.equal(Ok(["\u{1f600}"]))
}

pub fn tenant_trailing_wildcard_matches_documents_test() -> Nil {
  let pattern = topic.parse_pattern("document:tenant-a:*")

  topic.matches(pattern, "document:tenant-a:doc-1")
  |> should.be_true

  topic.matches(pattern, "document:tenant-a:doc-1:ops")
  |> should.be_true

  topic.matches(pattern, "document:tenant-b:doc-1")
  |> should.be_false
}

pub fn extract_wildcards_from_segment_pattern_test() -> Nil {
  let pattern = topic.parse_pattern("document:*:*")

  topic.extract_wildcards(pattern, "document:tenant-a:doc-42")
  |> should.equal(Ok(["tenant-a", "doc-42"]))

  topic.extract_wildcards(pattern, "document:tenant-a")
  |> should.equal(Error(topic.TopicMismatch))
}

pub fn extract_id_from_single_segment_wildcard_test() -> Nil {
  let pattern = topic.parse_pattern("document:*:ops")

  topic.extract_id(pattern, "document:tenant-a:ops")
  |> should.equal(Ok("tenant-a"))

  topic.extract_id(
    topic.parse_pattern("document:*:*"),
    "document:tenant-a:doc-42",
  )
  |> should.equal(Error(topic.ExpectedOneWildcard(2)))
}

pub fn extract_id_test() -> Nil {
  let pattern = topic.Wildcard("room:")

  topic.extract_id(pattern, "room:lobby")
  |> should.equal(Ok("lobby"))

  topic.extract_id(pattern, "room:abc:123")
  |> should.equal(Ok("abc:123"))

  topic.extract_id(topic.Exact("room:lobby"), "room:lobby")
  |> should.equal(Error(topic.NoWildcard))
}

pub fn segments_test() -> Nil {
  topic.segments("room:lobby")
  |> should.equal(["room", "lobby"])

  topic.segments("doc:tenant:123:ops")
  |> should.equal(["doc", "tenant", "123", "ops"])
}

pub fn from_segments_test() -> Nil {
  topic.from_segments(["room", "lobby"])
  |> should.equal("room:lobby")
}

pub fn validate_topic_test() -> Nil {
  topic.validate("room:lobby")
  |> should.equal(Ok("room:lobby"))

  topic.validate("")
  |> should.equal(Error(topic.EmptyTopic))

  topic.validate(":invalid")
  |> should.be_error

  topic.validate("invalid:")
  |> should.be_error
  Nil
}

pub fn validate_topic_rejects_control_characters_test() -> Nil {
  // Newline
  topic.validate("room:\nlobby")
  |> should.be_error

  // Tab
  topic.validate("room:\tlobby")
  |> should.be_error

  // Null byte
  topic.validate("room:\u{0000}lobby")
  |> should.be_error

  // DEL (127)
  topic.validate("room:\u{007F}lobby")
  |> should.be_error

  // Control char at start
  topic.validate("\u{0001}room:lobby")
  |> should.be_error
  Nil
}

pub fn validate_event_test() -> Nil {
  topic.validate_event("new_message")
  |> should.equal(Ok("new_message"))

  topic.validate_event("phx_join")
  |> should.equal(Ok("phx_join"))

  topic.validate_event("")
  |> should.be_error

  topic.validate_event("event\ninjection")
  |> should.be_error

  topic.validate_event("event\u{0000}null")
  |> should.be_error
  Nil
}

pub fn sanitize_for_log_test() -> Nil {
  topic.sanitize_for_log("room:lobby")
  |> should.equal("room:lobby")

  topic.sanitize_for_log("room:\nlobby")
  |> should.equal("room:?lobby")

  topic.sanitize_for_log("room:\tlobby")
  |> should.equal("room:?lobby")

  topic.sanitize_for_log("room:\u{007F}lobby")
  |> should.equal("room:?lobby")

  topic.sanitize_for_log("\u{007e}\u{0080}\u{009f}\u{00a0}")
  |> should.equal("\u{007e}??\u{00a0}")

  topic.sanitize_for_log("")
  |> should.equal("")
}

// Wire protocol tests

pub fn decode_valid_message_test() -> Nil {
  let assert Ok(message) =
    wire.decode_message("[\"j1\",\"r1\",\"room:lobby\",\"phx_join\",{}]")

  codec.inbound_join_reference(message) |> should.equal(option.Some("j1"))
  codec.inbound_reference(message) |> should.equal(option.Some("r1"))
  codec.inbound_topic(message) |> should.equal("room:lobby")
  codec.inbound_kind(message) |> should.equal(codec.Join)
}

pub fn decode_message_with_null_refs_test() -> Nil {
  let assert Ok(message) =
    wire.decode_message("[null,\"ref\",\"topic\",\"event\",{}]")

  codec.inbound_join_reference(message) |> should.equal(option.None)
  codec.inbound_reference(message) |> should.equal(option.Some("ref"))
  codec.inbound_topic(message) |> should.equal("topic")
  codec.inbound_kind(message) |> should.equal(codec.Event("event"))
}

pub fn decode_message_both_refs_null_test() -> Nil {
  let assert Ok(message) =
    wire.decode_message(
      "[null,null,\"room:lobby\",\"new_msg\",{\"text\":\"hi\"}]",
    )

  codec.inbound_join_reference(message) |> should.equal(option.None)
  codec.inbound_reference(message) |> should.equal(option.None)
  codec.inbound_topic(message) |> should.equal("room:lobby")
  codec.inbound_kind(message) |> should.equal(codec.Event("new_msg"))
}

pub fn decode_invalid_json_test() -> Nil {
  wire.decode_message("not json at all")
  |> should.be_error
  Nil
}

pub fn decode_empty_string_test() -> Nil {
  wire.decode_message("")
  |> should.be_error
  Nil
}

pub fn decode_wrong_format_object_test() -> Nil {
  wire.decode_message("{\"topic\": \"room\"}")
  |> should.be_error
  Nil
}

pub fn decode_wrong_format_short_array_test() -> Nil {
  wire.decode_message("[1,2,3]")
  |> should.be_error
  Nil
}

pub fn encode_roundtrip_test() -> Nil {
  // Decode a message then re-encode it
  let original = "[\"j1\",\"r1\",\"room:lobby\",\"message\",\"hello\"]"
  let assert Ok(message) = wire.decode_message(original)

  let assert Ok(encoded) = wire.encode(message)
  encoded |> should.equal(original)
}

pub fn encode_with_object_payload_roundtrip_test() -> Nil {
  let original =
    "[null,\"ref1\",\"chat:general\",\"typing\",{\"user\":\"alice\"}]"
  let assert Ok(message) = wire.decode_message(original)

  let assert Ok(encoded) = wire.encode(message)
  encoded |> should.equal(original)
}

pub fn encode_rejects_unsupported_dynamic_payload_test() -> Nil {
  let message =
    codec.inbound(
      join_reference: option.None,
      reference: option.None,
      topic: "room:lobby",
      kind: codec.Event("unsupported"),
      payload: dynamic.bit_array(<<1:size(1)>>),
    )

  wire.encode(message) |> should.equal(Error(Nil))
}

pub fn encode_rejects_excessively_nested_payload_test() -> Nil {
  let nested_payload =
    string.repeat("[", 70) <> "null" <> string.repeat("]", 70)
  let assert Ok(payload) =
    json.parse(from: nested_payload, using: decode.dynamic)
  let message =
    codec.inbound(
      join_reference: option.None,
      reference: option.None,
      topic: "room:lobby",
      kind: codec.Event("nested"),
      payload: payload,
    )

  wire.encode(message) |> should.equal(Error(Nil))
}

pub fn reply_json_ok_test() -> Nil {
  let reply =
    wire.reply_json(
      option.Some("j1"),
      option.Some("ref1"),
      "room:lobby",
      codec.StatusOk,
      json.object([]),
    )

  text_frame(reply) |> string.contains("phx_reply") |> should.be_true
  text_frame(reply) |> string.contains("\"status\":\"ok\"") |> should.be_true
  text_frame(reply) |> string.contains("room:lobby") |> should.be_true
}

pub fn reply_json_error_test() -> Nil {
  let reply =
    wire.reply_json(
      option.None,
      option.Some("ref1"),
      "room:lobby",
      codec.StatusError,
      json.object([#("reason", json.string("unauthorized"))]),
    )

  text_frame(reply) |> string.contains("\"status\":\"error\"") |> should.be_true
  text_frame(reply) |> string.contains("unauthorized") |> should.be_true
}

pub fn push_message_test() -> Nil {
  let message = wire.push("room:lobby", "new_message", json.string("content"))

  text_frame(message) |> string.contains("room:lobby") |> should.be_true
  text_frame(message) |> string.contains("new_message") |> should.be_true
  // Push messages have null for join_ref and ref
  text_frame(message) |> string.starts_with("[null,null,") |> should.be_true
}

pub fn heartbeat_reply_test() -> Nil {
  let reply = wire.heartbeat_reply(option.Some("hb-123"))

  text_frame(reply) |> string.contains("phx_reply") |> should.be_true
  text_frame(reply) |> string.contains("phoenix") |> should.be_true
  text_frame(reply) |> string.contains("hb-123") |> should.be_true
  text_frame(reply) |> string.contains("\"status\":\"ok\"") |> should.be_true
}

pub fn format_decode_error_invalid_json_test() -> Nil {
  wire.format_decode_error(codec.InvalidJson("bad input"))
  |> string.contains("Invalid JSON")
  |> should.be_true
}

pub fn format_decode_error_invalid_format_test() -> Nil {
  wire.format_decode_error(codec.InvalidFormat("wrong structure"))
  |> string.contains("Invalid format")
  |> should.be_true
}

pub fn format_decode_error_missing_field_test() -> Nil {
  wire.format_decode_error(codec.MissingField("topic"))
  |> string.contains("Missing required field")
  |> should.be_true
}

// Public config builder and topic helper coverage
//
// The `with_*` builders are covered behaviorally where their limits are
// enforced (app_abuse_test, app_limits_test, app_heartbeat_test,
// topic_policy_test, connection_limit_test, and the transport handler tests),
// not by asserting that a setter stored its argument.

pub fn start_failure_description_is_public_test() -> Nil {
  beryl_error.from_actor_start_error(actor.InitTimeout)
  |> beryl_error.describe_start_failure
  |> string.is_empty
  |> should.be_false
}

pub fn start_failure_description_retains_abnormal_exit_reason_test() -> Nil {
  actor.InitExited(process.Abnormal(dynamic.string("worker exploded")))
  |> beryl_error.actor_start_error_to_start_failure
  |> beryl_error.describe_start_failure
  |> string.contains("worker exploded")
  |> should.be_true
}

pub fn start_failure_description_bounds_large_exit_reasons_test() -> Nil {
  let description =
    actor.InitExited(process.Abnormal(dynamic.string(string.repeat("x", 4096))))
    |> beryl_error.actor_start_error_to_start_failure
    |> beryl_error.describe_start_failure
  let prefix = "actor init exited: abnormal: "

  string.starts_with(description, prefix) |> should.be_true
  { string.length(description) <= string.length(prefix) + 512 }
  |> should.be_true
}

pub fn rescued_crash_description_preserves_exception_classes_test() -> Nil {
  rescue_description("error", "small")
  |> string.starts_with("error:")
  |> should.be_true
  rescue_description("exit", "small")
  |> string.starts_with("exit:")
  |> should.be_true
  rescue_description("throw", "small")
  |> string.starts_with("throw:")
  |> should.be_true
}

pub fn rescued_crash_description_preserves_unicode_test() -> Nil {
  let description = rescue_description("throw", "unicode")

  string.starts_with(description, "throw:") |> should.be_true
  string.contains(description, "å") |> should.be_true
  { string.length(description) <= 512 } |> should.be_true
}

pub fn crash_descriptions_bound_formatting_and_retained_memory_test() -> Nil {
  let rescued = rescue_description("error", "flat")
  { string.length(rescued) <= 512 } |> should.be_true
  { referenced_byte_size(rescued) <= 4096 } |> should.be_true

  let abnormal_exit = abnormal_exit_description("nested")
  { string.length(abnormal_exit) <= 512 } |> should.be_true
  { referenced_byte_size(abnormal_exit) <= 4096 } |> should.be_true
}

pub fn topic_namespace_test() -> Nil {
  topic.namespace("room:lobby") |> should.equal(Ok("room"))
  topic.namespace("doc:tenant:123") |> should.equal(Ok("doc"))
}

pub fn group_broadcast_delivers_to_members_and_reports_missing_group_test() -> Nil {
  let assert Ok(channels) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let assert Ok(groups) = group.start()
  let assert Ok(Nil) = group.create(groups, "team:eng")
  let assert Ok(Nil) = group.add(groups, "team:eng", "room:lobby")

  let member = app_test_helper.connect(channels, "member")
  app_test_helper.join_ok(
    channels,
    member,
    "member",
    "room:lobby",
    "jr-1",
    "r-1",
  )
  let outsider = app_test_helper.connect(channels, "outsider")
  app_test_helper.join_ok(
    channels,
    outsider,
    "outsider",
    "room:other",
    "jr-2",
    "r-2",
  )

  group.broadcast(
    groups,
    channels,
    "team:eng",
    "announce",
    json.string("hello"),
  )
  |> should.equal(Ok(Nil))
  app_test_helper.recv(member)
  |> should.equal("[null,null,\"room:lobby\",\"announce\",\"hello\"]")
  app_test_helper.recv_none(outsider)

  group.broadcast(groups, channels, "missing", "announce", json.object([]))
  |> should.equal(
    Error(group.GroupLookupFailed(group.GroupNotFound("missing"))),
  )
  app_test_helper.recv_none(member)
}

// ── Payload preview hardening ────────────────────────────────────────────────

pub fn payload_preview_metadata_is_bounded_test() -> Nil {
  let config =
    internal.LoggingConfig(
      level: log.Info,
      include_payloads: True,
      payload_preview_bytes: 5,
    )
  let long_text = "abcdefghij"

  internal.preview_metadata("frame_preview", long_text, config)
  |> should.equal([#("frame_preview", "abcde")])
}
