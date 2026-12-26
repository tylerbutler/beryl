import beryl
import beryl/channel
import beryl/presence
import beryl/pubsub
import beryl/transport/server
import beryl/wire
import beryl_ewe
import ewe
import example_helper/static
import gleam/erlang/process
import gleam/io
import gleam/otp/static_supervisor
import lustre_presence/auth
import lustre_presence/dashboard
import lustre_presence/router

pub fn main() -> Nil {
  let secret = auth.new_secret()
  let assert Ok(static_directory) = static.priv_static("lustre_presence")
  let #(presence_handle, presence_specification) =
    presence.default_config("lustre_presence")
    |> presence.with_pubsub(pubsub.config_with_scope("lustre_presence_sync"))
    |> presence.supervised
  let assert Ok(#(channels, channels_specification)) =
    channel.supervised(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_presence_handle(presence_handle)
        |> beryl.with_frame_rate(per_second: 20, burst: 40)
        |> beryl.with_message_rate(per_second: 10, burst: 20)
        |> beryl.with_join_rate(per_second: 2, burst: 4)
        |> beryl.with_connection_rate_per_ip(per_second: 5, burst: 10)
        |> beryl.with_max_connections_per_ip(20)
        |> beryl.with_max_connections(200),
      handlers: [dashboard.channel()],
    )
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.add(presence_specification)
    |> static_supervisor.add(channels_specification)
    |> static_supervisor.start()

  let router_context = router.Context(secret:, static_directory:)
  let transport_config =
    server.default_config("/socket/websocket")
    |> server.with_on_connect(fn(http_request) {
      case auth.authenticate_request(http_request, secret) {
        Ok(user) -> Ok(auth.metadata(user))
        Error(Nil) -> Error(server.ConnectRejected)
      }
    })

  let assert Ok(_) =
    fn(http_request) {
      use <- beryl_ewe.upgrade(http_request, channels, transport_config)
      router.handle_request(http_request, router_context)
    }
    |> ewe.new
    |> ewe.listening(on: 8002)
    |> ewe.bind(to: "localhost")
    |> ewe.start

  io.println("beryl Lustre presence example")
  io.println("Open http://localhost:8002")
  process.sleep_forever()
}
