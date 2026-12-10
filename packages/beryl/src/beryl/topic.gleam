
import beryl_protocol
import gleam/bool
import gleam/list
import gleam/result
import gleam/string

pub type TopicPattern {
  Exact(String)
  Wildcard(prefix: String)
  SegmentWildcard(segments: List(String))
}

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

pub type ExtractError {
  NoWildcard
  TopicMismatch
  ExpectedOneWildcard(Int)
  EmptyNamespace
}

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

pub fn segments(topic: String) -> List(String) {
  string.split(topic, ":")
}

pub fn namespace(topic: String) -> Result(String, ExtractError) {
  use <- bool.guard(when: string.is_empty(topic), return: Error(EmptyNamespace))
  topic
  |> segments
  |> list.first
  |> result.replace_error(EmptyNamespace)
}

pub fn from_segments(parts: List(String)) -> String {
  string.join(parts, ":")
}

pub fn validate(topic: String) -> Result(String, TopicError) {
  beryl_protocol.validate_topic(topic)
  |> result.map_error(validation_error)
}

pub fn validate_pattern(pattern: String) -> Result(String, TopicError) {
  beryl_protocol.validate_pattern(pattern)
  |> result.map_error(validation_error)
}

pub fn validate_event(event: String) -> Result(String, TopicError) {
  beryl_protocol.validate_event(event)
  |> result.map_error(validation_error)
}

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

pub type TopicError {
  EmptyTopic
  InvalidFormat(String)
}
