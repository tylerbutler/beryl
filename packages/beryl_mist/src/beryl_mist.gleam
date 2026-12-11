//// WebSocket transport adapter connecting Mist servers to beryl.
////
//// Delegates path matching, origin checks, protocol version validation,
//// connection limits, `on_connect` authorization, frame sizing, rate limiting,
//// and outbound write accounting to `beryl/transport/server`. Closes the
//// underlying Glisten socket on runtime-initiated force close and extracts
//// peer IP addresses from `mist.get_connection_info`.
////
//// Compression is declined by default. `server.with_compression` explicitly
//// allows negotiation, accepting unbounded inflation in Mist 6.0.3 /
//// gramps 6.0.1 before beryl's inbound size check. Neither that check nor
//// disabling compression bounds streamed or fragmented transport buffering.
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
//// import beryl_mist
//// import gleam/bytes_tree
//// import gleam/http/response
//// import mist
////
//// pub fn start(sockets: beryl.Sockets) -> Nil {
////   let config = server.default_config("/socket/websocket")
////   let fallback = fn(_req) {
////     response.new(404)
////     |> response.set_body(mist.Bytes(bytes_tree.new()))
////   }
////
////   let assert Ok(_server) =
////     beryl_mist.handler(sockets, config, fallback)
////     |> mist.new()
////     |> mist.port(4000)
////     |> mist.start()
////   Nil
//// }
//// ```

import beryl/transport.{type Sockets}
import beryl/transport/server.{type ConnectionState, type SendRequest}
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/option.{None, Some}
import gleam/result
import glisten/socket as glisten_socket
import glisten/transport as glisten_transport
import mist.{type Connection, type ResponseData, type WebsocketConnection}

/// Attempts to upgrade `request` into a beryl WebSocket connection on
/// `sockets` using `config`.
///
/// Calls `next` when `request.path` does not match the path configured in
/// `config`. Returns an empty HTTP error response (`mist.Bytes` with an empty
/// body) when origin, protocol version, client IP, connection limit, or
/// `on_connect` checks reject the upgrade.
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
/// ## Examples
///
/// ```gleam
/// import beryl/transport/server
/// import beryl_mist
/// import gleam/bytes_tree
/// import gleam/http/response
/// import mist
///
/// let _route = fn(req) {
///   beryl_mist.upgrade(
///     req,
///     sockets,
///     server.default_config("/socket/websocket"),
///     fn() {
///       response.new(404)
///       |> response.set_body(mist.Bytes(bytes_tree.new()))
///     },
///   )
/// }
/// ```
pub fn upgrade(
  request: Request(Connection),
  sockets: Sockets,
  config: server.TransportConfig(Connection),
  next: fn() -> Response(ResponseData),
) -> Response(ResponseData) {
  let telemetry = transport.telemetry(sockets, transport.Mist)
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

fn reject(status: Int) -> Response(ResponseData) {
  response.new(status)
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

fn request_ip(request: Request(Connection)) -> Result(String, Nil) {
  mist.get_connection_info(request.body)
  |> result.map(fn(info) { mist.ip_address_to_string(info.ip_address) })
}

/// Build a combined request handler that serves both WebSocket upgrades and
/// regular HTTP from a single Mist listener.
///
/// The returned function inspects and routes each request:
/// - It passes WebSocket upgrade requests for the configured socket path to
///   [`upgrade`](#upgrade), which also runs any `on_connect` callback.
/// - It passes all other requests to `http_fallback`. This includes non-upgrade
///   requests and upgrades for a different path.
///
/// This removes the need to write an upgrade guard:
///
/// ## Examples
///
/// ```gleam
/// import beryl/transport/server
/// import beryl_mist
/// import gleam/bytes_tree
/// import gleam/http/response
/// import mist
///
/// let transport_config = server.default_config("/socket/websocket")
/// let http_fallback = fn(_req) {
///   response.new(404)
///   |> response.set_body(mist.Bytes(bytes_tree.new()))
/// }
///
/// let assert Ok(_started) =
///   beryl_mist.handler(sockets, transport_config, http_fallback)
///   |> mist.new()
///   |> mist.port(4000)
///   |> mist.start()
/// ```
pub fn handler(
  sockets: Sockets,
  config: server.TransportConfig(Connection),
  http_fallback: fn(Request(Connection)) -> Response(ResponseData),
) -> fn(Request(Connection)) -> Response(ResponseData) {
  server.handler(
    upgrade: fn(request, next) { upgrade(request, sockets, config, next) },
    http_fallback: http_fallback,
  )
}

/// Perform the actual WebSocket upgrade
fn do_upgrade(
  request: Request(Connection),
  sockets: Sockets,
  config: server.TransportConfig(Connection),
  connect_metadata: List(#(String, String)),
  connection_permit: transport.ConnectionPermit,
  telemetry: transport.Telemetry,
) -> Response(ResponseData) {
  let seed = server.connect_seed(request, connect_metadata)
  mist.websocket(
    request: server.prepare_websocket_request(request, config),
    handler: on_message,
    on_init: fn(connection) {
      let #(state, selector) =
        server.init_connection(
          sockets: sockets,
          seed: seed,
          connection_permit: connection_permit,
          base_selector: process.new_selector(),
          config: config,
          force_close: fn() { force_close(connection) },
          logger_name: "beryl_mist",
          telemetry: telemetry,
          codec: None,
        )
      #(state, Some(selector))
    },
    on_close: server.close_connection,
  )
}

fn force_close(
  connection: WebsocketConnection,
) -> Result(Nil, server.ForceCloseError) {
  case glisten_transport.close(connection.transport, connection.socket) {
    Ok(Nil) | Error(glisten_socket.Closed) | Error(glisten_socket.Enotconn) ->
      Ok(Nil)
    Error(reason) ->
      Error(server.ForceCloseFailed(glisten_socket.reason_to_string(reason)))
  }
}

/// Handle incoming WebSocket messages.
///
/// Inbound frames run the shared size/rate/decode pipeline; outbound
/// `SendRequest`s from the runtime are written to the Mist connection.
fn on_message(
  state: ConnectionState,
  message: mist.WebsocketMessage(SendRequest),
  connection: WebsocketConnection,
) -> mist.Next(ConnectionState, SendRequest) {
  case message {
    mist.Text(text) -> resume(server.handle_text_frame(state, text))
    mist.Binary(data) -> resume(server.handle_binary_frame(state, data))
    mist.Closed | mist.Shutdown -> mist.stop()
    mist.Custom(server.Close) -> mist.stop()
    mist.Custom(server.SendText(text, bytes)) ->
      resume(server.finish_outbound_write(
        state,
        bytes,
        mist.send_text_frame(connection, text)
          |> result.map_error(fn(reason) {
            server.WriteFailed(glisten_socket.reason_to_string(reason))
          }),
      ))
    mist.Custom(server.SendBinary(data, bytes)) ->
      resume(server.finish_outbound_write(
        state,
        bytes,
        mist.send_binary_frame(connection, data)
          |> result.map_error(fn(reason) {
            server.WriteFailed(glisten_socket.reason_to_string(reason))
          }),
      ))
  }
}

fn resume(
  outcome: server.FrameDisposition,
) -> mist.Next(ConnectionState, SendRequest) {
  case outcome {
    server.Continue(state) -> mist.continue(state)
    server.Stop -> mist.stop()
  }
}
