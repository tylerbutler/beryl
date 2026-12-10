
import beryl/transport/server
import gleam/http/request.{type Request}
import gleeunit/should
import mist.{type Connection}

pub fn config_builders_instantiate_for_mist_test() -> Nil {
  let on_connect = fn(_request: Request(Connection)) -> Result(
    List(#(String, String)),
    server.ConnectError,
  ) {
    Ok([#("user", "user-123")])
  }

  let _typed_config: server.TransportConfig(Connection) =
    server.default_config("/socket")
    |> server.with_on_connect(fn(_request) { Error(server.ConnectRejected) })
    |> server.with_on_connect(on_connect)
    |> server.with_allowed_origins(["https://app.example.com"])
    |> server.with_allow_all_origins()

  should.be_true(True)
}

pub fn outbound_limits_builder_instantiate_for_mist_test() -> Nil {
  let assert Ok(_config) =
    server.default_config("/socket")
    |> server.with_outbound_limits(max_frames: 8, max_bytes: 4096)

  should.be_true(True)
}
