
import beryl/transport.{type Sockets}
import beryl/transport/server.{type ConnectionState, type SendRequest}
import ewe.{type Body, type Connection, type WebsocketConnection}
import gleam/erlang/process.{type Selector}
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/option.{None, Some}
import gleam/result

pub fn upgrade(
  request: Request(Connection),
  sockets: Sockets,
  config: server.TransportConfig(Connection),
  next: fn() -> Response(Body),
) -> Response(Body) {
  let request = case
    request.method == http.Connect
    && result.is_error(request.get_header(request, "host"))
  {
    True -> {
      // Ewe validates :authority and preserves brackets around IPv6 hosts.
      let authority = case request.port {
        Some(port) -> request.host <> ":" <> int.to_string(port)
        None -> request.host
      }
      request.set_header(request, "host", authority)
    }
    False -> request
  }
  let telemetry = transport.telemetry(sockets, transport.Ewe)
  server.upgrade(
    request: request,
    sockets: sockets,
    config: config,
    telemetry: telemetry,
    request_ip: request_ip,
    reject: reject,
    accept: fn(metadata, connection_permit) {
      do_upgrade(
        request,
        sockets,
        config,
        metadata,
        connection_permit,
        telemetry,
      )
    },
    next: next,
  )
}

fn reject(status: Int) -> Response(Body) {
  response.new(status)
  |> response.set_body(ewe.Empty)
}

fn request_ip(request: Request(Connection)) -> Result(String, Nil) {
  case ewe.get_client_info(request.body) {
    ewe.TcpSocketAddress(ip_address, _) ->
      Ok(ewe.ip_address_to_string(ip_address))
    ewe.UnixSocketAddress(_) -> Error(Nil)
  }
}

pub fn handler(
  sockets: Sockets,
  config: server.TransportConfig(Connection),
  http_fallback: fn(Request(Connection)) -> Response(Body),
) -> fn(Request(Connection)) -> Response(Body) {
  fn(request: Request(Connection)) {
    case
      request.method == http.Connect || server.is_websocket_request(request)
    {
      True -> upgrade(request, sockets, config, fn() { http_fallback(request) })
      False -> http_fallback(request)
    }
  }
}

fn do_upgrade(
  request: Request(Connection),
  sockets: Sockets,
  config: server.TransportConfig(Connection),
  connect_metadata: List(#(String, String)),
  connection_permit: transport.ConnectionPermit,
  telemetry: transport.Telemetry,
) -> Response(Body) {
  let seed = server.connect_seed(request, connect_metadata)
  let method = request.method
  ewe.websocket(
    request,
    on_init: fn(_connection, base_selector: Selector(SendRequest)) {
      // Extend the selector Ewe provides so the runtime can push outbound
      // frames to this connection's process as `ewe.UserMessage(SendRequest)`
      // messages.
      let owner = process.self()
      let #(state, selector) =
        server.init_connection(
          sockets: sockets,
          seed: seed,
          connection_permit: connection_permit,
          base_selector: base_selector,
          config: config,
          force_close: fn() { force_close(owner) },
          logger_name: "beryl_ewe",
          telemetry: telemetry,
          codec: None,
        )
      case method, server.admitted_runtime(state) {
        http.Connect, Some(runtime) -> watch_runtime(runtime, owner)
        _, _ -> Nil
      }
      #(state, selector)
    },
    handler: on_message,
    on_close: server.close_connection,
  )
}

type LifecycleExit {
  RuntimeExited
  ConnectionExited
}

fn watch_runtime(runtime: process.Pid, owner: process.Pid) -> Nil {
  // Ewe's pending-write receive cannot select the runtime's DOWN message.
  let _watcher =
    process.spawn_unlinked(fn() {
      let runtime_monitor = process.monitor(runtime)
      let owner_monitor = process.monitor(owner)
      let exited =
        process.new_selector()
        |> process.select_specific_monitor(runtime_monitor, fn(_) {
          RuntimeExited
        })
        |> process.select_specific_monitor(owner_monitor, fn(_) {
          ConnectionExited
        })
        |> process.selector_receive_forever
      process.demonitor_process(runtime_monitor)
      process.demonitor_process(owner_monitor)
      case exited {
        RuntimeExited -> process.kill(owner)
        ConnectionExited -> Nil
      }
    })
  Nil
}

fn force_close(owner: process.Pid) -> Result(Nil, server.ForceCloseError) {
  process.kill(owner)
  Ok(Nil)
}

fn on_message(
  connection: WebsocketConnection,
  state: ConnectionState,
  message: ewe.WebsocketMessage(SendRequest),
) -> ewe.Next(ConnectionState, SendRequest) {
  case message {
    ewe.TextFrame(text) -> resume(server.handle_text_frame(state, text))
    ewe.BinaryFrame(data) -> resume(server.handle_binary_frame(state, data))
    ewe.UserMessage(server.Close) -> ewe.stop()
    ewe.UserMessage(server.SendText(text, bytes)) ->
      resume(server.finish_outbound_write(
        state,
        bytes,
        ewe.send_text_frame(connection, text)
          |> result.map_error(fn(reason) {
            server.WriteFailed(ewe.send_error_to_string(reason))
          }),
      ))
    ewe.UserMessage(server.SendBinary(data, bytes)) ->
      resume(server.finish_outbound_write(
        state,
        bytes,
        ewe.send_binary_frame(connection, data)
          |> result.map_error(fn(reason) {
            server.WriteFailed(ewe.send_error_to_string(reason))
          }),
      ))
  }
}

fn resume(
  outcome: server.FrameDisposition,
) -> ewe.Next(ConnectionState, SendRequest) {
  case outcome {
    server.Continue(state) -> ewe.continue(state)
    server.Stop -> ewe.stop()
  }
}
