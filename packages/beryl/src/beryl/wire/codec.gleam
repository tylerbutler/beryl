//// Wire codec abstraction for decoding inbound WebSocket frames and encoding
//// outbound protocol frames.
////
//// A `Codec` plugs the runtime into any over-the-wire framing. The
//// canonical implementation is `beryl/wire.phoenix_codec()`, which ships
//// the Phoenix array format (`[join_ref, ref, topic, event, payload]`).
////
//// To run beryl over your own framing, build a `Codec` with `new` and the
//// optional `with_*` builders, then pass it to `beryl.config(codec)`. The runtime decodes inbound frames and produces
//// outbound frames using the configured callbacks. Codec authors can exercise
//// those callbacks directly with the public `apply_*` functions.
////
//// All codecs must normalise inbound traffic to the `Inbound` type so
//// the runtime can stay framing-agnostic.
////
//// Outbound encoders return `Result(Frame, EncodeError)`. On failure the
//// runtime closes the affected socket with `socket.EncodingFailed`, stops
//// later effects, and releases pending reply references and resources.
//// Earlier effects are not rolled back. The runtime skips further encoders,
//// including terminal encoders, while completing cleanup. Direct `apply_*`
//// calls only return the configured callback's result; they do not close sockets.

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

/// Structural inbound message kind used for protocol dispatch.
pub type InboundKind {
  /// Request to join the message's topic.
  Join
  /// Request to leave the message's topic.
  Leave
  /// Connection keepalive heartbeat.
  Heartbeat
  /// A user-defined event; the wrapped `String` is the event name.
  Event(String)
}

/// A normalized inbound message.
///
/// `Inbound` is opaque: construct it with `inbound` and read it with the
/// `inbound_*` accessors. The hidden record lets beryl add fields with
/// defaults without breaking custom codecs.
pub opaque type Inbound {
  Inbound(
    join_reference: Option(String),
    reference: Option(String),
    topic: String,
    kind: InboundKind,
    payload: Dynamic,
  )
}

/// Construct a normalized inbound message.
///
/// - `join_reference`: optional client-side reference assigned at join time
///   (used by some Phoenix replies; codecs without this concept should
///   pass `None`)
/// - `reference`: optional per-message reference for reply correlation
/// - `topic`: subscription topic (e.g. `"room:lobby"`, `"doc:abc"`)
/// - `kind`: structural protocol event or user event
/// - `payload`: message body as a `Dynamic` for the app to decode
pub fn inbound(
  join_reference join_reference: Option(String),
  reference reference: Option(String),
  topic topic: String,
  kind kind: InboundKind,
  payload payload: Dynamic,
) -> Inbound {
  Inbound(join_reference:, reference:, topic:, kind:, payload:)
}

/// Return the inbound message's join-time client reference, if any.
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

/// Return the inbound message body for the app to decode.
pub fn inbound_payload(inbound: Inbound) -> Dynamic {
  inbound.payload
}

/// Errors returned when a codec cannot decode an inbound frame.
pub type DecodeError {
  /// The bytes were not valid JSON; `reason` describes the parse error.
  InvalidJson(reason: String)
  /// The message was valid JSON but did not match the expected framing;
  /// `reason` describes the mismatch.
  InvalidFormat(reason: String)
  /// A required field was absent; `name` is the missing field.
  MissingField(name: String)
}

/// Errors returned when a codec cannot encode an outbound frame.
pub type EncodeError {
  /// A wire metadata component exceeded the format's byte length limit.
  MetadataTooLong(component: String, byte_size: Int)
  /// A binary payload `BitArray` was not aligned to whole bytes.
  PayloadNotByteAligned
  /// The codec rejected the value for a codec-specific reason.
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
  /// The handler succeeded (`"ok"` in Phoenix framing).
  StatusOk
  /// The handler failed (`"error"` in Phoenix framing).
  StatusError
}

/// Format a `DecodeError` as human-readable text.
///
/// The runtime log messages and `wire.format_decode_error` use this text.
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

/// Build a codec without an inbound binary decoder.
///
/// - `decode_text`: decode raw inbound text into a normalized `Inbound`.
/// - `encode_reply`: encode a reply to a client message:
///   `(join_ref, ref, topic, status, response_payload)`.
/// - `encode_push`: encode a server-initiated push: `(topic, event, payload)`.
/// - `encode_heartbeat_reply`: encode a heartbeat reply for a given client `ref`.
///
/// The resulting codec has no binary decoder; binary WebSocket frames are
/// delivered to the app's `update` as a raw `Binary` event. Add a binary
/// decoder with `with_binary_decoder`.
///
/// Every outbound callback returns `Ok(frame)` or a structured `EncodeError`.
/// Callbacks should only encode values, not send frames or perform other side
/// effects. The runtime owns frame delivery and handles encoding failures.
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

/// Add a binary decoder to a codec.
///
/// When set, the decoder converts binary WebSocket frames to a normalized
/// `Inbound` via `decode_binary`. The app's `update` function does not receive
/// a raw `Binary` event.
pub fn with_binary_decoder(
  codec: Codec,
  decode_binary: fn(BitArray) -> Result(Inbound, DecodeError),
) -> Codec {
  Codec(..codec, decode_binary: Some(decode_binary))
}

/// Add a topic-close encoder to a codec.
///
/// When set, the runtime sends this frame when one of the client's topics
/// terminates gracefully (leave, server shutdown, heartbeat
/// eviction): `(join_ref, topic)`. Phoenix clients rely on `phx_close` to
/// leave the joined state instead of waiting out push timeouts.
///
/// Return `Ok(frame)` on success or `Error(encode_error)` on failure. Leaving
/// this callback unconfigured is different from a configured callback failing.
pub fn with_close_encoder(
  codec: Codec,
  encode_close: fn(Option(String), String) -> Result(Frame, EncodeError),
) -> Codec {
  Codec(..codec, encode_close: Some(encode_close))
}

/// Add a topic-error encoder to a codec.
///
/// When set, the runtime sends this frame when one of the client's topics
/// terminates abnormally (crashed or stopped with an error):
/// `(join_ref, topic)`. Phoenix clients rely on `phx_error` to schedule an
/// automatic rejoin.
///
/// Return `Ok(frame)` on success or `Error(encode_error)` on failure. Leaving
/// this callback unconfigured is different from a configured callback failing.
pub fn with_error_encoder(
  codec: Codec,
  encode_error: fn(Option(String), String) -> Result(Frame, EncodeError),
) -> Codec {
  Codec(..codec, encode_error: Some(encode_error))
}

/// Decode a text frame with a codec.
///
/// Codec authors can use this to test the decoder supplied to `new`.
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

/// Decode a binary frame with a codec, if it has a binary decoder.
///
/// Returns `None` when the codec has no decoder configured with
/// `with_binary_decoder`.
pub fn apply_decode_binary(
  codec: Codec,
  data data: BitArray,
) -> Option(Result(Inbound, DecodeError)) {
  case codec.decode_binary {
    Some(decode) -> Some(decode(data))
    None -> None
  }
}

/// Encode a reply with a codec.
///
/// Returns the callback's result unchanged; does not send a frame.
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

/// Encode a server-initiated push with a codec.
///
/// Returns the callback's result unchanged; does not send a frame.
pub fn apply_encode_push(
  codec: Codec,
  topic topic: String,
  event event: String,
  payload payload: json.Json,
) -> Result(Frame, EncodeError) {
  codec.encode_push(topic, event, payload)
}

/// Encode a heartbeat reply with a codec.
///
/// Returns the callback's result unchanged; does not send a frame.
pub fn apply_encode_heartbeat_reply(
  codec: Codec,
  reference reference: Option(String),
) -> Result(Frame, EncodeError) {
  codec.encode_heartbeat_reply(reference)
}

/// Encode a graceful topic close with a codec, if it has a close encoder.
///
/// Returns `None` when the codec has no encoder configured with
/// `with_close_encoder`. A configured encoder's failure is `Some(Error(error))`,
/// not `None`. Does not send a frame.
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

/// Encode an abnormal topic termination with a codec, if it has an error
/// encoder.
///
/// Returns `None` when the codec has no encoder configured with
/// `with_error_encoder`. A configured encoder's failure is `Some(Error(error))`,
/// not `None`. Does not send a frame.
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

/// Mark a codec's events as topicless.
///
/// Some framings, such as Socket.IO-style protocols, do not carry a per-frame
/// topic. When set, an inbound event whose topic is empty is routed to the
/// socket's single joined topic. The runtime drops it when the socket has
/// zero or multiple joins.
/// Topic-carrying codecs (like the Phoenix codec) must leave this off so
/// the runtime rejects empty-topic frames instead of inferring a topic.
pub fn with_topicless_events(codec: Codec) -> Codec {
  Codec(..codec, topicless_events: True)
}

/// Whether the codec routes events without an explicit topic.
///
/// Codec authors can use this to test `with_topicless_events`.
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
