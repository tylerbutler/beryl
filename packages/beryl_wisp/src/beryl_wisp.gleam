//// Experimental WebSocket adapter for Wisp applications on Ewe and Mist.
////
//// Requires the WebSocket API from gleam-wisp/wisp#144.

import beryl/transport.{type Sockets}
import beryl/transport/server.{type ConnectionState, type SendRequest}
import gleam/bool
import gleam/erlang/process
import gleam/http
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import wisp
import wisp/websocket

/// Route HTTP/1.1 WebSocket upgrades to beryl. Pass other requests and
/// upgrades for other paths to the existing Wisp handler.
pub fn handler(
  sockets: Sockets,
  config: server.TransportConfig(wisp.Connection),
  http_fallback: fn(wisp.Request) -> wisp.Response,
) -> fn(wisp.Request) -> wisp.Response {
  server.handler(
    upgrade: fn(request, next) { upgrade(request, sockets, config, next) },
    http_fallback: http_fallback,
  )
}

/// Upgrade a request inside a Wisp router. Call `next` for a different path
/// or a method other than GET. Use `handler` to also filter ordinary HTTP.
/// For a matching GET, send the original handshake headers. Incomplete
/// handshakes return HTTP 400 after beryl admission.
///
/// Both beryl and Wisp must allow the origin. Wisp checks it after beryl's
/// `on_connect` callback. Wisp does not expose the TCP peer address, so
/// per-IP limits require a trusted `server.with_client_ip_extractor`.
/// Without one, those limits reject upgrades with HTTP 403.
pub fn upgrade(
  request: wisp.Request,
  sockets: Sockets,
  config: server.TransportConfig(wisp.Connection),
  next: fn() -> wisp.Response,
) -> wisp.Response {
  use <- bool.lazy_guard(when: request.method != http.Get, return: next)
  let telemetry = transport.telemetry(sockets, transport.Custom)
  server.upgrade(
    request:,
    sockets:,
    config:,
    telemetry:,
    request_ip: fn(_) { Error(Nil) },
    reject: wisp.response,
    accept: fn(metadata, permit) {
      use <- bool.lazy_guard(
        when: !has_handshake_headers(request),
        return: fn() { wisp.response(400) },
      )
      let seed = server.connect_seed(request, metadata)
      wisp.websocket(
        request,
        on_init: fn(_connection, selector) {
          // Wisp exposes no socket handle. Both hosts run this callback in
          // the dedicated WebSocket process, not the shared listener.
          let owner = process.self()
          server.init_connection(
            sockets:,
            seed:,
            connection_permit: permit,
            base_selector: selector,
            config:,
            force_close: fn() {
              process.kill(owner)
              Ok(Nil)
            },
            logger_name: "beryl_wisp",
            telemetry:,
            codec: None,
          )
        },
        handler: on_message,
        on_close: server.close_connection,
      )
    },
    next:,
  )
}

// Wisp returns 101 before the host checks the handshake. Reject incomplete
// upgrades here so server.upgrade releases the permit even on keep-alive.
fn has_handshake_headers(request: wisp.Request) -> Bool {
  let values = list.key_filter(request.headers, _)
  case
    values("upgrade"),
    values("sec-websocket-version"),
    values("sec-websocket-key")
  {
    [upgrade], ["13"], [key] if key != "" ->
      string.code_unit_size(upgrade) == string.code_unit_size("websocket")
      && string.lowercase(upgrade) == "websocket"
      && list.any(values("connection"), fn(value) {
        string.split(value, ",") |> list.any(is_upgrade_token)
      })
    _, _, _ -> False
  }
}

// HTTP optional whitespace is SP or HTAB, not Unicode whitespace.
fn is_upgrade_token(token: String) -> Bool {
  case
    token
    |> string.replace("\t", " ")
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
  {
    [word] -> string.lowercase(word) == "upgrade"
    _ -> False
  }
}

fn on_message(
  connection: websocket.Connection,
  state: ConnectionState,
  message: websocket.Message(SendRequest),
) -> websocket.Next(ConnectionState, SendRequest) {
  let outcome = case message {
    websocket.Text(text) -> server.handle_text_frame(state, text)
    websocket.Binary(data) -> server.handle_binary_frame(state, data)
    websocket.Custom(server.Close) -> server.Stop
    websocket.Custom(server.SendText(text, bytes)) ->
      server.finish_outbound_write(
        state,
        bytes,
        websocket.send_text(connection, text) |> result.map_error(write_error),
      )
    websocket.Custom(server.SendBinary(data, bytes)) ->
      server.finish_outbound_write(
        state,
        bytes,
        websocket.send_binary(connection, data) |> result.map_error(write_error),
      )
  }
  case outcome {
    server.Continue(state) -> websocket.continue(state)
    server.Stop -> websocket.stop()
  }
}

fn write_error(error: websocket.SendError) -> server.WriteError {
  case error {
    websocket.ConnectionClosed -> server.WriteFailed("Connection closed")
    websocket.SendFailed(_) -> server.WriteFailed("WebSocket send failed")
  }
}
