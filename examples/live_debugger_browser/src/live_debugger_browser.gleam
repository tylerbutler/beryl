//// Loopback-only LiveDebugger browser-channel fixture.

import beryl
import beryl/channel
import beryl/pubsub
import beryl/transport/server
import beryl/wire
import beryl_ewe
import ewe.{type Body, type Connection}
import example_helper/static
import gleam/erlang/process
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/io
import gleam/json
import gleam/option.{None}
import gleam/otp/static_supervisor
import live_debugger_browser/bridge

const port = 8110

/// Run the fixture on the loopback interface.
pub fn main() -> Nil {
  let assert Ok(bus) = bridge.start_bus() as "could not start fixture PubSub"
  let assert Ok(debugger) = bridge.start_debugger(bus)
    as "could not start fixture debugger"
  let assert Ok(directory) = static.priv_static("live_debugger_browser")
    as "could not locate fixture assets"
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_max_connections(max_connections: 8)
    |> beryl.with_frame_rate(per_second: 10, burst: 10)
  let assert Ok(#(sockets, channels)) =
    channel.supervised(config, handlers: [bridge.handler(bus)])
  let listener =
    fn(http_request) {
      use <- beryl_ewe.upgrade(
        http_request,
        sockets,
        server.default_config("/client/websocket"),
      )
      handle_request(http_request, directory, bus, debugger)
    }
    |> ewe.new
    |> ewe.bind(to: "127.0.0.1")
    |> ewe.listening(on: port)
    |> ewe.supervised

  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForAll)
    |> static_supervisor.add(channels)
    |> static_supervisor.add(listener)
    |> static_supervisor.start()
  io.println("LiveDebugger browser fixture: http://127.0.0.1:8110")
  process.sleep_forever()
}

fn handle_request(
  http_request: Request(Connection),
  directory: String,
  bus: bridge.Bus,
  debugger: bridge.Debugger,
) -> Response(Body) {
  use <- static.serve_static(http_request, under: "/static/", from: directory)
  case http_request.method, request.path_segments(http_request) {
    http.Get, [] ->
      static.html_response(
        "<!doctype html><meta charset=utf-8><title>LiveDebugger browser fixture</title>"
        <> "<h1>LiveDebugger browser fixture</h1><p><a href=/browser-a>Browser A</a>"
        <> " | <a href=/browser-b>Browser B</a> | <a href=/debugger/receipts>Receipts</a></p>",
      )
    http.Get, ["vendor", "phoenix.mjs"] ->
      serve_file(http_request, "node_modules/phoenix/priv/static/phoenix.mjs")
    http.Get, ["debugger", "receipts"] ->
      case bridge.receipts(bus, debugger) {
        Ok(receipts) -> static.json_response(json.to_string(receipts))
        Error(error) -> text_response(503, error)
      }
    http.Get, [socket_id] ->
      case bridge.by_socket(socket_id) {
        Ok(_) -> serve_file(http_request, directory <> "/browser.html")
        Error(Nil) -> static.not_found()
      }
    http.Post, ["operator", "highlight", root_id] ->
      publish_highlight(http_request, bus, root_id)
    _, _ -> static.not_found()
  }
}

fn serve_file(
  http_request: Request(Connection),
  path: String,
) -> Response(Body) {
  case ewe.file(http_request.body, path, offset: None, limit: None) {
    Ok(body) ->
      response.new(200)
      |> response.set_header("content-type", static.mime_type_for(path))
      |> response.set_body(body)
    Error(_) -> text_response(500, "Fixture asset is unavailable")
  }
}

fn publish_highlight(
  http_request: Request(Connection),
  bus: bridge.Bus,
  root_id: String,
) -> Response(Body) {
  // A cross-origin HTML form cannot send this content type.
  case
    request.get_header(http_request, "content-type") == Ok("application/json")
  {
    False -> text_response(415, "Expected application/json")
    True ->
      case bridge.by_root(root_id) {
        Error(Nil) -> static.not_found()
        Ok(target) ->
          case bridge.highlight(bus, target) {
            Ok(Nil) -> response.new(204) |> response.set_body(ewe.Empty)
            Error(error) -> text_response(503, pubsub.describe_error(error))
          }
      }
  }
}

fn text_response(status: Int, message: String) -> Response(Body) {
  response.new(status)
  |> response.set_header("content-type", "text/plain; charset=utf-8")
  |> response.set_body(ewe.Text(message))
}
