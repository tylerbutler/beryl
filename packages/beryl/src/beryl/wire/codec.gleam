//// Wire codec abstraction for decoding inbound WebSocket frames and encoding
//// outbound protocol frames.
////
//// Implement custom wire protocols by constructing a `Codec` with `new` and
//// optional `with_*` builders, or use `beryl/wire.phoenix_codec()` for the
//// built-in Phoenix V2 wire format.

import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}

/// An encoded WebSocket frame sent to or received from a transport.
pub type Frame {
  /// UTF-8 text WebSocket frame.
  TextFrame(String)
  /// Raw binary WebSocket frame.
  BinaryFrame(BitArray)
}

/// Classification of a decoded inbound client message.
pub type InboundKind {
  /// Request to join the message's topic.
  Join
  /// Request to leave the message's topic.
  Leave
  /// Connection keepalive heartbeat.
  Heartbeat
  /// Application event with the given event name.
  Event(String)
}

/// Opaque decoded inbound message returned by a codec's text or binary decoder.
///
/// Construct with `inbound` and inspect with `inbound_*` accessors.
pub opaque type Inbound {
  Inbound(
    join_reference: Option(String),
    reference: Option(String),
    topic: String,
    kind: InboundKind,
    payload: Dynamic,
  )
}

/// Constructs an `Inbound` message from its decoded wire components.
pub fn inbound(
  join_reference join_reference: Option(String),
  reference reference: Option(String),
  topic topic: String,
  kind kind: InboundKind,
  payload payload: Dynamic,
) -> Inbound {
  Inbound(join_reference:, reference:, topic:, kind:, payload:)
}

/// Returns the client's optional join reference for `inbound`.
pub fn inbound_join_reference(inbound: Inbound) -> Option(String) {
  inbound.join_reference
}

/// Returns the client's optional per-message reply reference for `inbound`.
pub fn inbound_reference(inbound: Inbound) -> Option(String) {
  inbound.reference
}

/// Returns the topic string decoded for `inbound`.
pub fn inbound_topic(inbound: Inbound) -> String {
  inbound.topic
}

/// Returns the `InboundKind` classification of `inbound`.
pub fn inbound_kind(inbound: Inbound) -> InboundKind {
  inbound.kind
}

/// Returns the raw `Dynamic` payload decoded for `inbound`.
pub fn inbound_payload(inbound: Inbound) -> Dynamic {
  inbound.payload
}

/// Errors returned when a codec cannot decode an inbound frame.
pub type DecodeError {
  /// The frame contained syntactically invalid JSON.
  InvalidJson(reason: String)
  /// The frame structure, types, UTF-8 encoding, or nesting depth was invalid.
  InvalidFormat(reason: String)
  /// A required wire field was absent.
  MissingField(name: String)
}

/// Errors returned when a codec cannot encode an outbound frame.
pub type EncodeError {
  /// A wire metadata component exceeded the format's byte length limit.
  MetadataTooLong(component: String, byte_size: Int)
  /// A binary payload `BitArray` was not aligned to whole bytes.
  PayloadNotByteAligned
  /// The codec rejected encoding for a protocol-specific reason.
  EncodingRejected(reason: String)
}

/// Formats an `EncodeError` as a human-readable string.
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

/// Status reported in an encoded protocol reply frame.
pub type ReplyStatus {
  /// The request succeeded.
  StatusOk
  /// The request failed or was rejected.
  StatusError
}

/// Formats a `DecodeError` as a human-readable string.
pub fn format_decode_error(error: DecodeError) -> String {
  case error {
    InvalidJson(reason) -> "Invalid JSON: " <> reason
    InvalidFormat(reason) -> "Invalid format: " <> reason
    MissingField(name) -> "Missing required field: " <> name
  }
}

/// Opaque wire codec bundling inbound frame decoders and outbound frame
/// encoders.
///
/// Build with `new` and configure optional capabilities with
/// `with_binary_decoder`, `with_close_encoder`, `with_error_encoder`, and
/// `with_topicless_events`.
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

/// Creates a `Codec` with the required text decoder and reply, push, and
/// heartbeat-reply encoders.
///
/// Binary decoding, channel close frames, channel error frames, and topicless
/// event resolution default to disabled until enabled with the `with_*`
/// builders.
///
/// ## Examples
///
/// ```gleam
/// import beryl/wire/codec
/// import gleam/dynamic
/// import gleam/json
/// import gleam/option.{None}
///
/// let _custom_codec =
///   codec.new(
///     decode_text: fn(text) {
///       Ok(codec.inbound(
///         join_reference: None,
///         reference: None,
///         topic: "",
///         kind: codec.Event("message"),
///         payload: dynamic.string(text),
///       ))
///     },
///     encode_reply: fn(_join_ref, _ref, _topic, _status, response) {
///       Ok(codec.TextFrame(json.to_string(response)))
///     },
///     encode_push: fn(_topic, _event, payload) {
///       Ok(codec.TextFrame(json.to_string(payload)))
///     },
///     encode_heartbeat_reply: fn(_ref) { Ok(codec.TextFrame("pong")) },
///   )
///   |> codec.with_topicless_events()
/// ```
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

/// Configures a binary frame decoder on `codec`.
///
/// When configured, inbound binary WebSocket frames are decoded into `Inbound`
/// protocol messages instead of being delivered directly as raw `Binary`
/// socket events.
pub fn with_binary_decoder(
  codec: Codec,
  decode_binary: fn(BitArray) -> Result(Inbound, DecodeError),
) -> Codec {
  Codec(..codec, decode_binary: Some(decode_binary))
}

/// Configures an encoder for terminal channel-close frames (such as
/// `phx_close`).
pub fn with_close_encoder(
  codec: Codec,
  encode_close: fn(Option(String), String) -> Result(Frame, EncodeError),
) -> Codec {
  Codec(..codec, encode_close: Some(encode_close))
}

/// Configures an encoder for terminal channel-error frames (such as
/// `phx_error`).
pub fn with_error_encoder(
  codec: Codec,
  encode_error: fn(Option(String), String) -> Result(Frame, EncodeError),
) -> Codec {
  Codec(..codec, encode_error: Some(encode_error))
}

/// Decodes a text WebSocket frame with `codec`'s text decoder.
///
/// ## Examples
///
/// ```gleam
/// import beryl/wire
/// import beryl/wire/codec
///
/// let assert Ok(decoded) =
///   codec.apply_decode_text(
///     wire.phoenix_codec(),
///     text: "[null,\"1\",\"phoenix\",\"heartbeat\",{}]",
///   )
/// codec.inbound_kind(decoded)
/// // -> codec.Heartbeat
/// ```
pub fn apply_decode_text(
  codec: Codec,
  text text: String,
) -> Result(Inbound, DecodeError) {
  codec.decode_text(text)
}

/// Decodes a binary WebSocket frame with `codec`'s binary decoder, returning
/// `None` if no binary decoder is configured.
pub fn apply_decode_binary(
  codec: Codec,
  data data: BitArray,
) -> Option(Result(Inbound, DecodeError)) {
  case codec.decode_binary {
    Some(decode) -> Some(decode(data))
    None -> None
  }
}

/// Encodes a reply frame with `codec`'s reply encoder.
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

/// Encodes a server-push event frame with `codec`'s push encoder.
pub fn apply_encode_push(
  codec: Codec,
  topic topic: String,
  event event: String,
  payload payload: json.Json,
) -> Result(Frame, EncodeError) {
  codec.encode_push(topic, event, payload)
}

/// Encodes a heartbeat reply frame with `codec`'s heartbeat-reply encoder.
pub fn apply_encode_heartbeat_reply(
  codec: Codec,
  reference reference: Option(String),
) -> Result(Frame, EncodeError) {
  codec.encode_heartbeat_reply(reference)
}

/// Encodes a terminal channel-close frame, returning `None` if no close
/// encoder is configured on `codec`.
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

/// Encodes a terminal channel-error frame, returning `None` if no error
/// encoder is configured on `codec`.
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

/// Returns the text-decoder callback stored in `codec`.
@internal
pub fn decode_text(codec: Codec) -> fn(String) -> Result(Inbound, DecodeError) {
  codec.decode_text
}

/// Returns the optional binary-decoder callback stored in `codec`.
@internal
pub fn decode_binary(
  codec: Codec,
) -> Option(fn(BitArray) -> Result(Inbound, DecodeError)) {
  codec.decode_binary
}

/// Returns the reply-encoder callback stored in `codec`.
@internal
pub fn encode_reply(
  codec: Codec,
) -> fn(Option(String), Option(String), String, ReplyStatus, json.Json) ->
  Result(Frame, EncodeError) {
  codec.encode_reply
}

/// Returns the push-encoder callback stored in `codec`.
@internal
pub fn encode_push(
  codec: Codec,
) -> fn(String, String, json.Json) -> Result(Frame, EncodeError) {
  codec.encode_push
}

/// Returns the heartbeat-reply encoder callback stored in `codec`.
@internal
pub fn encode_heartbeat_reply(
  codec: Codec,
) -> fn(Option(String)) -> Result(Frame, EncodeError) {
  codec.encode_heartbeat_reply
}

/// Returns the optional close-frame encoder callback stored in `codec`.
@internal
pub fn encode_close(
  codec: Codec,
) -> Option(fn(Option(String), String) -> Result(Frame, EncodeError)) {
  codec.encode_close
}

/// Enables topicless event routing on `codec`.
///
/// When enabled, an inbound event with an empty `""` topic resolves to the
/// connection's sole established channel.
pub fn with_topicless_events(codec: Codec) -> Codec {
  Codec(..codec, topicless_events: True)
}

/// Returns `True` if `codec` has topicless event routing enabled.
pub fn uses_topicless_events(codec: Codec) -> Bool {
  codec.topicless_events
}

/// Internal accessor returning whether topicless event routing is enabled.
@internal
pub fn topicless_events(codec: Codec) -> Bool {
  codec.topicless_events
}

/// Returns the optional error-frame encoder callback stored in `codec`.
@internal
pub fn encode_error(
  codec: Codec,
) -> Option(fn(Option(String), String) -> Result(Frame, EncodeError)) {
  codec.encode_error
}
