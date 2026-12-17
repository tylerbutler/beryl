import beryl/wire
import beryl/wire/codec
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{Some}
import gleam/result
import gleam/string

type Push {
  Text(dynamic.Dynamic)
  Binary(String)
}

/// Reuse Phoenix framing except for the widget's scoped outbound pushes.
pub fn new() -> codec.Codec {
  codec.new(
    decode_text: decode_text,
    encode_reply: fn(join_ref, ref, topic, status, payload) {
      Ok(wire.reply_json(join_ref, ref, topic, status, payload))
    },
    encode_push: encode_push,
    encode_heartbeat_reply: fn(ref) { Ok(wire.heartbeat_reply(ref)) },
  )
  |> codec.with_binary_decoder(wire.decode_binary_message)
  |> codec.with_close_encoder(fn(join_ref, topic) {
    Ok(wire.channel_close(join_ref, topic))
  })
  |> codec.with_error_encoder(fn(join_ref, topic) {
    Ok(wire.channel_error(join_ref, topic))
  })
}

fn decode_text(raw: String) -> Result(codec.Inbound, codec.DecodeError) {
  use frame <- result.try(wire.decode_message(raw))
  case
    codec.inbound_kind(frame),
    codec.inbound_topic(frame),
    codec.inbound_join_reference(frame)
  {
    codec.Join, "js_view", Some(join_ref) if join_ref != "" ->
      case string.byte_size(join_ref) <= 255 {
        True ->
          Ok(codec.inbound(
            join_reference: Some(join_ref),
            reference: codec.inbound_reference(frame),
            topic: "js_view",
            kind: codec.Join,
            payload: dynamic.properties([
              #(dynamic.string("join_ref"), dynamic.string(join_ref)),
              #(dynamic.string("params"), codec.inbound_payload(frame)),
            ]),
          ))
        False ->
          Error(codec.InvalidFormat("js_view join reference exceeds 255 bytes"))
      }
    codec.Join, "js_view", _ ->
      Error(codec.InvalidFormat("js_view join requires a join reference"))
    _, _, _ -> Ok(frame)
  }
}

/// Wrap a Livebook init payload for the fixture codec, not for the browser.
pub fn init(join_ref: String, ok: Bool, data: json.Json) -> json.Json {
  text(join_ref, json.array([ok], json.bool), data)
}

/// Signal that this example's fixture can no longer serve downloads.
pub fn unavailable(join_ref: String) -> json.Json {
  text(join_ref, json.array(["unavailable"], json.string), json.null())
}

fn text(join_ref: String, metadata: json.Json, data: json.Json) -> json.Json {
  json.object([
    #("join_ref", json.string(join_ref)),
    #(
      "text",
      json.object([
        #("root", json.preprocessed_array([metadata, data])),
      ]),
    ),
  ])
}

/// Wrap an annotated download so the JSON-only push can carry it to the codec.
pub fn download(
  join_ref: String,
  bytes: BitArray,
) -> Result(json.Json, codec.EncodeError) {
  case bytes {
    <<_:bytes>> -> {
      let metadata = bit_array.from_string("[[\"download_content\"],{}]")
      let length = bit_array.byte_size(metadata)
      let annotated = <<length:32, metadata:bits, bytes:bits>>
      Ok(
        json.object([
          #("join_ref", json.string(join_ref)),
          #("binary", json.string(bit_array.base64_encode(annotated, True))),
        ]),
      )
    }
    _ -> Error(codec.PayloadNotByteAligned)
  }
}

fn encode_push(
  topic: String,
  event: String,
  envelope: json.Json,
) -> Result(codec.Frame, codec.EncodeError) {
  let decoder = {
    use join_ref <- decode.field("join_ref", decode.string)
    use payload <- decode.then(
      decode.one_of(
        decode.field("text", decode.map(decode.dynamic, Text), decode.success),
        [
          decode.field(
            "binary",
            decode.map(decode.string, Binary),
            decode.success,
          ),
        ],
      ),
    )
    decode.success(#(join_ref, payload))
  }
  use #(join_ref, payload) <- result.try(
    json.parse(json.to_string(envelope), decoder)
    |> result.replace_error(codec.EncodingRejected("invalid widget push")),
  )
  case payload {
    Text(value) -> {
      use value <- result.try(
        wire.dynamic_to_json(value)
        |> result.replace_error(codec.EncodingRejected("invalid widget JSON")),
      )
      Ok(codec.TextFrame(
        json.preprocessed_array([
          json.string(join_ref),
          json.null(),
          json.string(topic),
          json.string(event),
          value,
        ])
        |> json.to_string,
      ))
    }
    Binary(encoded) -> {
      use data <- result.try(
        bit_array.base64_decode(encoded)
        |> result.replace_error(codec.EncodingRejected("invalid widget bytes")),
      )
      wire.binary_push(Some(join_ref), topic, event, data)
      |> result.map_error(wire.binary_encode_error_to_encode_error)
    }
  }
}
