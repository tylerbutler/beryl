//// WebSocket transport adapter connecting Ewe servers to beryl.
////
//// Delegates path matching, origin checks, protocol version validation,
//// connection limits, `on_connect` authorization, frame sizing, rate limiting,
//// and outbound write accounting to `beryl/transport/server`.
////
//// Supports both HTTP/1.1 WebSocket upgrades and HTTP/2 extended `CONNECT`
//// streams. For `CONNECT` requests without a `Host` header, populates `host`
//// from the request authority so origin checks evaluate the same authority.
//// For admitted `CONNECT` streams, spawns an unlinked watcher that terminates
//// the connection process if its runtime exits while a write is blocked.
//// Peer IP extraction supports TCP sockets and returns `Error(Nil)` for Unix
//// domain sockets.
////
//// It mirrors the `beryl_mist` package: the two transports expose the same
//// handler API, so an integrator can run beryl sockets on either web server
//// by choosing the matching transport package.
////
//// WebSocket compression is declined by default without rejecting the
//// handshake. Opt in with `server.with_compression(config)` only after
//// considering the memory and CPU cost of inflating untrusted messages.
//// beryl's inbound limit applies after message assembly and inflation, not
//// to transport buffering. Ewe's websocks dependency has separate frame,
//// message, and inflation limits; these are not a total memory guarantee.
////
//// Ewe is pinned to 9.0.0 because declining HTTP/1 compression requires a
//// narrow compatibility shim for its private cached upgrade layout.
//// Unknown layouts fail closed with HTTP 500 and admission rollback.
////
//// The default origin policy, `beryl/transport/origin.SameAuthority`,
//// compares host and explicit port, ignores scheme, and admits requests
//// without `Origin`. It does not normalize default ports or trust
//// forwarded-host headers. Use `server.with_allowed_origins` for exact
//// scheme/host/port matching; that policy rejects requests without `Origin`.
////
//// ## Example
////
//// ```gleam
//// import beryl
//// import beryl/transport/server
//// import beryl_ewe
//// import ewe
//// import gleam/http/response
////
//// pub fn start(sockets: beryl.Sockets) -> Nil {
////   let config = server.default_config("/socket/websocket")
////   let fallback = fn(_req) {
////     response.new(404)
////     |> response.set_body(ewe.Empty)
////   }
////
////   let assert Ok(_server) =
////     beryl_ewe.handler(sockets, config, fallback)
////     |> ewe.new()
////     |> ewe.listening(on: 4000)
////     |> ewe.start()
////   Nil
//// }
//// ```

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

/// Attempts to upgrade `request` into a beryl WebSocket connection on
/// `sockets` using `config`.
///
/// Calls `next` when `request.path` does not match the path configured in
/// `config`. Returns an empty HTTP error response (`ewe.Empty`) when origin,
/// protocol version, client IP, connection limit, or `on_connect` checks reject
/// the upgrade.
///
/// Path matching, origin policy, `?vsn` version negotiation, connection
/// limits (per-IP and per beryl system on the current node, rejected with
/// `429 Too Many Requests`), and the `on_connect` callback use the shared
/// admission pipeline. See `beryl/transport/server.upgrade` for the full
/// contract. Enforcement defaults to the real TCP peer IP; forwarded headers
/// are ignored. Use `server.with_client_ip_extractor` only with an explicit
/// trusted-proxy policy. With either per-IP control enabled, address failures
/// reject with 403 before admission. Without either control, an address is not
/// required.
///
/// For HTTP/2 `CONNECT` requests that omit the `host` header, populates `host`
/// from `request.host` (and `request.port` when present) before delegating to
/// `beryl/transport/server.upgrade`.
///
/// Compression is declined unless `server.with_compression` is enabled.
/// Authentication and connect metadata retain the original extension offers.
///
/// Each admitted HTTP/2 WebSocket monitors its captured beryl runtime outside
/// the frame handler. Failed admission uses the normal close path without
/// starting this watcher. If the admitted runtime exits, the stream worker is
/// killed even when a write is blocked by flow control. Ewe resets that stream
/// and discards its unsent buffered output without closing the shared HTTP/2
/// connection. This is runtime-exit cancellation, not a general write
/// deadline.
///
/// ## Examples
///
/// ```gleam
/// import beryl/transport/server
/// import beryl_ewe
/// import ewe
/// import gleam/http/response
///
/// let _route = fn(req) {
///   beryl_ewe.upgrade(
///     req,
///     sockets,
///     server.default_config("/socket/websocket"),
///     fn() {
///       response.new(404)
///       |> response.set_body(ewe.Empty)
///     },
///   )
/// }
/// ```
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

/// Build a combined request handler that serves both WebSocket upgrades and
/// regular HTTP from a single Ewe listener.
///
/// The returned function inspects and routes each request:
/// - It passes WebSocket upgrade and CONNECT requests for the socket path to
///   [`upgrade`](#upgrade), which also runs any `on_connect` callback.
///   Ewe validates the HTTP/1 handshake or HTTP/2 extended CONNECT protocol.
/// - It passes all other requests to `http_fallback`. This includes non-upgrade
///   requests and upgrades for a different path.
///
/// This removes the need to write an upgrade guard:
///
/// ## Examples
///
/// ```gleam
/// import beryl/transport/server
/// import beryl_ewe
/// import ewe
/// import gleam/http/response
///
/// let transport_config = server.default_config("/socket/websocket")
/// let http_fallback = fn(_req) {
///   response.new(404)
///   |> response.set_body(ewe.Empty)
/// }
///
/// let assert Ok(_started) =
///   beryl_ewe.handler(sockets, transport_config, http_fallback)
///   |> ewe.new()
///   |> ewe.listening(on: 4000)
///   |> ewe.start()
/// ```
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

/// Perform the actual WebSocket upgrade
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
  let negotiation_request = server.prepare_websocket_request(request, config)
  let connection = case server.compression_enabled(config) {
    True -> Ok(negotiation_request.body)
    False -> disable_cached_compression(negotiation_request.body)
  }
  let on_init = fn(_connection, base_selector: Selector(SendRequest)) {
    // Extend Ewe's selector so the runtime can send frames as user messages.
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
  }
  case connection {
    Error(Nil) -> reject(500)
    Ok(connection) ->
      ewe.websocket(
        request.set_body(negotiation_request, connection),
        on_init: on_init,
        handler: on_message,
        on_close: server.close_connection,
      )
  }
}

@external(erlang, "beryl_ewe_compression_ffi", "disable_cached_compression")
fn disable_cached_compression(connection: Connection) -> Result(Connection, Nil)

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

/// Handle incoming WebSocket messages.
///
/// Inbound frames run the shared size/rate/decode pipeline; outbound
/// `SendRequest`s from the runtime are written to the Ewe connection. Ewe
/// does not deliver a close message to the handler. Normal cleanup runs in
/// `on_close`; the connection limiter reclaims the slot after a forced exit.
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
