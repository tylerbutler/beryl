import beryl
import beryl/socket
import beryl/wire
import beryl/wire/codec
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor
import gleam/result
import gleeunit/should

pub const heartbeat = "[null,\"1\",\"phoenix\",\"heartbeat\",{}]"

pub const join = "[\"2\",\"2\",\"room\",\"phx_join\",{}]"

pub const binary_ping = <<0, 1, 0, 4, 4, "2roomping":utf8, 42>>

pub const binary_pong = <<0, 0, 4, 4, "roompong":utf8, 42>>

/// Use Phoenix framing with a binary encoder for server pushes.
pub fn config() -> beryl.Config {
  let phoenix = wire.phoenix_codec()
  codec.new(
    decode_text: wire.decode_message,
    encode_reply: codec.encode_reply(phoenix),
    encode_push: fn(topic, event, _) {
      wire.binary_push(None, topic, event, <<42>>)
      |> result.map_error(wire.binary_encode_error_to_encode_error)
    },
    encode_heartbeat_reply: codec.encode_heartbeat_reply(phoenix),
  )
  |> codec.with_binary_decoder(wire.decode_binary_message)
  |> beryl.config
  |> beryl.with_max_connections(1)
}

/// Run the fixture in a private owner. Wisp's simulator runs `on_init`
/// in its caller, which can be killed by beryl's force-close callback.
pub fn with_app(config: beryl.Config, run: fn(beryl.Sockets) -> Nil) -> Nil {
  let ready = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      let start = process.new_subject()
      process.send(ready, start)
      let assert Ok(Nil) = process.receive(start, 1000)
      let assert Ok(#(sockets, specification)) =
        beryl.supervised(
          config,
          init: fn(info) {
            case list.key_find(info.seed.query, "fail_init") {
              Ok("true") -> panic as "App refused initialization"
              _ -> Nil
            }
            #(
              list.key_find(info.seed.metadata, "user")
                |> result.unwrap("guest"),
              [],
            )
          },
          update: update,
        )
      let assert Ok(_) =
        static_supervisor.new(static_supervisor.OneForOne)
        |> static_supervisor.add(specification)
        |> static_supervisor.start
      run(sockets)
      beryl.stop(sockets) |> should.equal(Ok(Nil))
    })
  let monitor = process.monitor(owner)
  let assert Ok(start) = process.receive(ready, 1000)
  process.send(start, Nil)
  let result =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(10_000)
  case result {
    Error(Nil) -> {
      process.kill(owner)
      process.demonitor_process(monitor)
      panic as "Wisp fixture timed out"
    }
    Ok(down) ->
      down |> should.equal(process.ProcessDown(monitor, owner, process.Normal))
  }
}

fn update(user: String, input: socket.Input(Nil)) -> socket.Next(String) {
  case input {
    socket.Join(_, _, reference) ->
      socket.Next(user, [socket.AcceptJoin(reference, Some(json.string(user)))])
    socket.Message(topic, "ping", payload, _) -> {
      let assert Ok(<<42>>) = decode.run(payload, decode.bit_array)
      socket.Next(user, [socket.Push(topic, "pong", json.null())])
    }
    socket.Message(..)
    | socket.Closed(..)
    | socket.Info(_)
    | socket.Binary(..) -> socket.Next(user, [])
  }
}
