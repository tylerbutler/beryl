//// Topic pattern parsing, wildcard extraction, segment utilities, and
//// topic/event validation for beryl channels.
////
//// Topics are string identifiers that clients join (e.g., "room:lobby").
//// Patterns route topics to channel handlers or to branches of the app's
//// `update` function. A pattern can be exact, a prefix wildcard that ends in
//// "*", or a segment wildcard where "*" occupies a complete colon-delimited
//// segment.

import beryl_protocol
import gleam/bool
import gleam/list
import gleam/result
import gleam/string

/// Parsed representation of a topic pattern.
pub type TopicPattern {
  /// Matches only the exact topic string.
  Exact(String)
  /// Matches any topic starting with `prefix` (for example `"room:*"` parses
  /// to `Wildcard("room:")`, and `"*"` parses to `Wildcard("")`).
  Wildcard(prefix: String)
  /// Matches topics with the same number of `:`-delimited segments, where `"*"`
  /// segments match any single segment (for example `"org:*:room"` or
  /// `"org:*:*"`).
  SegmentWildcard(segments: List(String))
}

/// Parses a topic pattern string into a `TopicPattern`.
///
/// Rules:
/// - Patterns containing `"*"` as one or more whole `:`-delimited segments
///   (and no partial-segment `"*"` characters) become `SegmentWildcard` when
///   they either do not end with `"*"` or contain multiple `"*"` segments.
/// - Other patterns ending with a single trailing `"*"` become `Wildcard` with
///   the trailing `"*"` stripped.
/// - All remaining strings become `Exact`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/topic
///
/// topic.parse_pattern("room:lobby")
/// // -> topic.Exact("room:lobby")
///
/// topic.parse_pattern("room:*")
/// // -> topic.Wildcard("room:")
///
/// topic.parse_pattern("org:*:room")
/// // -> topic.SegmentWildcard(["org", "*", "room"])
/// ```
pub fn parse_pattern(pattern: String) -> TopicPattern {
  use <- bool.guard(
    when: should_parse_segment_wildcard(pattern),
    return: SegmentWildcard(segments(pattern)),
  )
  use <- bool.guard(
    when: !string.ends_with(pattern, "*")
      || string.contains(string.drop_end(pattern, 1), "*"),
    return: Exact(pattern),
  )
  Wildcard(string.drop_end(pattern, 1))
}

/// Returns `True` if `topic` matches `pattern`.
///
/// `Wildcard` matches any suffix after its prefix, including additional `:`
/// segments. `SegmentWildcard` requires an exact segment count match.
///
/// ## Examples
///
/// ```gleam
/// import beryl/topic
///
/// topic.matches(topic.parse_pattern("room:*"), "room:lobby")
/// // -> True
///
/// topic.matches(topic.parse_pattern("org:*:room"), "org:acme:room")
/// // -> True
///
/// topic.matches(topic.parse_pattern("org:*:room"), "org:acme:room:42")
/// // -> False
/// ```
pub fn matches(pattern: TopicPattern, topic: String) -> Bool {
  case pattern {
    Exact(exact_topic) -> exact_topic == topic
    Wildcard(prefix) -> string.starts_with(topic, prefix)
    SegmentWildcard(pattern_parts) ->
      segment_parts_match(pattern_parts, segments(topic))
  }
}

fn should_parse_segment_wildcard(pattern: String) -> Bool {
  let parts = segments(pattern)

  case has_full_wildcard_segment(parts) {
    False -> False
    True ->
      list.all(parts, fn(part) { part == "*" || !string.contains(part, "*") })
      && {
        !string.ends_with(pattern, "*") || wildcard_segment_count(parts) > 1
      }
  }
}

fn has_full_wildcard_segment(parts: List(String)) -> Bool {
  list.contains(parts, "*")
}

fn wildcard_segment_count(parts: List(String)) -> Int {
  parts
  |> list.filter(fn(part) { part == "*" })
  |> list.length
}

fn segment_parts_match(
  pattern_parts: List(String),
  topic_parts: List(String),
) -> Bool {
  case pattern_parts, topic_parts {
    [], [] -> True
    [pattern_part, ..pattern_rest], [topic_part, ..topic_rest]
      if pattern_part == "*" || pattern_part == topic_part
    -> segment_parts_match(pattern_rest, topic_rest)
    _, _ -> False
  }
}

/// Errors returned when extracting wildcards or a namespace from a topic.
pub type ExtractError {
  /// The pattern contains no wildcard segment or suffix to extract.
  NoWildcard
  /// The topic did not match the pattern.
  TopicMismatch
  /// `extract_id` matched a `SegmentWildcard` with more than one wildcard.
  /// Contains the number of captured wildcard values.
  ExpectedOneWildcard(Int)
  /// The topic string was empty when extracting a namespace.
  EmptyNamespace
}

/// Extracts the single wildcard value matched by `pattern` in `topic`.
///
/// For `Wildcard(prefix)`, returns the substring after `prefix`. For
/// `SegmentWildcard`, returns the captured segment when the pattern contains
/// exactly one `"*"` segment, `Error(NoWildcard)` when it contains none, or
/// `Error(ExpectedOneWildcard(count))` when it captures multiple values.
/// Returns `Error(NoWildcard)` for `Exact` patterns and `Error(TopicMismatch)`
/// when `topic` does not match.
///
/// ## Examples
///
/// ```gleam
/// import beryl/topic
///
/// topic.extract_id(topic.parse_pattern("room:*"), "room:42")
/// // -> Ok("42")
///
/// topic.extract_id(topic.parse_pattern("org:*:room:*"), "org:acme:room:42")
/// // -> Error(topic.ExpectedOneWildcard(2))
/// ```
pub fn extract_id(
  pattern: TopicPattern,
  topic: String,
) -> Result(String, ExtractError) {
  case pattern {
    Exact(_) -> Error(NoWildcard)
    Wildcard(prefix) -> {
      case string.starts_with(topic, prefix) {
        True -> Ok(string.remove_prefix(topic, prefix))
        False -> Error(TopicMismatch)
      }
    }
    SegmentWildcard(parts) -> {
      use <- bool.guard(
        when: !has_full_wildcard_segment(parts),
        return: Error(NoWildcard),
      )
      case extract_wildcards(pattern, topic) {
        Ok([id]) -> Ok(id)
        Ok(values) -> Error(ExpectedOneWildcard(list.length(values)))
        Error(error) -> Error(error)
      }
    }
  }
}

/// Extracts all wildcard values matched by `pattern` in `topic`, in order.
///
/// Returns `Ok([])` for a matching `Exact` pattern, `Ok([suffix])` for a
/// matching `Wildcard`, or the list of values corresponding to each `"*"`
/// segment for a matching `SegmentWildcard`. Returns `Error(TopicMismatch)`
/// when `topic` does not match.
///
/// ## Examples
///
/// ```gleam
/// import beryl/topic
///
/// topic.extract_wildcards(
///   topic.parse_pattern("org:*:room:*"),
///   "org:acme:room:42",
/// )
/// // -> Ok(["acme", "42"])
/// ```
pub fn extract_wildcards(
  pattern: TopicPattern,
  topic: String,
) -> Result(List(String), ExtractError) {
  case pattern {
    Exact(exact_topic) ->
      case exact_topic == topic {
        True -> Ok([])
        False -> Error(TopicMismatch)
      }

    Wildcard(prefix) ->
      case string.starts_with(topic, prefix) {
        True -> Ok([string.remove_prefix(topic, prefix)])
        False -> Error(TopicMismatch)
      }

    SegmentWildcard(pattern_parts) -> {
      let topic_parts = segments(topic)

      case segment_parts_match(pattern_parts, topic_parts) {
        False -> Error(TopicMismatch)
        True -> Ok(collect_wildcard_values(pattern_parts, topic_parts))
      }
    }
  }
}

fn collect_wildcard_values(
  pattern_parts: List(String),
  topic_parts: List(String),
) -> List(String) {
  list.zip(pattern_parts, topic_parts)
  |> list.filter_map(fn(pair) {
    case pair {
      #("*", value) -> Ok(value)
      _ -> Error(Nil)
    }
  })
}

/// Splits `topic` on `":"` into its segment list.
///
/// ## Examples
///
/// ```gleam
/// segments("room:lobby") // -> ["room", "lobby"]
/// segments("doc:tenant:123:ops") // -> ["doc", "tenant", "123", "ops"]
/// ```
pub fn segments(topic: String) -> List(String) {
  string.split(topic, ":")
}

/// Returns the first `":"`-delimited segment of `topic`, or
/// `Error(EmptyNamespace)` when `topic` is empty.
///
/// ## Examples
///
/// ```gleam
/// import beryl/topic
///
/// topic.namespace("room:lobby")
/// // -> Ok("room")
///
/// topic.namespace("")
/// // -> Error(topic.EmptyNamespace)
/// ```
pub fn namespace(topic: String) -> Result(String, ExtractError) {
  use <- bool.guard(when: string.is_empty(topic), return: Error(EmptyNamespace))
  topic
  |> segments
  |> list.first
  |> result.replace_error(EmptyNamespace)
}

/// Joins `parts` with `":"` to construct a topic string.
///
/// ## Examples
///
/// ```gleam
/// from_segments(["room", "lobby"]) // -> "room:lobby"
/// from_segments(["doc", "tenant", "123"]) // -> "doc:tenant:123"
/// ```
pub fn from_segments(parts: List(String)) -> String {
  string.join(parts, ":")
}

/// Validate a topic string.
///
/// A topic must:
/// - not be empty;
/// - not contain control characters (codepoints 0–31 or 127); and
/// - not start or end with `":"`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/topic
///
/// topic.validate("room:lobby")
/// // -> Ok("room:lobby")
///
/// topic.validate("")
/// // -> Error(topic.EmptyTopic)
/// ```
pub fn validate(topic: String) -> Result(String, TopicError) {
  beryl_protocol.validate_topic(topic)
  |> result.map_error(validation_error)
}

/// Validate a topic pattern string.
///
/// A pattern must:
/// - not be empty; and
/// - not contain control characters (codepoints 0–31 or 127).
///
/// The bare pattern `"*"` is valid: it parses to a catch-all wildcard that
/// matches every topic.
pub fn validate_pattern(pattern: String) -> Result(String, TopicError) {
  beryl_protocol.validate_pattern(pattern)
  |> result.map_error(validation_error)
}

/// Validate an event name.
///
/// An event name must:
/// - not be empty; and
/// - not contain control characters (codepoints 0–31 or 127).
pub fn validate_event(event: String) -> Result(String, TopicError) {
  beryl_protocol.validate_event(event)
  |> result.map_error(validation_error)
}

/// Escape control characters in a string for safe use in log metadata.
///
/// Replaces codepoints in the range 0–31 and 127 with `?` so that
/// client-supplied strings cannot inject additional fields into structured
/// log output.
@internal
pub fn sanitize_for_log(value: String) -> String {
  string.to_utf_codepoints(value)
  |> list.map(fn(codepoint) {
    let code = string.utf_codepoint_to_int(codepoint)
    case code < 32 || code >= 127 && code <= 159 {
      True -> "?"
      False -> string.from_utf_codepoints([codepoint])
    }
  })
  |> string.join("")
}

fn validation_error(error: beryl_protocol.ValidationError) -> TopicError {
  case error {
    beryl_protocol.EmptyTopic -> EmptyTopic
    beryl_protocol.InvalidFormat(message) -> InvalidFormat(message)
  }
}

/// Errors returned when validating a topic or topic pattern.
///
/// The variants are exhaustive; match each error explicitly. Adding a
/// variant affects API compatibility and requires updating exhaustive matches.
pub type TopicError {
  /// The topic or pattern was an empty string.
  EmptyTopic
  /// The topic, pattern, or event was malformed; the wrapped `String`
  /// describes the problem (e.g. leading/trailing `:` or control characters).
  InvalidFormat(String)
}
