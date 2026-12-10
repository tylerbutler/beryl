
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}

pub type Frame {
  TextFrame(String)
  BinaryFrame(BitArray)
}

pub type InboundKind {
  Join
  Leave
  Heartbeat
  Event(String)
}

pub opaque type Inbound {
  Inbound(
    join_reference: Option(String),
    reference: Option(String),
    topic: String,
    kind: InboundKind,
    payload: Dynamic,
  )
}

pub fn inbound(
  join_reference join_reference: Option(String),
  reference reference: Option(String),
  topic topic: String,
  kind kind: InboundKind,
  payload payload: Dynamic,
) -> Inbound {
  Inbound(join_reference:, reference:, topic:, kind:, payload:)
}

pub fn inbound_join_reference(inbound: Inbound) -> Option(String) {
  inbound.join_reference
}

pub fn inbound_reference(inbound: Inbound) -> Option(String) {
  inbound.reference
}

pub fn inbound_topic(inbound: Inbound) -> String {
  inbound.topic
}

pub fn inbound_kind(inbound: Inbound) -> InboundKind {
  inbound.kind
}

pub fn inbound_payload(inbound: Inbound) -> Dynamic {
  inbound.payload
}

pub type DecodeError {
  InvalidJson(reason: String)
  InvalidFormat(reason: String)
  MissingField(name: String)
}

pub type EncodeError {
  MetadataTooLong(component: String, byte_size: Int)
  PayloadNotByteAligned
  EncodingRejected(reason: String)
}

pub fn format_encode_error(error: EncodeError) -> String {
  case error {
    MetadataTooLong(component, byte_size) ->
      "Metadata too long: "
      <> component
      <> " ("
      <> int.to_string(byte_size)
      <> " bytes)"
    PayloadNotByteAligned -> "Payload is not byte-aligned"
    EncodingRejected(reason) -> "Encoding rejected: " <> reason
  }
}

pub type ReplyStatus {
  StatusOk
  StatusError
}

pub fn format_decode_error(error: DecodeError) -> String {
  case error {
    InvalidJson(reason) -> "Invalid JSON: " <> reason
    InvalidFormat(reason) -> "Invalid format: " <> reason
    MissingField(name) -> "Missing required field: " <> name
  }
}

pub opaque type Codec {
  Codec(
    decode_text: fn(String) -> Result(Inbound, DecodeError),
    decode_binary: Option(fn(BitArray) -> Result(Inbound, DecodeError)),
    encode_reply: fn(
      Option(String),
      Option(String),
      String,
      ReplyStatus,
      json.Json,
    ) -> Result(Frame, EncodeError),
    encode_push: fn(String, String, json.Json) -> Result(Frame, EncodeError),
    encode_heartbeat_reply: fn(Option(String)) -> Result(Frame, EncodeError),
    encode_close: Option(
      fn(Option(String), String) -> Result(Frame, EncodeError),
    ),
    encode_error: Option(
      fn(Option(String), String) -> Result(Frame, EncodeError),
    ),
    topicless_events: Bool,
  )
}

pub fn new(
  decode_text decode_text: fn(String) -> Result(Inbound, DecodeError),
  encode_reply encode_reply: fn(
    Option(String),
    Option(String),
    String,
    ReplyStatus,
    json.Json,
  ) -> Result(Frame, EncodeError),
  encode_push encode_push: fn(String, String, json.Json) ->
    Result(Frame, EncodeError),
  encode_heartbeat_reply encode_heartbeat_reply: fn(Option(String)) ->
    Result(Frame, EncodeError),
) -> Codec {
  Codec(
    decode_text:,
    decode_binary: None,
    encode_reply:,
    encode_push:,
    encode_heartbeat_reply:,
    encode_close: None,
    encode_error: None,
    topicless_events: False,
  )
}

pub fn with_binary_decoder(
  codec: Codec,
  decode_binary: fn(BitArray) -> Result(Inbound, DecodeError),
) -> Codec {
  Codec(..codec, decode_binary: Some(decode_binary))
}

pub fn with_close_encoder(
  codec: Codec,
  encode_close: fn(Option(String), String) -> Result(Frame, EncodeError),
) -> Codec {
  Codec(..codec, encode_close: Some(encode_close))
}

pub fn with_error_encoder(
  codec: Codec,
  encode_error: fn(Option(String), String) -> Result(Frame, EncodeError),
) -> Codec {
  Codec(..codec, encode_error: Some(encode_error))
}

pub fn apply_decode_text(
  codec: Codec,
  text text: String,
) -> Result(Inbound, DecodeError) {
  codec.decode_text(text)
}

pub fn apply_decode_binary(
  codec: Codec,
  data data: BitArray,
) -> Option(Result(Inbound, DecodeError)) {
  case codec.decode_binary {
    Some(decode) -> Some(decode(data))
    None -> None
  }
}

pub fn apply_encode_reply(
  codec: Codec,
  join_reference join_reference: Option(String),
  reference reference: Option(String),
  topic topic: String,
  status status: ReplyStatus,
  response response: json.Json,
) -> Result(Frame, EncodeError) {
  codec.encode_reply(join_reference, reference, topic, status, response)
}

pub fn apply_encode_push(
  codec: Codec,
  topic topic: String,
  event event: String,
  payload payload: json.Json,
) -> Result(Frame, EncodeError) {
  codec.encode_push(topic, event, payload)
}

pub fn apply_encode_heartbeat_reply(
  codec: Codec,
  reference reference: Option(String),
) -> Result(Frame, EncodeError) {
  codec.encode_heartbeat_reply(reference)
}

pub fn apply_encode_close(
  codec: Codec,
  join_reference join_reference: Option(String),
  topic topic: String,
) -> Option(Result(Frame, EncodeError)) {
  case codec.encode_close {
    Some(encode) -> Some(encode(join_reference, topic))
    None -> None
  }
}

pub fn apply_encode_error(
  codec: Codec,
  join_reference join_reference: Option(String),
  topic topic: String,
) -> Option(Result(Frame, EncodeError)) {
  case codec.encode_error {
    Some(encode) -> Some(encode(join_reference, topic))
    None -> None
  }
}

@internal
pub fn decode_text(codec: Codec) -> fn(String) -> Result(Inbound, DecodeError) {
  codec.decode_text
}

@internal
pub fn decode_binary(
  codec: Codec,
) -> Option(fn(BitArray) -> Result(Inbound, DecodeError)) {
  codec.decode_binary
}

@internal
pub fn encode_reply(
  codec: Codec,
) -> fn(Option(String), Option(String), String, ReplyStatus, json.Json) ->
  Result(Frame, EncodeError) {
  codec.encode_reply
}

@internal
pub fn encode_push(
  codec: Codec,
) -> fn(String, String, json.Json) -> Result(Frame, EncodeError) {
  codec.encode_push
}

@internal
pub fn encode_heartbeat_reply(
  codec: Codec,
) -> fn(Option(String)) -> Result(Frame, EncodeError) {
  codec.encode_heartbeat_reply
}

@internal
pub fn encode_close(
  codec: Codec,
) -> Option(fn(Option(String), String) -> Result(Frame, EncodeError)) {
  codec.encode_close
}

pub fn with_topicless_events(codec: Codec) -> Codec {
  Codec(..codec, topicless_events: True)
}

pub fn uses_topicless_events(codec: Codec) -> Bool {
  codec.topicless_events
}

@internal
pub fn topicless_events(codec: Codec) -> Bool {
  codec.topicless_events
}

@internal
pub fn encode_error(
  codec: Codec,
) -> Option(fn(Option(String), String) -> Result(Frame, EncodeError)) {
  codec.encode_error
}
