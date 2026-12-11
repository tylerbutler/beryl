//// Phoenix V2 JSON text and binary wire protocol codec and frame helpers.
////
//// Text frames use the 5-element Phoenix JSON array format:
//// `[join_ref, ref, topic, event, payload]`.
////
//// Binary frames use the Phoenix V2 length-prefixed binary format for client
//// pushes and server push, reply, and broadcast messages.
////
//// Phoenix framing must be selected explicitly when constructing beryl:
////
//// ```gleam
//// beryl.config(wire.phoenix_codec())
//// ```

import beryl/wire/codec.{
  type Codec, type DecodeError, type Frame, type Inbound, type InboundKind,
  type ReplyStatus, Event, Heartbeat, InvalidFormat, InvalidJson, Join, Leave,
  StatusError, StatusOk, TextFrame,
}
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const expected_array_message =
  "array of 5 elements [join_ref, ref, topic, event, payload]"

const max_json_nesting_depth = 64

const max_decode_error_length = 256

/// Return the canonical Phoenix wire codec.
///
/// Pass this codec to `beryl.config`.
///
/// The codec handles JSON array framing on text frames and Phoenix V2
/// binary framing on binary frames (see `decode_binary_message`). Decoded
/// binary frames follow the normal inbound path, producing `Join` or
/// `Message` events according to their event name. The app receives a
/// `Binary` event only for an undecoded frame from a codec without a binary
/// decoder.
///
/// All outbound callbacks wrap the standalone text encoders in `Ok`, preserving
/// their frame bytes. Standalone helpers retain their original return types.
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import beryl/wire
///
/// let _app_config = beryl.config(wire.phoenix_codec())
/// ```
pub fn phoenix_codec() -> Codec {
  codec.new(
    decode_text: decode_message,
    encode_reply: fn(join_reference, reference, topic, status, response) {
      Ok(reply_json(join_reference, reference, topic, status, response))
    },
    encode_push: fn(topic, event, payload) { Ok(push(topic, event, payload)) },
    encode_heartbeat_reply: fn(reference) { Ok(heartbeat_reply(reference)) },
  )
  |> codec.with_close_encoder(fn(join_reference, topic) {
    Ok(channel_close(join_reference, topic))
  })
  |> codec.with_error_encoder(fn(join_reference, topic) {
    Ok(channel_error(join_reference, topic))
  })
  |> codec.with_binary_decoder(decode_binary_message)
}

/// Decodes a Phoenix V2 JSON text frame into an `Inbound` message.
///
/// Expects a 5-element JSON array `[join_ref, ref, topic, event, payload]`
/// where `join_ref` and `ref` are nullable strings and `topic` and `event` are
/// strings. Classifies `"phx_join"` as `Join`, `"phx_leave"` as `Leave`,
/// topic `"phoenix"` with event `"heartbeat"` as `Heartbeat`, and all other
/// pairs as `Event(event)`.
///
/// Rejects payloads nested deeper than 64 container levels with
/// `InvalidFormat("JSON nesting depth exceeded")`. Truncates formatted decode
/// error messages to at most 256 characters.
///
/// ## Examples
///
/// ```gleam
/// import beryl/wire
/// import beryl/wire/codec
///
/// let assert Ok(inbound) =
///   wire.decode_message("[\"1\",\"2\",\"room:lobby\",\"phx_join\",{}]")
///
/// codec.inbound_topic(inbound)
/// // -> "room:lobby"
///
/// codec.inbound_kind(inbound)
/// // -> codec.Join
/// ```
pub fn decode_message(json_string: String) -> Result(Inbound, DecodeError) {
  case json.parse(from: json_string, using: decode.dynamic) {
    Ok(value) -> decode_inbound_value(value)
    Error(json.UnexpectedEndOfInput) ->
      Error(InvalidJson("Unexpected end of input"))
    Error(json.UnexpectedByte(byte)) ->
      Error(InvalidJson("Unexpected byte: " <> byte))
    Error(json.UnexpectedSequence(sequence)) ->
      Error(InvalidJson("Unexpected sequence: " <> sequence))
    Error(json.UnableToDecode(_)) ->
      Error(InvalidFormat("Expected " <> expected_array_message))
  }
}

fn decode_inbound_value(value: Dynamic) -> Result(Inbound, DecodeError) {
  case inbound_decoder(value) {
    Ok(message) -> validate_inbound_depth(message)
    Error(errors) -> Error(InvalidFormat(format_decode_errors(errors)))
  }
}

fn inbound_decoder(
  value: Dynamic,
) -> Result(Inbound, List(decode.DecodeError)) {
  use items <- result.try(decode.run(value, decode.list(decode.dynamic)))
  case items {
    [join_reference, reference, topic, event, payload] ->
      inbound_fields_decoder(join_reference, reference, topic, event, payload)
    _ ->
      decode.run(
        value,
        decode.failure(
          codec.inbound(None, None, "", Event(""), dynamic.nil()),
          expected: expected_array_message,
        ),
      )
  }
}

fn inbound_fields_decoder(
  join_reference: Dynamic,
  reference: Dynamic,
  topic: Dynamic,
  event: Dynamic,
  payload: Dynamic,
) -> Result(Inbound, List(decode.DecodeError)) {
  let join_reference =
    decode_inbound_field(join_reference, decode.optional(decode.string), "0")
  let reference =
    decode_inbound_field(reference, decode.optional(decode.string), "1")
  let topic = decode_inbound_field(topic, decode.string, "2")
  let event = decode_inbound_field(event, decode.string, "3")
  case join_reference, reference, topic, event {
    Ok(join_reference), Ok(reference), Ok(topic), Ok(event) ->
      Ok(codec.inbound(
        join_reference: join_reference,
        reference: reference,
        topic: topic,
        kind: classify_phoenix_event(topic, event),
        payload: payload,
      ))
    _, _, _, _ ->
      Error(
        list.flatten([
          result.unwrap_error(join_reference, []),
          result.unwrap_error(reference, []),
          result.unwrap_error(topic, []),
          result.unwrap_error(event, []),
        ]),
      )
  }
}

fn decode_inbound_field(
  value: Dynamic,
  decoder: decode.Decoder(field),
  index: String,
) -> Result(field, List(decode.DecodeError)) {
  decode.run(
    value,
    decode.map_errors(decoder, fn(errors) {
      list.map(errors, fn(error) {
        decode.DecodeError(..error, path: [index, ..error.path])
      })
    }),
  )
}

fn format_decode_errors(errors: List(decode.DecodeError)) -> String {
  errors
  |> list.map(fn(error) {
    let decode.DecodeError(expected, found, path) = error
    "Expected " <> expected <> format_decode_path(path) <> ", found " <> found
  })
  |> string.join("; ")
  |> string.slice(0, max_decode_error_length)
}

fn format_decode_path(path: List(String)) -> String {
  case path {
    [] -> ""
    [index] -> " at index " <> index
    _ -> " at path " <> string.join(path, ".")
  }
}

fn validate_inbound_depth(message: Inbound) -> Result(Inbound, DecodeError) {
  use <- bool.guard(
    when: !within_json_depth(
      codec.inbound_payload(message),
      max_json_nesting_depth,
    ),
    return: Error(InvalidFormat("JSON nesting depth exceeded")),
  )
  Ok(message)
}

/// Encode an `Inbound` as a Phoenix wire JSON string.
///
/// Returns `Error(Nil)` when the payload contains a value JSON cannot
/// represent or exceeds the wire protocol's maximum JSON nesting depth.
/// Conversion failures are not replaced with JSON `null`: a successful
/// encoding preserves the payload.
pub fn encode(message: Inbound) -> Result(String, Nil) {
  use payload_json <- result.try(
    dynamic_to_json(codec.inbound_payload(message)),
  )
  let join_ref_json = option_to_json(codec.inbound_join_reference(message))
  let ref_json = option_to_json(codec.inbound_reference(message))
  let event = phoenix_event_name(codec.inbound_kind(message))

  Ok(
    json.to_string(
      json.preprocessed_array([
        join_ref_json,
        ref_json,
        json.string(codec.inbound_topic(message)),
        json.string(event),
        payload_json,
      ]),
    ),
  )
}

/// Classify a Phoenix event name into a structural kind.
///
/// `phx_join`/`phx_leave` are reserved event names on every topic, but
/// `heartbeat` is only special on the reserved `"phoenix"` topic — an
/// application is free to define its own `"heartbeat"` channel event, which
/// must reach the app's `update` as a `Message` event rather than refresh
/// the socket's liveness timer.
fn classify_phoenix_event(topic: String, event: String) -> InboundKind {
  case topic, event {
    _, "phx_join" -> Join
    _, "phx_leave" -> Leave
    "phoenix", "heartbeat" -> Heartbeat
    _, other -> Event(other)
  }
}

fn phoenix_event_name(kind: InboundKind) -> String {
  case kind {
    Join -> "phx_join"
    Leave -> "phx_leave"
    Heartbeat -> "heartbeat"
    Event(event) -> event
  }
}

/// Converts a JSON-compatible `Dynamic` value into `json.Json`.
///
/// Supports string-keyed maps (`Dict`), lists/arrays, strings, integers,
/// floats, booleans, and `Nil` (encoded as `null`), up to a maximum nesting
/// depth of `64`. Returns `Error(Nil)` for unsupported Erlang terms,
/// non-string map keys, or values exceeding the nesting limit.
pub fn dynamic_to_json(value: Dynamic) -> Result(json.Json, Nil) {
  dynamic_to_json_limited(value, max_json_nesting_depth)
}

fn dynamic_to_json_limited(
  value: Dynamic,
  remaining_depth: Int,
) -> Result(json.Json, Nil) {
  case dynamic.classify(value) {
    "Dict" -> {
      use <- bool.guard(when: remaining_depth <= 0, return: Error(Nil))
      dynamic_object_to_json(value, remaining_depth - 1)
    }
    "List" | "Array" -> dynamic_container_to_json(value, remaining_depth)
    "String" ->
      decode.run(value, decode.string)
      |> result.map(json.string)
      |> result.replace_error(Nil)
    "Int" ->
      decode.run(value, decode.int)
      |> result.map(json.int)
      |> result.replace_error(Nil)
    "Float" ->
      decode.run(value, decode.float)
      |> result.map(json.float)
      |> result.replace_error(Nil)
    "Bool" ->
      decode.run(value, decode.bool)
      |> result.map(json.bool)
      |> result.replace_error(Nil)
    "Nil" -> Ok(json.null())
    _ -> Error(Nil)
  }
}

fn dynamic_container_to_json(
  value: Dynamic,
  remaining_depth: Int,
) -> Result(json.Json, Nil) {
  use <- bool.guard(when: remaining_depth <= 0, return: Error(Nil))

  decode.run(value, decode.list(decode.dynamic))
  |> result.replace_error(Nil)
  |> result.try(fn(items) {
    items
    |> list.try_map(fn(item) {
      dynamic_to_json_limited(item, remaining_depth - 1)
    })
    |> result.map(json.preprocessed_array)
  })
}

fn dynamic_object_to_json(
  value: Dynamic,
  remaining_depth: Int,
) -> Result(json.Json, Nil) {
  use fields <- result.try(
    decode.run(value, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error(Nil),
  )
  fields
  |> dict.to_list
  |> list.try_map(fn(field) {
    use converted_value <- result.try(dynamic_to_json_limited(
      field.1,
      remaining_depth,
    ))
    Ok(#(field.0, converted_value))
  })
  |> result.map(json.object)
}

fn within_json_depth(value: Dynamic, remaining_depth: Int) -> Bool {
  case dynamic.classify(value) {
    "List" | "Array" ->
      remaining_depth > 0
      && {
        case
          decode.run(value, decode.list(decode.dynamic))
          |> result.replace_error(Nil)
        {
          Ok(items) ->
            list.all(items, fn(item) {
              within_json_depth(item, remaining_depth - 1)
            })
          Error(Nil) -> False
        }
      }
    "Dict" ->
      remaining_depth > 0 && within_object_depth(value, remaining_depth - 1)
    _ -> True
  }
}

// Reuse the checked library decoder without rebuilding the map.
@external(erlang, "gleam_stdlib", "dict")
fn dynamic_dict(value: Dynamic) -> Result(dict.Dict(Dynamic, Dynamic), Nil)

fn within_object_depth(value: Dynamic, remaining_depth: Int) -> Bool {
  case dynamic_dict(value) {
    Ok(fields) ->
      fields
      |> dict.values
      |> list.all(fn(nested) { within_json_depth(nested, remaining_depth) })
    Error(Nil) -> False
  }
}

/// Encodes a Phoenix V2 `phx_reply` JSON text frame.
///
/// Produces `[join_reference, reference, topic, "phx_reply",
/// {"status": "ok"|"error", "response": response}]`.
pub fn reply_json(
  join_reference: Option(String),
  reference: Option(String),
  topic: String,
  status: ReplyStatus,
  response: json.Json,
) -> Frame {
  let status_string = case status {
    StatusOk -> "ok"
    StatusError -> "error"
  }

  let payload =
    json.object([
      #("status", json.string(status_string)),
      #("response", response),
    ])

  TextFrame(
    json.to_string(
      json.preprocessed_array([
        option_to_json(join_reference),
        option_to_json(reference),
        json.string(topic),
        json.string("phx_reply"),
        payload,
      ]),
    ),
  )
}

/// Encodes a server-push Phoenix V2 JSON text frame:
/// `[null, null, topic, event, payload]`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/wire
/// import gleam/json
///
/// let _frame =
///   wire.push("room:lobby", "new_msg", json.object([#("body", json.string("hi"))]))
/// ```
pub fn push(topic: String, event: String, payload: json.Json) -> Frame {
  TextFrame(
    json.to_string(
      json.preprocessed_array([
        json.null(),
        json.null(),
        json.string(topic),
        json.string(event),
        payload,
      ]),
    ),
  )
}

/// Create a Phoenix `phx_close` frame for a normal channel termination.
///
/// Phoenix copies the channel's `join_ref` to the `ref` slot.
pub fn channel_close(join_reference: Option(String), topic: String) -> Frame {
  terminal_event(join_reference, topic, "phx_close")
}

/// Create a Phoenix `phx_error` frame for an abnormal channel termination.
///
/// Phoenix clients respond by scheduling an automatic rejoin.
pub fn channel_error(join_reference: Option(String), topic: String) -> Frame {
  terminal_event(join_reference, topic, "phx_error")
}

fn terminal_event(
  join_reference: Option(String),
  topic: String,
  event: String,
) -> Frame {
  let join_ref_json = option_to_json(join_reference)
  TextFrame(
    json.to_string(
      json.preprocessed_array([
        join_ref_json,
        join_ref_json,
        json.string(topic),
        json.string(event),
        json.object([]),
      ]),
    ),
  )
}

/// Encodes a Phoenix V2 heartbeat reply JSON text frame:
/// `[null, reference, "phoenix", "phx_reply", {"status": "ok", "response": {}}]`.
pub fn heartbeat_reply(reference: Option(String)) -> Frame {
  TextFrame(
    json.to_string(
      json.preprocessed_array([
        json.null(),
        option_to_json(reference),
        json.string("phoenix"),
        json.string("phx_reply"),
        json.object([
          #("status", json.string("ok")),
          #("response", json.object([])),
        ]),
      ]),
    ),
  )
}

fn option_to_json(value: Option(String)) -> json.Json {
  case value {
    None -> json.null()
    Some(text) -> json.string(text)
  }
}

// ── Phoenix V2 binary framing ───────────────────────────────────────────────
//
// Phoenix clients switch to a compact binary framing whenever a push payload
// is raw bytes (an ArrayBuffer in the JS client). Frames start with a kind
// byte, then u8 lengths for each metadata component, then the components,
// then the payload as the remaining bytes:
//
//   client push:      <<0, jr_len, ref_len, topic_len, event_len,
//                       jr, ref, topic, event, payload>>
//   server push:      <<0, jr_len, topic_len, event_len, jr, topic, event, payload>>
//   server reply:     <<1, jr_len, ref_len, topic_len, status_len,
//                       jr, ref, topic, status, payload>>
//   server broadcast: <<2, topic_len, event_len, topic, event, payload>>

const binary_push_kind = 0

const binary_reply_kind = 1

const binary_broadcast_kind = 2

const expected_binary_message = "Expected Phoenix V2 binary push frame"

/// Decode a Phoenix V2 binary push frame from a client into an `Inbound`.
///
/// The payload remains a `BitArray` wrapped in `Dynamic`. The decoded
/// frame follows normal event classification and reaches the app as a
/// `Join` or `Message` event rather than `Binary`. Decode the payload with
/// `gleam/dynamic/decode.bit_array` if needed. Zero-length `join_ref` and
/// `ref` components decode as `None`. Reserved protocol events use the same
/// classification as text frames.
pub fn decode_binary_message(data: BitArray) -> Result(Inbound, DecodeError) {
  case data {
    <<
      0,
      join_reference_size,
      reference_size,
      topic_size,
      event_size,
      join_reference:bytes-size(join_reference_size),
      reference:bytes-size(reference_size),
      topic:bytes-size(topic_size),
      event:bytes-size(event_size),
      payload:bytes,
    >> -> {
      use join_reference <- result.try(optional_utf8(join_reference, "join_ref"))
      use reference <- result.try(optional_utf8(reference, "ref"))
      use topic <- result.try(required_utf8(topic, "topic"))
      use event <- result.try(required_utf8(event, "event"))
      Ok(codec.inbound(
        join_reference: join_reference,
        reference: reference,
        topic: topic,
        kind: classify_phoenix_event(topic, event),
        payload: dynamic.bit_array(payload),
      ))
    }
    _ -> Error(InvalidFormat(expected_binary_message))
  }
}

fn optional_utf8(
  bytes: BitArray,
  name: String,
) -> Result(Option(String), DecodeError) {
  case bit_array.byte_size(bytes) {
    0 -> Ok(None)
    _ ->
      required_utf8(bytes, name)
      |> result.map(Some)
  }
}

fn required_utf8(bytes: BitArray, name: String) -> Result(String, DecodeError) {
  bit_array.to_string(bytes)
  |> result.replace_error(InvalidFormat(name <> " is not valid UTF-8"))
}

/// An error returned when encoding a Phoenix binary frame.
pub type BinaryEncodeError {
  /// A UTF-8 metadata component (`"join_ref"`, `"ref"`, `"topic"`, `"event"`,
  /// or `"status"`) exceeded the 255-byte `u8` length limit.
  MetadataTooLong(component: String, byte_size: Int)
  /// The binary `payload` bit array was not aligned to whole bytes.
  PayloadNotByteAligned
}

/// Adapt a standalone Phoenix binary encoding error for a codec callback.
///
/// Use with `result.map_error` when a custom codec calls `binary_push`,
/// `binary_reply`, or `binary_broadcast`. Component names and byte sizes are
/// preserved rather than flattened into a string.
pub fn binary_encode_error_to_encode_error(
  error: BinaryEncodeError,
) -> codec.EncodeError {
  case error {
    MetadataTooLong(component, byte_size) ->
      codec.MetadataTooLong(component, byte_size)
    PayloadNotByteAligned -> codec.PayloadNotByteAligned
  }
}

/// Encodes a Phoenix V2 server binary push frame (kind byte `0`):
/// `<<0, jr_len, topic_len, event_len, join_ref, topic, event, payload>>`.
///
/// Fails with `MetadataTooLong` if any UTF-8 metadata component exceeds 255
/// bytes, or `PayloadNotByteAligned` if `payload` has trailing non-byte bits.
pub fn binary_push(
  join_reference join_reference: Option(String),
  topic topic: String,
  event event: String,
  payload payload: BitArray,
) -> Result(Frame, BinaryEncodeError) {
  use #(join_reference_size, join_ref_bytes) <- result.try(u8_component(
    option.unwrap(join_reference, ""),
    "join_ref",
  ))
  use #(topic_size, topic) <- result.try(u8_component(topic, "topic"))
  use #(event_size, event) <- result.try(u8_component(event, "event"))
  use _ <- result.try(validate_binary_payload(payload))
  Ok(
    codec.BinaryFrame(<<
      binary_push_kind,
      join_reference_size,
      topic_size,
      event_size,
      join_ref_bytes:bits,
      topic:bits,
      event:bits,
      payload:bits,
    >>),
  )
}

/// Encodes a Phoenix V2 server binary reply frame (kind byte `1`):
/// `<<1, jr_len, ref_len, topic_len, status_len, join_ref, ref, topic, status,
/// payload>>`.
///
/// Encodes `StatusOk` as `"ok"` and `StatusError` as `"error"`. Fails with
/// `MetadataTooLong` if any UTF-8 metadata component exceeds 255 bytes, or
/// `PayloadNotByteAligned` if `payload` is not byte-aligned.
pub fn binary_reply(
  join_reference join_reference: Option(String),
  reference reference: Option(String),
  topic topic: String,
  status status: ReplyStatus,
  payload payload: BitArray,
) -> Result(Frame, BinaryEncodeError) {
  let status_string = case status {
    StatusOk -> "ok"
    StatusError -> "error"
  }
  use #(join_reference_size, join_ref_bytes) <- result.try(u8_component(
    option.unwrap(join_reference, ""),
    "join_ref",
  ))
  use #(reference_size, reference) <- result.try(u8_component(
    option.unwrap(reference, ""),
    "ref",
  ))
  use #(topic_size, topic) <- result.try(u8_component(topic, "topic"))
  use #(status_size, status) <- result.try(u8_component(status_string, "status"))
  use _ <- result.try(validate_binary_payload(payload))
  Ok(
    codec.BinaryFrame(<<
      binary_reply_kind,
      join_reference_size,
      reference_size,
      topic_size,
      status_size,
      join_ref_bytes:bits,
      reference:bits,
      topic:bits,
      status:bits,
      payload:bits,
    >>),
  )
}

/// Encodes a Phoenix V2 server binary broadcast frame (kind byte `2`):
/// `<<2, topic_len, event_len, topic, event, payload>>`.
///
/// Fails with `MetadataTooLong` if `topic` or `event` exceeds 255 UTF-8 bytes,
/// or `PayloadNotByteAligned` if `payload` is not byte-aligned.
///
/// ## Examples
///
/// ```gleam
/// import beryl/wire
///
/// let assert Ok(_frame) =
///   wire.binary_broadcast(
///     topic: "room:lobby",
///     event: "chunk",
///     payload: <<1, 2, 3>>,
///   )
/// ```
pub fn binary_broadcast(
  topic topic: String,
  event event: String,
  payload payload: BitArray,
) -> Result(Frame, BinaryEncodeError) {
  use #(topic_size, topic) <- result.try(u8_component(topic, "topic"))
  use #(event_size, event) <- result.try(u8_component(event, "event"))
  use _ <- result.try(validate_binary_payload(payload))
  Ok(
    codec.BinaryFrame(<<
      binary_broadcast_kind,
      topic_size,
      event_size,
      topic:bits,
      event:bits,
      payload:bits,
    >>),
  )
}

fn validate_binary_payload(
  payload: BitArray,
) -> Result(Nil, BinaryEncodeError) {
  case payload {
    <<_:bytes>> -> Ok(Nil)
    _ -> Error(PayloadNotByteAligned)
  }
}

fn u8_component(
  value: String,
  component: String,
) -> Result(#(Int, BitArray), BinaryEncodeError) {
  let bytes = bit_array.from_string(value)
  let size = bit_array.byte_size(bytes)
  case size <= 255 {
    True -> Ok(#(size, bytes))
    False -> Error(MetadataTooLong(component, size))
  }
}

/// Formats a `DecodeError` as a human-readable string.
///
/// Delegates to `beryl/wire/codec.format_decode_error`.
pub fn format_decode_error(error: DecodeError) -> String {
  codec.format_decode_error(error)
}
