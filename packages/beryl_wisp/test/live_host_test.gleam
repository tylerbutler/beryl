import beryl
import beryl/snapshot
import beryl/transport
import beryl/transport/server
import beryl/wire
import beryl/wire/codec
import beryl_wisp
import ewe
import gleam/erlang/process
import gleam/http
import gleam/json
import gleam/option.{Some}
import gleam/otp/system
import gleam/result
import gleeunit/should
import gluegun
import gluegun/client
import gluegun/error
import gluegun/message
import gluegun/response
import gluegun/websocket
import mist
import test_helper
import wisp
import wisp/simulate
import wisp_ewe
import wisp_mist

const host = "127.0.0.1"

pub fn ewe_websocket_test() -> Nil {
  use sockets <- test_helper.with_app(test_helper.config())
  let assert Ok(listener) =
    router(sockets)
    |> wisp_ewe.handler(simulate.default_secret_key_base)
    |> ewe.new
    |> ewe.listening_random
    |> ewe.bind(to: host)
    |> ewe.quiet
    |> ewe.start
  let assert ewe.TcpSocketAddress(_, port) = listener.data
  check_host(sockets, port)
}

pub fn mist_websocket_test() -> Nil {
  use sockets <- test_helper.with_app(test_helper.config())
  let ready = process.new_subject()
  let assert Ok(_) =
    router(sockets)
    |> wisp_mist.handler(simulate.default_secret_key_base)
    |> mist.new
    |> mist.port(0)
    |> mist.bind(host)
    |> mist.after_start(fn(port, _, _) { process.send(ready, port) })
    |> mist.start
  let assert Ok(port) = process.receive(ready, 1000)
  check_host(sockets, port)

  let refused = connect(port, "/socket?fail_init=true")
  websocket.receive_app_frame(refused)
  |> should.equal(Ok(message.CloseWithReason(1000, <<>>)))
  let _ = websocket.close(refused)
  await_disconnect(sockets, 100)

  // Hold admission past Mist's 500 ms startup deadline. The worker must
  // still close the socket on admission timeout and free the only slot.
  let assert Ok(runtime) = transport.runtime_pid(sockets)
  system.suspend(runtime)
  let stalled = connect(port, "/socket")
  let outcome = websocket.receive_app_frame(stalled)
  system.resume(runtime)
  outcome |> should.equal(Ok(message.CloseWithReason(1000, <<>>)))
  let _ = websocket.close(stalled)
  await_disconnect(sockets, 100)
  let replacement = connect(port, "/socket")
  check_heartbeat(replacement)
  let assert Ok(Nil) = websocket.close(replacement)
  await_disconnect(sockets, 100)
}

fn router(sockets: beryl.Sockets) -> fn(wisp.Request) -> wisp.Response {
  let assert Ok(limited) =
    server.default_config("/limited") |> server.with_outbound_limits(1, 1)
  let fallback = fn(_) { wisp.response(418) }
  beryl_wisp.handler(
    sockets,
    server.default_config("/socket"),
    beryl_wisp.handler(sockets, limited, fallback),
  )
}

fn connect(port: Int, path: String) -> websocket.Socket {
  let assert Ok(timeout) = gluegun.milliseconds(1500)
  let assert Ok(socket) =
    websocket.connect(
      host:,
      port:,
      path:,
      options: websocket.options() |> websocket.with_timeout(timeout),
    )
  socket
}

fn check_host(sockets: beryl.Sockets, port: Int) -> Nil {
  let assert Ok(http_client) =
    gluegun.open(gluegun.connection_options(), host:, port:)
  let assert Ok(timeout) = gluegun.milliseconds(1500)
  let assert Ok(_) = gluegun.await_up(http_client, timeout)
  let assert Ok(ordinary) =
    gluegun.new_request(http.Get, "/socket") |> gluegun.send(http_client)
  response.status(ordinary) |> should.equal(418)

  // Keep this HTTP connection open after the incomplete handshake. A
  // reservation tied to its owner would block the sole slot on the listener.
  let assert Ok(rejected) =
    gluegun.new_request(http.Get, "/socket")
    |> client.with_header("connection", "Upgrade")
    |> client.with_header("upgrade", "websocket")
    |> client.with_header("sec-websocket-version", "13")
    |> gluegun.send(http_client)
  response.status(rejected) |> should.equal(400)
  let socket = connect(port, "/socket")
  let assert Ok(Nil) = gluegun.terminate(http_client)
  let assert Ok(Nil) = websocket.send_text(socket, test_helper.join)
  let assert codec.TextFrame(joined) =
    wire.reply_json(
      Some("2"),
      Some("2"),
      "room",
      codec.StatusOk,
      json.string("guest"),
    )
  websocket.receive_app_frame(socket) |> should.equal(Ok(message.Text(joined)))
  let assert Ok(Nil) = websocket.send_binary(socket, test_helper.binary_ping)
  websocket.receive_app_frame(socket)
  |> should.equal(Ok(message.Binary(test_helper.binary_pong)))
  let assert Ok(Nil) = beryl.broadcast(sockets, "room", "news", json.null())
  websocket.receive_app_frame(socket)
  |> should.equal(Ok(message.Binary(<<0, 0, 4, 4, "roomnews":utf8, 42>>)))
  let assert Ok(Nil) = websocket.close(socket)
  await_disconnect(sockets, 100)

  let limited = connect(port, "/limited")
  let assert Ok(Nil) = websocket.send_text(limited, test_helper.heartbeat)
  expect_close(limited)
  await_disconnect(sockets, 100)

  let replacement = connect(port, "/socket")
  check_heartbeat(replacement)
  let assert Ok(runtime) = transport.runtime_pid(sockets)
  process.kill(runtime)
  expect_close(replacement)
  await_disconnect(sockets, 100)
  let reconnected = connect(port, "/socket")
  check_heartbeat(reconnected)
  let assert Ok(Nil) = websocket.close(reconnected)
  await_disconnect(sockets, 100)
}

fn check_heartbeat(socket: websocket.Socket) -> Nil {
  let assert Ok(Nil) = websocket.send_text(socket, test_helper.heartbeat)
  let assert codec.TextFrame(pong) = wire.heartbeat_reply(Some("1"))
  websocket.receive_app_frame(socket) |> should.equal(Ok(message.Text(pong)))
}

fn expect_close(socket: websocket.Socket) -> Nil {
  case websocket.receive_app_frame(socket) {
    Ok(message.Close)
    | Ok(message.CloseWithReason(..))
    | Error(error.ConnectionDown(_)) -> Nil
    other -> other |> should.equal(Ok(message.Close))
  }
  let _ = websocket.close(socket)
  Nil
}

fn await_disconnect(sockets: beryl.Sockets, attempts: Int) -> Nil {
  case snapshot.get(sockets) |> result.map(snapshot.connected_sockets) {
    Ok(0) -> Nil
    _ if attempts > 0 -> {
      process.sleep(10)
      await_disconnect(sockets, attempts - 1)
    }
    _ -> panic as "Socket did not disconnect"
  }
}
