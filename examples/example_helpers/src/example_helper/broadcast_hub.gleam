
import beryl
import beryl/overload
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

pub opaque type Hub {
  Hub(subject: Subject(Message))
}

type Message {
  Bind(sockets: beryl.Sockets)
  Publish(topic: String, event: String, payload: Json)
}

type State {
  State(sockets: Option(beryl.Sockets))
}

pub fn start() -> Result(Hub, actor.StartError) {
  actor.new(State(sockets: None))
  |> actor.on_message(handle_message)
  |> actor.start
  |> result.map(fn(started) { Hub(subject: started.data) })
}

pub fn bind(hub: Hub, sockets: beryl.Sockets) -> Nil {
  process.send(hub.subject, Bind(sockets))
}

pub fn publish(hub: Hub, topic: String, event: String, payload: Json) -> Nil {
  process.send(hub.subject, Publish(topic:, event:, payload:))
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message, state.sockets {
    Bind(sockets), None | Bind(sockets), Some(_) ->
      actor.continue(State(sockets: Some(sockets)))

    Publish(topic, event, payload), Some(sockets) -> {
      case beryl.broadcast(sockets, topic, event, payload) {
        Ok(Nil) -> Nil
        Error(error) ->
          io.println_error(
            "[broadcast_hub] broadcast rejected: " <> overload.describe(error),
          )
      }
      actor.continue(state)
    }

    Publish(topic, event, _payload), None -> {
      // Only reachable if a channel ran before `bind`, which startup order
      // rules out — surface it rather than dropping it silently.
      io.println_error(
        "[broadcast_hub] dropped "
        <> event
        <> " for "
        <> topic
        <> ": hub is not bound to a socket system",
      )
      actor.continue(state)
    }
  }
}
