import beryl/channel
import beryl/overload
import beryl/pubsub
import beryl/wire
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/json
import gleam/otp/actor
import gleam/result
import gleam/string

/// Both tenants use this same topic on the wire.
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
  State(
    can_write: Bool,
    preferences: Preferences,
    route: String,
    relay: process.Pid,
  )
}

type RelayMessage {
  WorkerDown
  Broadcast(pubsub.Message(json.Json))
}

/// Register the shared channel with a separate application PubSub scope.
pub fn handler(bus: pubsub.Pubsub(json.Json)) -> channel.Handler {
  channel.handler(topic, fn(context) {
    case context.seed.metadata {
      [#("tenant", tenant), #("principal", principal)] ->
        join(bus, context, tenant, permissions(principal))
      _ -> reject_join("unauthorized")
    }
  })
}

fn permissions(principal: String) -> Permissions {
  case principal {
    "writer" -> Permissions(read: True, write: True)
    "reader" -> Permissions(read: True, write: False)
    "write-only" -> Permissions(read: False, write: True)
    _ -> Permissions(read: False, write: False)
  }
}

fn join(
  bus: pubsub.Pubsub(json.Json),
  context: channel.JoinContext(pubsub.Message(json.Json)),
  tenant: String,
  permissions: Permissions,
) -> channel.JoinResult(State, pubsub.Message(json.Json)) {
  case permissions, decode.run(context.payload, join_config_decoder()) {
    Permissions(read: False, ..), _ -> reject_join("unauthorized")
    Permissions(read: True, ..), Ok(JoinConfig(False, _)) ->
      reject_join("private_required")
    Permissions(read: True, ..), Error(_) -> reject_join("invalid_config")
    Permissions(read: True, write: can_write), Ok(JoinConfig(True, preferences))
    -> {
      let route = "private:" <> tenant <> ":" <> context.topic
      case start_relay(bus, route, context.self) {
        Ok(relay) ->
          channel.accept(State(can_write:, preferences:, route:, relay:))
          |> channel.on_message(fn(state, message) {
            on_message(bus, state, message)
          })
          |> channel.on_info(fn(state, message: pubsub.Message(json.Json)) {
            channel.next(state, [channel.push(message.event, message.payload)])
          })
        Error(error) -> {
          io.println_error(
            "Private Broadcast subscription failed: " <> string.inspect(error),
          )
          reject_join("broadcast_unavailable")
        }
      }
    }
  }
}

fn reject_join(reason: String) -> channel.JoinResult(State, info) {
  channel.reject(json.object([#("reason", json.string(reason))]))
}

fn start_relay(
  bus: pubsub.Pubsub(json.Json),
  route: String,
  sender: channel.Sender(pubsub.Message(json.Json)),
) -> Result(process.Pid, actor.StartError) {
  let worker = process.self()
  actor.new_with_initialiser(1000, fn(_) {
    let monitor = process.monitor(worker)
    let subscriber = pubsub.subscriber(bus)
    use Nil <- result.try(
      pubsub.join(subscriber, route) |> result.map_error(pubsub.describe_error),
    )
    let selector =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(_) { WorkerDown })
      |> pubsub.selecting(subscriber, Broadcast)
    Ok(actor.initialised(False) |> actor.selecting(selector))
  })
  |> actor.on_message(fn(dropping, message) {
    case message {
      WorkerDown -> actor.stop()
      Broadcast(message) ->
        case channel.notify(sender, message), dropping {
          Ok(Nil), _ -> actor.continue(False)
          Error(overload.Closed), _ -> actor.stop()
          Error(_), True -> actor.continue(True)
          Error(error), False -> {
            io.println_error(
              "Private Broadcast push not queued: " <> overload.describe(error),
            )
            actor.continue(True)
          }
        }
    }
  })
  |> actor.start
  |> result.map(fn(relay) { relay.pid })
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

fn on_message(
  bus: pubsub.Pubsub(json.Json),
  state: State,
  message: channel.Message,
) -> channel.Next(State) {
  let actions = case message.event, state.can_write {
    "broadcast", False -> [reject_send(state, message, "unauthorized")]
    "broadcast", True ->
      case broadcast_payload(message.payload) {
        Error(Nil) -> [reject_send(state, message, "invalid_broadcast")]
        Ok(payload) ->
          case
            pubsub.broadcast_from(
              bus,
              state.relay,
              state.route,
              "broadcast",
              payload,
            )
          {
            Ok(Nil) -> {
              let reply = case state.preferences.ack {
                True -> channel.reply_ok(message.reply, json.object([]))
                False -> channel.discard_reply(message.reply)
              }
              case state.preferences.include_sender {
                True -> [channel.push("broadcast", payload), reply]
                False -> [reply]
              }
            }
            Error(error) -> {
              io.println_error(
                "Private Broadcast publish failed: "
                <> pubsub.describe_error(error),
              )
              [reject_send(state, message, "broadcast_unavailable")]
            }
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
