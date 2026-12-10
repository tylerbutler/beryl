import beryl
import beryl/channel
import beryl/pubsub
import beryl/transport/server
import beryl/wire
import beryl_ewe
import ewe
import gleam/erlang/atom
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/result
import gleam/string
import supabase_private_broadcast/broadcast

type Tenant {
  Amber
  Indigo
}

/// Running fixture with an ephemeral loopback listener and fixed tenant scopes.
pub type Fixture {
  Fixture(
    port: Int,
    amber: pubsub.Pubsub(json.Json),
    indigo: pubsub.Pubsub(json.Json),
  )
}

/// Errors from starting the fixture.
pub type StartError {
  PubsubStartFailed(pubsub.PubsubError)
  ChannelConfigurationFailed(channel.ChildSpecificationError)
  SupervisorStartFailed(actor.StartError)
  ListenerAddressUnavailable
}

const socket_path = "/socket/websocket"

/// Start the same fixture used by the WebSocket tests.
pub fn main() -> Nil {
  let assert Ok(fixture) = start() as "private Broadcast fixture startup failed"
  io.println(
    "Private Broadcast fixture: ws://127.0.0.1:"
    <> int.to_string(fixture.port)
    <> socket_path
    <> "?vsn=2.0.0",
  )
  process.sleep_forever()
}

/// Start a linked supervisor for both tenant runtimes and the Ewe listener.
pub fn start() -> Result(Fixture, StartError) {
  use amber <- result.try(
    pubsub.config_with_scope("supabase_private_broadcast_amber")
    |> pubsub.start
    |> result.map_error(PubsubStartFailed),
  )
  use indigo <- result.try(
    pubsub.config_with_scope("supabase_private_broadcast_indigo")
    |> pubsub.start
    |> result.map_error(PubsubStartFailed),
  )
  let tenant_system = fn(scope) {
    beryl.config(wire.phoenix_codec())
    |> beryl.with_pubsub(scope)
    |> channel.supervised(handlers: [broadcast.handler()])
    |> result.map_error(ChannelConfigurationFailed)
  }
  use #(amber_sockets, amber_spec) <- result.try(tenant_system(amber))
  use #(indigo_sockets, indigo_spec) <- result.try(tenant_system(indigo))
  let address = process.new_subject()
  let listener =
    fn(request) { handle_request(request, amber_sockets, indigo_sockets) }
    |> ewe.new
    |> ewe.listening_random
    |> ewe.bind(to: "127.0.0.1")
    |> ewe.on_start(fn(_, started) { process.send(address, started) })
    |> ewe.supervised
  use root <- result.try(
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.add(amber_spec)
    |> static_supervisor.add(indigo_spec)
    |> static_supervisor.add(listener)
    |> static_supervisor.start
    |> result.map_error(SupervisorStartFailed),
  )
  case process.receive(address, 1000) {
    Ok(ewe.TcpSocketAddress(_, port)) -> Ok(Fixture(port:, amber:, indigo:))
    Ok(ewe.UnixSocketAddress(_)) | Error(Nil) -> {
      process.unlink(root.pid)
      process.send_abnormal_exit(root.pid, atom.create("shutdown"))
      Error(ListenerAddressUnavailable)
    }
  }
}

fn handle_request(
  request: request.Request(ewe.Connection),
  amber: beryl.Sockets,
  indigo: beryl.Sockets,
) -> response.Response(ewe.Body) {
  case request.path == socket_path && server.is_websocket_request(request) {
    False -> empty_response(404)
    True ->
      case authenticate(request) {
        Error(Nil) -> empty_response(403)
        Ok(#(tenant, principal)) -> {
          let sockets = case tenant {
            Amber -> amber
            Indigo -> indigo
          }
          let config =
            server.default_config(socket_path)
            |> server.with_on_connect(fn(_) { Ok([#("principal", principal)]) })
          beryl_ewe.upgrade(request, sockets, config, fn() {
            empty_response(404)
          })
        }
      }
  }
}

fn authenticate(
  request: request.Request(ewe.Connection),
) -> Result(#(Tenant, String), Nil) {
  let credentials =
    list.filter_map(request.headers, fn(header) {
      let #(key, value) = header
      case string.lowercase(key) {
        "authorization" -> Ok(value)
        _ -> Error(Nil)
      }
    })
  case credentials {
    ["Bearer demo-amber-writer"] -> Ok(#(Amber, "writer"))
    ["Bearer demo-amber-reader"] -> Ok(#(Amber, "reader"))
    ["Bearer demo-amber-write-only"] -> Ok(#(Amber, "write-only"))
    ["Bearer demo-indigo-writer"] -> Ok(#(Indigo, "writer"))
    _ -> Error(Nil)
  }
}

fn empty_response(status: Int) -> response.Response(ewe.Body) {
  response.new(status)
  |> response.set_body(ewe.Empty)
}
