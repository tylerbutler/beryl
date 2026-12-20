import beryl
import beryl/socket
import beryl/transport/server
import beryl/wire
import beryl_wisp
import gleam/http
import gleeunit/should
import wisp
import wisp/simulate

pub fn fallback_preserves_http_and_other_routes_test() -> Nil {
  let assert Ok(#(sockets, _)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec()),
      init: fn(_) { #(Nil, []) },
      update: fn(model, _) { socket.Next(model, []) },
    )
  let config = server.default_config("/socket")
  let handler =
    beryl_wisp.handler(sockets, config, fn(request) {
      wisp.response(200) |> wisp.set_body(wisp.Text(request.path))
    })
  let ordinary = simulate.request(http.Get, "/socket")
  handler(ordinary).body |> should.equal(wisp.Text("/socket"))
  let other =
    simulate.request(http.Get, "/other")
    |> simulate.header("upgrade", "websocket")
  handler(other).body |> should.equal(wisp.Text("/other"))
  let connect = simulate.request(http.Connect, "/socket")
  beryl_wisp.upgrade(connect, sockets, config, wisp.not_found).status
  |> should.equal(404)
}
