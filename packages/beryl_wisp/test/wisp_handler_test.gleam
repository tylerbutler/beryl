import beryl
import beryl/transport/server
import beryl/wire
import beryl/wire/codec
import beryl_wisp
import gleam/http
import gleam/http/request
import gleam/json
import gleam/option.{Some}
import gleeunit/should
import test_helper
import wisp
import wisp/simulate
import wisp/websocket

pub fn fallback_preserves_http_and_other_routes_test() -> Nil {
  use sockets <- test_helper.with_app(test_helper.config())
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

fn handshake(path: String) -> wisp.Request {
  simulate.request(http.Get, path)
  |> simulate.header("upgrade", "WebSocket")
  |> simulate.header("connection", "Upgrade")
  |> simulate.header("sec-websocket-version", "13")
  |> simulate.header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
}

pub fn incomplete_handshakes_release_the_pending_slot_test() -> Nil {
  use sockets <- test_helper.with_app(test_helper.config())
  let handler =
    beryl_wisp.handler(sockets, server.default_config("/socket"), fn(_) {
      wisp.not_found()
    })
  let valid = handshake("/socket")
  handler(request.set_header(valid, "connection", "keep-alive")).status
  |> should.equal(400)
  handler(request.set_header(valid, "connection", "\u{a0}Upgrade")).status
  |> should.equal(400)
  handler(request.set_header(valid, "sec-websocket-version", "12")).status
  |> should.equal(400)
  handler(request.prepend_header(valid, "sec-websocket-key", "duplicate")).status
  |> should.equal(400)
  let assert Ok(client) =
    valid
    |> request.set_header("connection", "keep-alive, \tUpgrade")
    |> handler
    |> simulate.websocket
  simulate.close(client) |> simulate.is_closed |> should.be_true
}

pub fn both_origin_policies_must_pass_and_refusals_release_capacity_test() -> Nil {
  use sockets <- test_helper.with_app(test_helper.config())
  let origin = "https://other.example.com"
  let request = handshake("/socket") |> simulate.header("origin", origin)
  let allowed =
    wisp.set_websocket_origins(request, websocket.SameOriginAnd([origin]))
  let config = server.default_config("/socket")
  let listed = config |> server.with_allowed_origins([origin])
  beryl_wisp.upgrade(allowed, sockets, config, wisp.not_found).status
  |> should.equal(403)
  beryl_wisp.upgrade(request, sockets, listed, wisp.not_found).status
  |> should.equal(403)
  let response = beryl_wisp.upgrade(allowed, sockets, listed, wisp.not_found)
  let assert Ok(client) = simulate.websocket(response)
  beryl_wisp.upgrade(allowed, sockets, listed, wisp.not_found).status
  |> should.equal(429)
  simulate.close(client) |> simulate.is_closed |> should.be_true
  let assert Ok(reconnected) =
    beryl_wisp.upgrade(allowed, sockets, listed, wisp.not_found)
    |> simulate.websocket
  let _closed = simulate.close(reconnected)
  Nil
}

pub fn per_ip_limits_require_an_explicit_extractor_test() -> Nil {
  use sockets <- test_helper.with_app(
    test_helper.config() |> beryl.with_max_connections_per_ip(1),
  )
  let request =
    handshake("/socket") |> simulate.header("x-forwarded-for", "192.0.2.1")
  let config = server.default_config("/socket")
  beryl_wisp.upgrade(request, sockets, config, wisp.not_found).status
  |> should.equal(403)
  let trusted =
    server.with_client_ip_extractor(config, fn(_, peer) {
      peer |> should.equal(Error(Nil))
      Ok("192.0.2.2")
    })
  let assert Ok(client) =
    beryl_wisp.upgrade(request, sockets, trusted, wisp.not_found)
    |> simulate.websocket
  simulate.close(client) |> simulate.is_closed |> should.be_true
}

pub fn recovered_connect_crash_does_not_hold_a_slot_test() -> Nil {
  use sockets <- test_helper.with_app(test_helper.config())
  let config = server.default_config("/socket")
  let broken = server.with_on_connect(config, fn(_) { panic as "auth failed" })
  let request = handshake("/socket")
  wisp.rescue_crashes(fn() {
    beryl_wisp.upgrade(request, sockets, broken, wisp.not_found)
  }).status
  |> should.equal(500)
  let assert Ok(client) =
    beryl_wisp.upgrade(request, sockets, config, wisp.not_found)
    |> simulate.websocket
  simulate.close(client) |> simulate.is_closed |> should.be_true
}

pub fn handshake_metadata_and_bidirectional_frames_test() -> Nil {
  use sockets <- test_helper.with_app(test_helper.config())
  let assert Ok(config) =
    server.default_config("/socket")
    |> server.with_on_connect(fn(request) {
      case request.query {
        Some("vsn=2.0.0") | Some("vsn=9.0.0") -> Ok([#("user", "alice")])
        _ -> Error(server.ConnectRejected)
      }
    })
    |> server.with_outbound_limits(1, 1024)
  let handler = beryl_wisp.handler(sockets, config, fn(_) { wisp.not_found() })
  handler(handshake("/socket?vsn=9.0.0")).status |> should.equal(403)
  handler(handshake("/socket")).status |> should.equal(403)
  let assert Ok(client) =
    handler(handshake("/socket?vsn=2.0.0")) |> simulate.websocket
  let assert Ok(client) =
    simulate.send_text(client, test_helper.heartbeat)
    |> simulate.receive_message(1000)
  let assert Ok(client) =
    simulate.send_text(client, test_helper.join)
    |> simulate.receive_message(1000)
  let assert Ok(client) =
    simulate.send_binary(client, test_helper.binary_ping)
    |> simulate.receive_message(1000)
  let assert codec.TextFrame(pong) = wire.heartbeat_reply(Some("1"))
  let assert codec.TextFrame(joined) =
    wire.reply_json(
      Some("2"),
      Some("2"),
      "room",
      codec.StatusOk,
      json.string("alice"),
    )
  simulate.sent_frames(client)
  |> should.equal([
    simulate.TextFrame(pong),
    simulate.TextFrame(joined),
    simulate.BinaryFrame(test_helper.binary_pong),
  ])
  simulate.close(client) |> simulate.is_closed |> should.be_true
}
