import beryl/channel
import beryl/wire
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/result

/// The external topic is identical in both tenant runtimes.
pub const topic = "realtime:updates"

type Preferences {
  Preferences(ack: Bool, include_sender: Bool)
}

type JoinConfig {
  JoinConfig(private: Bool, broadcast: Preferences)
}

type Permissions {
  Permissions(read: Bool, write: Bool)
}

type State {
  State(can_write: Bool, preferences: Preferences)
}

/// Register the private fixture channel on one tenant's runtime.
pub fn handler() -> channel.Handler {
  channel.handler(topic, fn(context) {
    case
      permissions(context.seed.metadata),
      decode.run(context.payload, join_config_decoder())
    {
      Permissions(read: True, write: can_write),
        Ok(JoinConfig(True, preferences))
      ->
        channel.accept(State(can_write, preferences))
        |> channel.on_message(on_message)
      Permissions(read: False, ..), _ ->
        channel.reject(json.object([#("reason", json.string("unauthorized"))]))
      Permissions(read: True, ..), Ok(JoinConfig(False, _)) ->
        channel.reject(
          json.object([#("reason", json.string("private_required"))]),
        )
      Permissions(read: True, ..), Error(_) ->
        channel.reject(
          json.object([#("reason", json.string("invalid_config"))]),
        )
    }
  })
}

fn permissions(metadata: List(#(String, String))) -> Permissions {
  case metadata {
    [#("principal", "writer")] -> Permissions(read: True, write: True)
    [#("principal", "reader")] -> Permissions(read: True, write: False)
    [#("principal", "write-only")] -> Permissions(read: False, write: True)
    _ -> Permissions(read: False, write: False)
  }
}

fn join_config_decoder() -> decode.Decoder(JoinConfig) {
  let config = {
    use private <- decode.field("private", decode.bool)
    let broadcast = {
      use ack <- decode.optional_field("ack", False, decode.bool)
      use include_sender <- decode.optional_field("self", False, decode.bool)
      decode.success(Preferences(ack:, include_sender:))
    }
    use preferences <- decode.optional_field(
      "broadcast",
      Preferences(ack: False, include_sender: False),
      broadcast,
    )
    decode.success(JoinConfig(private:, broadcast: preferences))
  }
  use parsed <- decode.field("config", config)
  decode.success(parsed)
}

fn on_message(state: State, message: channel.Message) -> channel.Next(State) {
  let actions = case message.event, state.can_write {
    "broadcast", False -> [reject_send(state, message, "unauthorized")]
    "broadcast", True ->
      case broadcast_payload(message.payload) {
        Error(Nil) -> [reject_send(state, message, "invalid_broadcast")]
        Ok(payload) -> {
          let fan_out = case state.preferences.include_sender {
            True -> channel.broadcast("broadcast", payload)
            False -> channel.broadcast_from("broadcast", payload)
          }
          let reply = case state.preferences.ack {
            True -> channel.reply_ok(message.reply, json.object([]))
            False -> channel.discard_reply(message.reply)
          }
          [fan_out, reply]
        }
      }
    _, _ -> [reject_send(state, message, "unsupported_event")]
  }
  channel.next(state, actions)
}

fn reject_send(
  state: State,
  message: channel.Message,
  reason: String,
) -> channel.Action(channel.Active) {
  case state.preferences.ack {
    True ->
      channel.reply_error(
        message.reply,
        json.object([#("error", json.string(reason))]),
      )
    False -> channel.discard_reply(message.reply)
  }
}

fn broadcast_payload(value: Dynamic) -> Result(json.Json, Nil) {
  let decoder = {
    use kind <- decode.field("type", decode.string)
    use event <- decode.field("event", decode.string)
    use payload <- decode.field("payload", decode.dynamic)
    decode.success(#(kind, event, payload))
  }
  case decode.run(value, decoder) {
    Ok(#("broadcast", event, payload)) if event != "" -> {
      use payload <- result.try(wire.dynamic_to_json(payload))
      Ok(
        json.object([
          #("type", json.string("broadcast")),
          #("event", json.string(event)),
          #("payload", payload),
        ]),
      )
    }
    Ok(_) | Error(_) -> Error(Nil)
  }
}
