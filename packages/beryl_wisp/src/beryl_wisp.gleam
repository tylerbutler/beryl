//// Experimental WebSocket adapter for Wisp applications on Ewe and Mist.
////
//// Requires the WebSocket API from gleam-wisp/wisp#144.

import beryl/transport.{type Sockets}
import beryl/transport/server.{type ConnectionState, type SendRequest}
import gleam/bool
import gleam/erlang/process.{type Selector}
import gleam/http
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import wisp
import wisp/websocket

type Event {
  HandedOff
  Outbound(SendRequest)
}

type Init =
  fn() -> #(ConnectionState, Selector(SendRequest))

type State {
  Pending(
    handoff: process.Monitor,
    permit: transport.ConnectionPermit,
    init: Result(Init, Nil),
  )
  Active(ConnectionState)
}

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
      let request_owner = process.self()
      wisp.websocket(
        request,
        on_init: fn(_connection, selector) {
          let owner = process.self()
          use <- start_connection(request_owner, permit, selector)
          server.init_connection(
            sockets:,
            seed:,
            connection_permit: permit,
            base_selector: process.new_selector(),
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
        on_close: on_close,
      )
    },
    next:,
  )
}

fn start_connection(
  request_owner: process.Pid,
  permit: transport.ConnectionPermit,
  selector: Selector(Event),
  init: Init,
) -> #(State, Selector(Event)) {
  case process.self() == request_owner {
    True -> {
      let #(state, outbound) = init()
      #(Active(state), process.map_selector(outbound, Outbound))
    }
    False -> {
      // Mist transfers the TCP socket after its worker starts, then exits
      // the HTTP process. Bind before that exit, but run app init after
      // handoff, outside Mist's 500 ms startup timeout.
      let handoff = process.monitor(request_owner)
      let bound = transport.bind_connection_slot(permit)
      let selector =
        process.select_specific_monitor(selector, handoff, fn(down) {
          case down {
            process.ProcessDown(_, _, process.Normal) -> HandedOff
            process.ProcessDown(..) | process.PortDown(..) ->
              Outbound(server.Close)
          }
        })
      #(Pending(handoff, permit, result.replace(bound, init)), selector)
    }
  }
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
  state: State,
  message: websocket.Message(Event),
) -> websocket.Next(State, Event) {
  case state {
    Pending(handoff, _, init) -> {
      // A frame on the transferred socket can precede the HTTP owner's DOWN.
      process.demonitor_process(handoff)
      case init, message {
        Error(Nil), _ | _, websocket.Custom(Outbound(server.Close)) ->
          websocket.stop()
        Ok(init), _ -> {
          let #(state, selector) = init()
          activate(connection, state, selector, message)
        }
      }
    }
    Active(state) ->
      case handle_frame(connection, state, message) {
        server.Continue(state) -> websocket.continue(Active(state))
        server.Stop -> websocket.stop()
      }
  }
}

fn activate(
  connection: websocket.Connection,
  state: ConnectionState,
  selector: Selector(SendRequest),
  message: websocket.Message(Event),
) -> websocket.Next(State, Event) {
  let outcome = case server.admitted_runtime(state) {
    None -> server.Stop
    option.Some(_) -> handle_frame(connection, state, message)
  }
  case outcome {
    server.Continue(state) ->
      websocket.continue_with_selector(
        Active(state),
        process.map_selector(selector, Outbound),
      )
    server.Stop -> {
      // Wisp calls on_close with the previous (pending) state on stop.
      server.close_connection(state)
      websocket.stop()
    }
  }
}

fn on_close(state: State) -> Nil {
  case state {
    Pending(handoff, permit, _) -> {
      process.demonitor_process(handoff)
      transport.release_connection_slot(permit)
    }
    Active(state) -> server.close_connection(state)
  }
}

fn handle_frame(
  connection: websocket.Connection,
  state: ConnectionState,
  message: websocket.Message(Event),
) -> server.FrameDisposition {
  case message {
    websocket.Text(text) -> server.handle_text_frame(state, text)
    websocket.Binary(data) -> server.handle_binary_frame(state, data)
    websocket.Custom(HandedOff) -> server.Continue(state)
    websocket.Custom(Outbound(server.Close)) -> server.Stop
    websocket.Custom(Outbound(server.SendText(text, bytes))) ->
      server.finish_outbound_write(
        state,
        bytes,
        websocket.send_text(connection, text) |> result.map_error(write_error),
      )
    websocket.Custom(Outbound(server.SendBinary(data, bytes))) ->
      server.finish_outbound_write(
        state,
        bytes,
        websocket.send_binary(connection, data) |> result.map_error(write_error),
      )
  }
}

fn write_error(error: websocket.SendError) -> server.WriteError {
  case error {
    websocket.ConnectionClosed -> server.WriteFailed("Connection closed")
    websocket.SendFailed(_) -> server.WriteFailed("WebSocket send failed")
  }
}
