
import gleam/dynamic.{type Dynamic}
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import roost
import roost/frame

pub type Inbound {
  Inbound(
    join_reference: Option(String),
    ref: Option(String),
    topic: String,
    event: String,
    payload: Dynamic,
  )
}

pub fn decode(data: frame.WireData) -> Result(Inbound, frame.DecodeError) {
  use incoming <- result.try(roost.decode(data, frame.ClientToServer))
  case incoming {
    frame.Push(join_reference, ref, topic, event, payload) -> {
      let payload = case payload {
        frame.JsonPayload(value) -> value
        frame.BinaryPayload(value) -> dynamic.bit_array(value)
      }
      Ok(Inbound(join_reference, ref, topic, event, payload))
    }
    frame.Reply(..) | frame.Broadcast(..) ->
      Error(frame.InvalidFormat("Expected a client push"))
  }
}

pub fn encode(
  join_reference: Option(String),
  ref: Option(String),
  topic: String,
  event: String,
  payload: json.Json,
) -> Result(frame.WireData, frame.EncodeError) {
  roost.encode(
    frame.Push(join_reference, ref, topic, event, frame.JsonPayload(payload)),
    frame.ServerToClient,
  )
}

pub fn reply(
  join_reference: Option(String),
  ref: Option(String),
  topic: String,
  succeeded: Bool,
  payload: json.Json,
) -> Result(frame.WireData, frame.EncodeError) {
  let status = case succeeded {
    True -> frame.StatusOk
    False -> frame.StatusError
  }
  case ref {
    Some(ref) ->
      roost.encode(
        frame.Reply(
          join_reference,
          ref,
          topic,
          status,
          frame.JsonPayload(payload),
        ),
        frame.ServerToClient,
      )
    None ->
      encode(
        join_reference,
        None,
        topic,
        frame.reply_event,
        json.object([
          #(
            "status",
            json.string(case succeeded {
              True -> "ok"
              False -> "error"
            }),
          ),
          #("response", payload),
        ]),
      )
  }
}
