//// Integration tests for the combined `ewe_transport.handler`.
////
//// These spin up a real Ewe listener so we can verify how the composed
//// handler routes WebSocket upgrades versus plain HTTP requests. They reuse a
//// server-agnostic raw-TCP WebSocket client FFI.

import alpacki
import app_test_helper
import beryl
import beryl/snapshot
import beryl/socket
import beryl/transport
import beryl/transport/server
import beryl/wire
import beryl/wire/codec
import beryl_ewe as ewe_transport
import ewe
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import gleeunit/should
import glisten/socket as tcp_socket
import glisten/tcp
import unitest

type WebsocketClient

type TransportEventHandler

@external(erlang, "beryl_ewe_transport_test_ffi", "connect_tcp")
fn connect_tcp(port: Int) -> Result(tcp_socket.Socket, tcp_socket.SocketReason)

@external(erlang, "beryl_ewe_transport_test_ffi", "connect_websocket")
fn connect_websocket(port: Int, path: String) -> Result(WebsocketClient, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "connect_websocket_with_origin")
fn connect_websocket_with_origin(
  port: Int,
  path: String,
  origin: String,
) -> Result(WebsocketClient, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "websocket_upgrade_status_with_origin")
fn websocket_upgrade_status_with_origin(
  port: Int,
  path: String,
  origin: String,
) -> Result(Int, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "websocket_upgrade_status")
fn websocket_upgrade_status(port: Int, path: String) -> Result(Int, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "send_text")
fn send_text(
  client: WebsocketClient,
  text: String,
) -> Result(WebsocketClient, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "send_binary")
fn send_binary(
  client: WebsocketClient,
  data: BitArray,
) -> Result(WebsocketClient, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "attach_transport_events")
fn attach_transport_events() -> TransportEventHandler

@external(erlang, "beryl_ewe_transport_test_ffi", "detach_transport_events")
fn detach_transport_events(handler_id: TransportEventHandler) -> Nil

@external(erlang, "beryl_ewe_transport_test_ffi", "receive_upgrade_event")
fn receive_upgrade_event(timeout: Int) -> Result(#(String, String), Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "receive_frame_event")
fn receive_frame_event(
  timeout: Int,
) -> Result(#(String, String, String, Int), Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "receive_message_event")
fn receive_message_event(timeout: Int) -> Result(#(String, String, String), Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "receive_text")
fn receive_text(client: WebsocketClient, timeout: Int) -> Result(String, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "receive_binary")
fn receive_binary(
  client: WebsocketClient,
  timeout: Int,
) -> Result(BitArray, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "close")
fn close(client: WebsocketClient) -> Nil

@external(erlang, "beryl_ewe_transport_test_ffi", "http_get")
fn http_get(port: Int, path: String) -> Result(Int, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "stop_supervisor")
fn stop_supervisor(pid: process.Pid) -> Nil

@external(erlang, "beryl_ewe_transport_test_ffi", "suspend_server_peer")
fn suspend_server_peer(client: WebsocketClient) -> Result(process.Pid, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "outbound_queue_usage")
fn outbound_queue_usage(pid: process.Pid) -> #(Int, Int)

// Typed Ewe/Glisten/alpacki APIs cover configuration and all wire exchanges.
// Only Ewe's opaque callback metadata and BEAM stack/monitor introspection
// need test FFI; gleam_erlang does not expose those process_info fields.
@external(erlang, "beryl_ewe_transport_test_ffi", "with_http2_fixture")
fn with_http2_fixture(action: fn() -> Nil) -> Nil

@external(erlang, "beryl_ewe_transport_test_ffi", "observe_http2_worker")
fn observe_http2_worker(
  response: response.Response(ewe.Body),
  observer: process.Pid,
  path: String,
) -> response.Response(ewe.Body)

@external(erlang, "beryl_ewe_transport_test_ffi", "observe_http2_worker_before_init")
fn observe_http2_worker_before_init(
  response: response.Response(ewe.Body),
  observer: process.Pid,
  path: String,
  before_init: fn() -> Nil,
) -> response.Response(ewe.Body)

@external(erlang, "beryl_ewe_transport_test_ffi", "with_runtime_unavailable")
fn with_runtime_unavailable(runtime: process.Pid, action: fn() -> a) -> a

@external(erlang, "beryl_ewe_transport_test_ffi", "receive_http2_worker")
fn receive_http2_worker(path: String) -> Result(process.Pid, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "http2_writer_waiting")
fn http2_writer_waiting(worker: process.Pid, binary: Bool) -> Bool

@external(erlang, "beryl_ewe_transport_test_ffi", "lifecycle_watcher")
fn lifecycle_watcher(
  runtime: process.Pid,
  owner: process.Pid,
) -> Result(process.Pid, Nil)

@external(erlang, "beryl_ewe_transport_test_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

// Runtime log capture distinguishes edge shedding from runtime shedding.
type CapturedLog {
  CapturedLog(message: String, metadata: dict.Dict(String, String))
}

@external(erlang, "beryl_log_capture", "stop")
fn stop_capture() -> Nil

@external(erlang, "beryl_log_capture", "with_capture")
fn with_capture(action: fn() -> a) -> a

fn captured_decoder() -> decode.Decoder(CapturedLog) {
  use message <- decode.field(1, decode.string)
  use metadata <- decode.field(2, decode.dict(decode.string, decode.string))
  decode.success(CapturedLog(message:, metadata:))
}

fn coerce_captured(value: dynamic.Dynamic) -> CapturedLog {
  case decode.run(value, captured_decoder()) {
    Ok(captured) -> captured
    Error(_) -> CapturedLog(message: "", metadata: dict.new())
  }
}

fn captured_selector() -> process.Selector(CapturedLog) {
  process.new_selector()
  |> process.select_record(atom.create("captured_log"), 2, coerce_captured)
}

fn drain_captured(selector: process.Selector(CapturedLog)) -> Nil {
  case process.selector_receive(selector, 0) {
    Ok(_) -> drain_captured(selector)
    Error(Nil) -> Nil
  }
}

fn receive_log(
  selector: process.Selector(CapturedLog),
  message: String,
  attempts: Int,
) -> Result(CapturedLog, Nil) {
  case attempts <= 0 {
    True -> Error(Nil)
    False ->
      case process.selector_receive(selector, 500) {
        Ok(captured) ->
          case captured.message == message {
            True -> Ok(captured)
            False -> receive_log(selector, message, attempts - 1)
          }
        Error(Nil) -> Error(Nil)
      }
  }
}

// The HTTP fallback replies with a distinctive 418 so routing to the fallback
// is observable from the test client.
fn start_server(channels: beryl.Sockets) -> #(Int, process.Pid) {
  start_server_with_config(channels, server.default_config("/socket"))
}

fn start_server_with_config(
  channels: beryl.Sockets,
  config: server.TransportConfig(ewe.Connection),
) -> #(Int, process.Pid) {
  let http_fallback = fn(_request) {
    response.new(418)
    |> response.set_body(ewe.Empty)
  }
  let assert Ok(server) =
    ewe_transport.handler(channels, config, http_fallback)
    |> ewe.new
    |> ewe.listening_random
    |> ewe.bind(to: "127.0.0.1")
    |> ewe.quiet
    |> ewe.start
  let assert ewe.TcpSocketAddress(_, port) = server.data
  #(port, server.pid)
}

fn start_limited_server() -> #(Int, process.Pid) {
  let channels =
    start_app_system(
      beryl.config(wire.phoenix_codec())
      |> beryl.with_max_connections_per_ip(max_connections: 1),
    )
  start_server(channels)
}

fn start_frame_limited_server() -> #(Int, process.Pid) {
  let channels =
    start_app_system(
      beryl.config(wire.phoenix_codec())
      |> beryl.with_max_inbound_frame_bytes(max_bytes: 32),
    )
  start_server(channels)
}

fn start_channels() -> beryl.Sockets {
  start_app_system(beryl.config(wire.phoenix_codec()))
}

/// Start a minimal app-side dispatch system for transport-edge tests. The
/// `update` never dispatches anything — these tests exercise upgrade, origin,
/// connection-limit, frame-size, and flood-shedding behaviour, not routing.
fn start_app_system(config: beryl.Config) -> beryl.Sockets {
  let assert Ok(channels) =
    app_test_helper.start(
      config,
      init: fn(_info) { #(Nil, []) },
      update: fn(model, _event) { socket.Next(model, []) },
    )
  channels
}

fn start_telemetry_system() -> beryl.Sockets {
  let assert Ok(channels) =
    app_test_helper.start(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_telemetry,
      init: fn(_info: socket.ConnectInfo(Nil)) { #(Nil, []) },
      update: fn(model, socket_event) {
        case socket_event {
          socket.Join(_, _, ref) ->
            socket.Next(model, [socket.AcceptJoin(ref, option.None)])
          socket.Message(_, _, _, _)
          | socket.Binary(_, _)
          | socket.Closed(_, _)
          | socket.Info(_) -> socket.Next(model, [])
        }
      },
    )
  channels
}

pub fn telemetry_preserves_decoded_text_and_binary_message_kinds_test() -> Nil {
  let channels = start_telemetry_system()
  let #(port, server_pid) = start_server(channels)
  let handler_id = attach_transport_events()
  let assert Ok(client) = connect_websocket(port, "/socket")
  receive_upgrade_event(1000)
  |> should.equal(Ok(#("ewe", "success")))

  let join = "[null,\"join-ref\",\"room:lobby\",\"phx_join\",{}]"
  let assert Ok(client) = send_text(client, join)
  let assert Ok(_) = receive_text(client, 1000)
  receive_frame_event(1000)
  |> should.equal(Ok(#("ewe", "text", "routed", string.byte_size(join))))

  let text_event = "[\"join-ref\",\"text-ref\",\"room:lobby\",\"ping\",{}]"
  let assert Ok(client) = send_text(client, text_event)
  receive_frame_event(1000)
  |> should.equal(Ok(#("ewe", "text", "routed", string.byte_size(text_event))))
  receive_message_event(1000)
  |> should.equal(Ok(#("text", "handled", "no_reply")))

  let binary_event = <<
    0,
    8,
    10,
    10,
    4,
    "join-ref":utf8,
    "binary-ref":utf8,
    "room:lobby":utf8,
    "ping":utf8,
    1,
  >>
  let assert Ok(client) = send_binary(client, binary_event)
  receive_frame_event(1000)
  |> should.equal(
    Ok(#("ewe", "binary", "routed", bit_array.byte_size(binary_event))),
  )
  receive_message_event(1000)
  |> should.equal(Ok(#("binary", "handled", "no_reply")))

  close(client)
  detach_transport_events(handler_id)
  stop_supervisor(server_pid)
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

pub fn handler_routes_websocket_upgrade_to_upgrade_test() -> Nil {
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)

  // A WebSocket upgrade to the configured path completes the handshake (101).
  let assert Ok(client) = connect_websocket(port, "/socket")
  close(client)

  stop_supervisor(server_pid)
}

pub fn handler_http2_connect_same_authority_nondefault_port_test() -> Nil {
  check_http2_connect("127.0.0.1", "127.0.0.1", 0, "/socket", "200")
}

pub fn handler_http2_connect_same_authority_ipv6_authority_test() -> Nil {
  // Authority parsing is independent of the TCP peer: no IPv6 listener needed.
  check_http2_connect("[::1]", "[::1]", 0, "/socket", "200")
}

pub fn handler_http2_connect_cross_origin_rejected_test() -> Nil {
  check_http2_connect("127.0.0.1", "evil.example.com", 0, "/socket", "403")
}

pub fn handler_http2_connect_origin_port_mismatch_rejected_test() -> Nil {
  check_http2_connect("127.0.0.1", "127.0.0.1", -1, "/socket", "403")
}

pub fn handler_http2_connect_other_path_uses_fallback_test() -> Nil {
  check_http2_connect("127.0.0.1", "127.0.0.1", 0, "/not-socket", "418")
}

const heartbeat_reply =
  "[null,\"hb\",\"phoenix\",\"phx_reply\",{\"status\":\"ok\",\"response\":{}}]"

fn check_http2_connect(
  host: String,
  origin_host: String,
  port_offset: Int,
  path: String,
  expected_status: String,
) -> Nil {
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)
  let outcome = {
    use client <- result.try(connect_tcp(port) |> result.map_error(TcpFailure))
    let outcome =
      http2_connect(
        client,
        host <> ":" <> int.to_string(port),
        "http://" <> origin_host <> ":" <> int.to_string(port + port_offset),
        path,
      )
    let closed = tcp.close(client) |> result.map_error(TcpFailure)
    // Close even if the exchange failed; keep its original diagnostic.
    use value <- result.try(outcome)
    use _ <- result.try(closed)
    Ok(value)
  }
  stop_supervisor(server_pid)
  let stopped = beryl.stop(channels)
  let expected_reply = case expected_status {
    "200" -> heartbeat_reply
    _ -> ""
  }
  outcome |> should.equal(Ok(#(expected_status, expected_reply)))
  stopped |> should.equal(Ok(Nil))
}

type Http2TestError {
  TcpFailure(tcp_socket.SocketReason)
  HpackFailure(alpacki.DecodeError)
  UnexpectedHttp2Frame(BitArray)
  InvalidHttp2Response(BitArray)
  Http2FrameLimit
}

fn http2_connect(
  client: tcp_socket.Socket,
  authority: String,
  origin: String,
  path: String,
) -> Result(#(String, String), Http2TestError) {
  let settings = http2_frame(4, 0, 0, <<>>)
  use _ <- result.try(
    http2_send(client, <<
      "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n":utf8,
      settings:bits,
    >>),
  )
  // RFC 8441: do not send extended CONNECT until the server advertises it.
  use _ <- result.try(http2_wait(client, 4, 16))
  let block = http2_connect_headers(authority, origin, path)
  use _ <- result.try(http2_send(client, http2_frame(1, 4, 1, block)))
  use block <- result.try(http2_wait(client, 1, 16))
  use #(status, _) <- result.try(http2_status(block, alpacki.new_dynamic(4096)))
  case status {
    "200" -> {
      use _ <- result.try(http2_send_heartbeat(client, 1))
      use reply <- result.try(http2_heartbeat_reply(client, <<>>, 16))
      Ok(#(status, reply))
    }
    _ -> Ok(#(status, ""))
  }
}

fn http2_connect_headers(
  authority: String,
  origin: String,
  path: String,
) -> BitArray {
  let fields =
    [
      #(":method", "CONNECT"),
      #(":protocol", "websocket"),
      #(":scheme", "http"),
      #(":path", path),
      #(":authority", authority),
      #("sec-websocket-version", "13"),
      #("origin", origin),
    ]
    |> list.map(fn(field) {
      alpacki.HeaderField(
        bit_array.from_string(field.0),
        bit_array.from_string(field.1),
        alpacki.WithoutIndexing,
      )
    })
  // Deliberately no Host, Upgrade, Connection, or sec-websocket-key headers.
  let #(block, _) =
    alpacki.encode_header_block(fields, alpacki.new_dynamic(4096), False)
  block
}

fn http2_status(
  block: BitArray,
  decoder: alpacki.DynamicTable,
) -> Result(#(String, alpacki.DynamicTable), Http2TestError) {
  use decoded <- result.try(
    alpacki.decode_header_block(block, decoder)
    |> result.map_error(HpackFailure),
  )
  use status <- result.try(case decoded.remaining {
    <<>> ->
      list.key_find(decoded.headers, <<":status":utf8>>)
      |> result.replace_error(InvalidHttp2Response(block))
    _ -> Error(InvalidHttp2Response(block))
  })
  use status <- result.try(
    bit_array.to_string(status)
    |> result.replace_error(InvalidHttp2Response(status)),
  )
  Ok(#(status, decoded.dynamic_table))
}

fn http2_send_heartbeat(
  client: tcp_socket.Socket,
  stream: Int,
) -> Result(Nil, Http2TestError) {
  let heartbeat = "[null,\"hb\",\"phoenix\",\"heartbeat\",{}]"
  // A fixed zero mask is valid for this deterministic fixture only.
  let frame = <<
    0x81,
    1:1,
    string.byte_size(heartbeat):7,
    0:32,
    heartbeat:utf8,
  >>
  http2_send(client, http2_frame(0, 0, stream, frame))
}

fn http2_frame(
  kind: Int,
  flags: Int,
  stream: Int,
  payload: BitArray,
) -> BitArray {
  <<bit_array.byte_size(payload):24, kind, flags, stream:32, payload:bits>>
}

fn http2_send(
  client: tcp_socket.Socket,
  data: BitArray,
) -> Result(Nil, Http2TestError) {
  tcp.send(client, bytes_tree.from_bit_array(data))
  |> result.map_error(TcpFailure)
}

// This fixture expects one small END_HEADERS block, unpadded DATA, and stream 1.
// Exact-length passive reads handle TCP splitting/coalescing without a mailbox.
// Bound both frame size and count; every receive also has a one-second timeout.
fn http2_wait(
  client: tcp_socket.Socket,
  wanted: Int,
  remaining: Int,
) -> Result(BitArray, Http2TestError) {
  http2_wait_stream(client, wanted, 1, remaining)
}

fn http2_read(
  client: tcp_socket.Socket,
  timeout: Int,
) -> Result(#(Int, Int, Int, BitArray), Http2TestError) {
  use header <- result.try(
    tcp.receive_timeout(client, 9, timeout) |> result.map_error(TcpFailure),
  )
  case header {
    <<length:24, kind, flags, 0:1, stream:31>> if length <= 16_384 -> {
      let payload = case length {
        0 -> Ok(<<>>)
        _ ->
          tcp.receive_timeout(client, length, 1000)
          |> result.map_error(TcpFailure)
      }
      result.map(payload, fn(payload) { #(kind, flags, stream, payload) })
    }
    _ -> Error(UnexpectedHttp2Frame(header))
  }
}

fn http2_wait_stream(
  client: tcp_socket.Socket,
  wanted: Int,
  stream: Int,
  remaining: Int,
) -> Result(BitArray, Http2TestError) {
  use <- bool.guard(remaining <= 0, Error(Http2FrameLimit))
  use frame <- result.try(http2_read(client, 1000))
  case frame {
    #(4, 0, 0, payload) -> {
      use _ <- result.try(http2_send(client, http2_frame(4, 1, 0, <<>>)))
      case wanted == 4 && enables_connect(payload) {
        True -> Ok(payload)
        False -> http2_wait_stream(client, wanted, stream, remaining - 1)
      }
    }
    #(4, 1, 0, <<>>) | #(8, 0, _, _) ->
      http2_wait_stream(client, wanted, stream, remaining - 1)
    #(6, 0, 0, payload) -> {
      use _ <- result.try(http2_send(client, http2_frame(6, 1, 0, payload)))
      http2_wait_stream(client, wanted, stream, remaining - 1)
    }
    #(1, 4, received, payload)
      | #(1, 5, received, payload)
      if wanted == 1 && received == stream
    -> Ok(payload)
    #(0, 0, received, payload) if wanted == 0 && received == stream ->
      Ok(payload)
    #(3, 0, received, payload) if wanted == 3 && received == stream ->
      Ok(payload)
    #(6, 1, 0, payload) if wanted == 6 -> Ok(payload)
    _ ->
      Error(
        UnexpectedHttp2Frame(http2_frame(frame.0, frame.1, frame.2, frame.3)),
      )
  }
}

fn enables_connect(settings: BitArray) -> Bool {
  case settings {
    <<8:16, 1:32, _:bits>> -> True
    <<_:16, _:32, rest:bits>> -> enables_connect(rest)
    _ -> False
  }
}

fn http2_heartbeat_reply(
  client: tcp_socket.Socket,
  buffered: BitArray,
  remaining: Int,
) -> Result(String, Http2TestError) {
  case buffered {
    <<0x81, 0:1, length:7, text:bytes-size(length)>> if length < 126 ->
      bit_array.to_string(text)
      |> result.replace_error(InvalidHttp2Response(buffered))
    _ if remaining <= 0 -> Error(Http2FrameLimit)
    _ -> {
      use data <- result.try(http2_wait(client, 0, 16))
      http2_heartbeat_reply(client, <<buffered:bits, data:bits>>, remaining - 1)
    }
  }
}

pub fn admitted_runtime_remains_bound_to_successful_owner_test() -> Nil {
  use <- unitest.tag("serial")
  use <- with_http2_fixture
  let channels = start_channels()
  let assert Ok(original) = transport.runtime_pid(channels)
  let assert Ok(permit) =
    transport.acquire_connection_slot(channels, "127.0.0.1")
  let #(accepted, selector) =
    server.init_connection(
      sockets: channels,
      seed: socket.empty_seed(),
      connection_permit: permit,
      base_selector: process.new_selector(),
      config: server.default_config("/socket"),
      force_close: fn() { Ok(Nil) },
      logger_name: "beryl_ewe",
      telemetry: transport.telemetry(channels, transport.Ewe),
      codec: option.None,
    )
  server.admitted_runtime(accepted) |> should.equal(option.Some(original))
  let monitor = process.monitor(original)
  process.kill(original)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down.reason })
  |> process.selector_receive(1000)
  |> should.equal(Ok(process.Killed))
  process.demonitor_process(monitor)
  process.selector_receive(selector, 1000) |> should.equal(Ok(server.Close))
  server.close_connection(accepted)
  wait_http2_condition(
    fn() {
      case transport.runtime_pid(channels) {
        Ok(current) -> current != original
        Error(Nil) -> False
      }
    },
    monotonic_ms() + 2000,
  )
  let assert Ok(restarted) = transport.runtime_pid(channels)
  server.admitted_runtime(accepted) |> should.equal(option.Some(original))
  let assert Ok(permit) =
    transport.acquire_connection_slot(channels, "127.0.0.1")
  let #(replacement, _) =
    server.init_connection(
      sockets: channels,
      seed: socket.empty_seed(),
      connection_permit: permit,
      base_selector: process.new_selector(),
      config: server.default_config("/socket"),
      force_close: fn() { Ok(Nil) },
      logger_name: "beryl_ewe",
      telemetry: transport.telemetry(channels, transport.Ewe),
      codec: option.None,
    )
  server.admitted_runtime(replacement) |> should.equal(option.Some(restarted))
  server.close_connection(replacement)
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

pub fn http2_watcher_starts_after_successful_admission_test() -> Nil {
  use <- unitest.tag("serial")
  use <- with_http2_fixture
  let entered = process.new_subject()
  let assert Ok(channels) =
    app_test_helper.start(
      beryl.config(wire.phoenix_codec()),
      init: fn(_) {
        let release = process.new_subject()
        process.send(entered, release)
        process.receive_forever(release)
        #(Nil, [])
      },
      update: fn(model: Nil, _: socket.Input(Nil)) { socket.Next(model, []) },
    )
  let healthy = start_channels()
  let assert Ok(runtime) = beryl.app_runtime_pid(channels)
  let #(port, listener) = start_http2_flow_server(channels, healthy)
  let client = open_http2_client(port)
  let _decoder =
    http2_open(client, port, 1, "/slow", "200", alpacki.new_dynamic(4096))
  let assert Ok(owner) = receive_http2_worker("/slow")
  let assert Ok(release) = process.receive(entered, 1000)
  // Admission is still pending, so no extra lifecycle watcher may exist.
  let deadline = monotonic_ms() + 100
  wait_http2_condition(
    fn() {
      lifecycle_watcher(runtime, owner) |> should.be_error
      monotonic_ms() >= deadline
    },
    deadline + 1000,
  )
  process.send(release, Nil)
  let watcher = wait_http2_watcher(runtime, owner)
  http2_credit(client, 1)
  check_http2_heartbeat(client, 1, False)
  http2_stream_down(owner, watcher, fn() { http2_send_close(client, 1) })
  |> should.be_ok
  tcp.close(client) |> should.equal(Ok(Nil))
  stop_supervisor(listener)
  beryl.stop(channels) |> should.equal(Ok(Nil))
  beryl.stop(healthy) |> should.equal(Ok(Nil))
}

pub fn http2_unavailable_runtime_closes_normally_and_reconnects_test() -> Nil {
  use <- unitest.tag("serial")
  use <- with_http2_fixture
  let channels =
    start_app_system(
      beryl.config(wire.phoenix_codec())
      |> beryl.with_max_connections(1),
    )
  let healthy = start_channels()
  let assert Ok(runtime) = beryl.app_runtime_pid(channels)
  let assert Ok(healthy_runtime) = beryl.app_runtime_pid(healthy)
  let entered = process.new_subject()
  let #(port, listener) =
    start_http2_flow_server_before_init(channels, healthy, fn() {
      let release = process.new_subject()
      process.send(entered, release)
      process.receive_forever(release)
    })
  let client = open_http2_client(port)
  let decoder =
    http2_open(client, port, 1, "/healthy", "200", alpacki.new_dynamic(4096))
  let assert Ok(sibling) = receive_http2_worker("/healthy")
  let sibling_watcher = wait_http2_watcher(healthy_runtime, sibling)
  http2_credit(client, 1)
  check_http2_heartbeat(client, 1, False)

  let decoder = http2_open(client, port, 3, "/slow", "200", decoder)
  let assert Ok(owner) = receive_http2_worker("/slow")
  let assert Ok(release) = process.receive(entered, 1000)
  let monitor = process.monitor(owner)
  with_runtime_unavailable(runtime, fn() {
    beryl.app_runtime_pid(channels) |> should.equal(Error(Nil))
    process.send(release, Nil)
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down.reason })
    |> process.selector_receive(1000)
    |> should.equal(Ok(process.Normal))
  })
  process.demonitor_process(monitor)
  http2_wait_stream_end(client, 3, 24) |> should.equal(Ok(Nil))
  http2_wait_stream(client, 3, 3, 24) |> should.equal(Ok(<<0:32>>))
  wait_http2_condition(
    fn() { result.is_ok(beryl.app_runtime_pid(channels)) },
    monotonic_ms() + 2000,
  )
  wait_for_socket_counts(channels, #(0, 0), 1000)
  |> should.equal(Ok(#(0, 0)))
  let assert Ok(restarted) = beryl.app_runtime_pid(channels)
  { restarted != runtime } |> should.be_true
  let _decoder = http2_open(client, port, 5, "/slow", "200", decoder)
  let assert Ok(replacement) = receive_http2_worker("/slow")
  let assert Ok(release) = process.receive(entered, 1000)
  process.send(release, Nil)
  let replacement_watcher = wait_http2_watcher(restarted, replacement)
  http2_credit(client, 5)
  check_http2_heartbeat(client, 5, False)
  check_http2_heartbeat(client, 1, False)
  process.is_alive(sibling_watcher) |> should.be_true
  beryl.app_runtime_pid(healthy) |> should.equal(Ok(healthy_runtime))

  http2_stream_down(replacement, replacement_watcher, fn() {
    http2_send_close(client, 5)
  })
  |> should.be_ok
  http2_stream_down(sibling, sibling_watcher, fn() {
    http2_send_close(client, 1)
  })
  |> should.be_ok
  tcp.close(client) |> should.equal(Ok(Nil))
  stop_supervisor(listener)
  beryl.stop(channels) |> should.equal(Ok(Nil))
  beryl.stop(healthy) |> should.equal(Ok(Nil))
}

fn open_http2_client(port: Int) -> tcp_socket.Socket {
  let assert Ok(client) = connect_tcp(port)
  let settings = http2_frame(4, 0, 0, <<>>)
  http2_send(client, <<
    "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n":utf8,
    settings:bits,
  >>)
  |> should.equal(Ok(Nil))
  http2_wait(client, 4, 24) |> should.be_ok
  client
}

fn http2_wait_stream_end(
  client: tcp_socket.Socket,
  stream: Int,
  remaining: Int,
) -> Result(Nil, Http2TestError) {
  use <- bool.guard(remaining <= 0, Error(Http2FrameLimit))
  use frame <- result.try(http2_read(client, 1000))
  case frame {
    #(0, 1, received, <<>>) if received == stream -> Ok(Nil)
    #(4, 0, 0, _) -> {
      use _ <- result.try(http2_send(client, http2_frame(4, 1, 0, <<>>)))
      http2_wait_stream_end(client, stream, remaining - 1)
    }
    #(4, 1, 0, <<>>) | #(8, 0, _, _) ->
      http2_wait_stream_end(client, stream, remaining - 1)
    #(6, 0, 0, payload) -> {
      use _ <- result.try(http2_send(client, http2_frame(6, 1, 0, payload)))
      http2_wait_stream_end(client, stream, remaining - 1)
    }
    _ ->
      Error(
        UnexpectedHttp2Frame(http2_frame(frame.0, frame.1, frame.2, frame.3)),
      )
  }
}

pub fn http2_stalled_text_runtime_cancellation_test() -> Nil {
  use <- unitest.tag("serial")
  use <- with_http2_fixture
  check_http2_stalled_runtime_cancellation(False)
}

pub fn http2_stalled_binary_runtime_cancellation_test() -> Nil {
  use <- unitest.tag("serial")
  use <- with_http2_fixture
  check_http2_stalled_runtime_cancellation(True)
}

// One real TCP connection carries two independent Beryl instances. The slow
// instance has exactly one permit; the healthy sibling must survive its death.
// No suspension, artificial send queue, or production introspection exports.
fn check_http2_stalled_runtime_cancellation(binary: Bool) -> Nil {
  let phoenix = wire.phoenix_codec()
  let slow_codec = case binary {
    False -> phoenix
    True ->
      codec.new(
        decode_text: wire.decode_message,
        encode_reply: codec.encode_reply(phoenix),
        encode_push: codec.encode_push(phoenix),
        encode_heartbeat_reply: fn(_) {
          Ok(codec.BinaryFrame(bit_array.from_string(heartbeat_reply)))
        },
      )
  }
  let slow =
    start_app_system(
      beryl.config(slow_codec)
      |> beryl.with_max_connections(1)
      |> beryl.with_max_connections_per_ip(1),
    )
  let healthy = start_channels()
  let assert Ok(runtime) = beryl.app_runtime_pid(slow)
  let assert Ok(healthy_runtime) = beryl.app_runtime_pid(healthy)
  let #(port, listener) = start_http2_flow_server(slow, healthy)
  let assert Ok(client) = connect_tcp(port)
  // Every server stream starts without credit. A 65-byte WebSocket reply
  // exceeds Ewe's 16-byte send-buffer limit, but not Beryl's default budget.
  let settings = http2_frame(4, 0, 0, <<4:16, 0:32>>)
  http2_send(client, <<
    "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n":utf8,
    settings:bits,
  >>)
  |> should.equal(Ok(Nil))
  http2_wait(client, 4, 24) |> should.be_ok
  let decoder = alpacki.new_dynamic(4096)
  let decoder = http2_open(client, port, 1, "/healthy", "200", decoder)
  let assert Ok(sibling) = receive_http2_worker("/healthy")
  let sibling_watcher = wait_http2_watcher(healthy_runtime, sibling)
  http2_credit(client, 1)
  check_http2_heartbeat(client, 1, False)

  // Positive control: observe the actual write receive, then release it with
  // real WINDOW_UPDATE and check the complete text/binary WebSocket payload.
  let decoder = http2_open(client, port, 3, "/slow", "200", decoder)
  let assert Ok(control) = receive_http2_worker("/slow")
  let control_watcher = wait_http2_watcher(runtime, control)
  http2_send_heartbeat(client, 3) |> should.equal(Ok(Nil))
  wait_http2_condition(
    fn() { http2_writer_waiting(control, binary) },
    monotonic_ms() + 1000,
  )
  http2_credit(client, 3)
  http2_websocket_reply(client, 3, binary, <<>>, 16)
  |> should.equal(Ok(bit_array.from_string(heartbeat_reply)))
  wait_http2_condition(
    fn() { !http2_writer_waiting(control, binary) },
    monotonic_ms() + 1000,
  )
  // Client reset is a separate lifecycle exit, not runtime cancellation.
  http2_stream_down(control, control_watcher, fn() {
    http2_send(client, http2_frame(3, 0, 3, <<8:32>>))
    |> should.equal(Ok(Nil))
  })
  |> should.be_ok
  wait_for_socket_counts(slow, #(0, 0), 1000)
  |> should.equal(Ok(#(0, 0)))

  let decoder = http2_open(client, port, 5, "/slow", "200", decoder)
  let assert Ok(stalled) = receive_http2_worker("/slow")
  let stalled_watcher = wait_http2_watcher(runtime, stalled)
  http2_send_heartbeat(client, 5) |> should.equal(Ok(Nil))
  wait_http2_condition(
    fn() { http2_writer_waiting(stalled, binary) },
    monotonic_ms() + 1000,
  )
  let decoder = http2_open(client, port, 7, "/slow", "429", decoder)
  // Ewe resets the unread rejected CONNECT body after sending its response.
  // Drain only that exact stream's NO_ERROR, never an arbitrary reset.
  http2_wait_stream(client, 3, 7, 24) |> should.equal(Ok(<<0:32>>))
  http2_writer_waiting(stalled, binary) |> should.be_true

  // Both owner and watcher must die within a shared 1000ms deadline. Killing
  // the runtime is the sole trigger: the test never kills the stalled owner.
  http2_stream_down(stalled, stalled_watcher, fn() { process.kill(runtime) })
  |> should.equal(Ok(process.Killed))
  http2_wait_stream(client, 3, 5, 24) |> should.equal(Ok(<<8:32>>))
  wait_http2_condition(
    fn() {
      case beryl.app_runtime_pid(slow) {
        Ok(current) -> current != runtime
        Error(Nil) -> False
      }
    },
    monotonic_ms() + 2000,
  )
  let assert Ok(restarted) = beryl.app_runtime_pid(slow)
  // Real reconnect proves the old owner released its single admission slot,
  // including when forced termination bypassed on_close.
  let replacement_stream =
    http2_reconnect(client, port, decoder, 9, monotonic_ms() + 1000)
  let assert Ok(replacement) = receive_http2_worker("/slow")
  let replacement_watcher = wait_http2_watcher(restarted, replacement)
  http2_credit(client, replacement_stream)
  check_http2_heartbeat(client, replacement_stream, binary)

  process.is_alive(sibling) |> should.be_true
  process.is_alive(sibling_watcher) |> should.be_true
  beryl.app_runtime_pid(healthy) |> should.equal(Ok(healthy_runtime))
  check_http2_heartbeat(client, 1, False)
  // Late credit cannot resurrect the reset stream's buffered reply.
  http2_credit(client, 5)
  check_http2_heartbeat(client, 1, False)
  let token = <<"alive123":utf8>>
  http2_send(client, http2_frame(6, 0, 0, token)) |> should.equal(Ok(Nil))
  http2_wait_stream(client, 6, 0, 24) |> should.equal(Ok(token))
  http2_no_late_data(client, monotonic_ms() + 300, 16)
  |> should.equal(Ok(Nil))

  // Normal WebSocket close also reaps the watcher, for both instances.
  http2_stream_down(replacement, replacement_watcher, fn() {
    http2_send_close(client, replacement_stream)
  })
  |> should.be_ok
  http2_stream_down(sibling, sibling_watcher, fn() {
    http2_send_close(client, 1)
  })
  |> should.be_ok
  tcp.close(client) |> should.equal(Ok(Nil))
  stop_supervisor(listener)
  beryl.stop(slow) |> should.equal(Ok(Nil))
  beryl.stop(healthy) |> should.equal(Ok(Nil))
}

fn start_http2_flow_server(
  slow: beryl.Sockets,
  healthy: beryl.Sockets,
) -> #(Int, process.Pid) {
  start_http2_flow_server_before_init(slow, healthy, fn() { Nil })
}

fn start_http2_flow_server_before_init(
  slow: beryl.Sockets,
  healthy: beryl.Sockets,
  before_init: fn() -> Nil,
) -> #(Int, process.Pid) {
  let observer = process.self()
  let fallback = fn(_) { response.new(418) |> response.set_body(ewe.Empty) }
  let slow_handler =
    ewe_transport.handler(slow, server.default_config("/slow"), fallback)
  let healthy_handler =
    ewe_transport.handler(healthy, server.default_config("/healthy"), fallback)
  let handler = fn(request: request.Request(ewe.Connection)) {
    case request.path {
      "/slow" ->
        observe_http2_worker_before_init(
          slow_handler(request),
          observer,
          request.path,
          before_init,
        )
      _ ->
        observe_http2_worker(healthy_handler(request), observer, request.path)
    }
  }
  let options =
    ewe.Http2Options(..ewe.default_http2_options(), send_buffer_limit: 16)
  let assert Ok(started) =
    handler
    |> ewe.new
    |> ewe.listening_random
    |> ewe.bind("127.0.0.1")
    |> ewe.quiet
    |> ewe.with_http2(options)
    |> ewe.start
  let assert ewe.TcpSocketAddress(_, port) = started.data
  #(port, started.pid)
}

fn http2_request_status(
  client: tcp_socket.Socket,
  port: Int,
  stream: Int,
  path: String,
  decoder: alpacki.DynamicTable,
) -> Result(#(String, alpacki.DynamicTable), Http2TestError) {
  let authority = "127.0.0.1:" <> int.to_string(port)
  let headers = http2_connect_headers(authority, "http://" <> authority, path)
  use _ <- result.try(http2_send(client, http2_frame(1, 4, stream, headers)))
  use block <- result.try(http2_wait_stream(client, 1, stream, 24))
  http2_status(block, decoder)
}

fn http2_open(
  client: tcp_socket.Socket,
  port: Int,
  stream: Int,
  path: String,
  status: String,
  decoder: alpacki.DynamicTable,
) -> alpacki.DynamicTable {
  let assert Ok(#(actual, decoder)) =
    http2_request_status(client, port, stream, path, decoder)
  actual |> should.equal(status)
  decoder
}

fn http2_reconnect(
  client: tcp_socket.Socket,
  port: Int,
  decoder: alpacki.DynamicTable,
  stream: Int,
  deadline: Int,
) -> Int {
  let assert Ok(#(status, decoder)) =
    http2_request_status(client, port, stream, "/slow", decoder)
  case status {
    "200" -> stream
    _ -> {
      status |> should.equal("429")
      http2_wait_stream(client, 3, stream, 24) |> should.equal(Ok(<<0:32>>))
      { monotonic_ms() < deadline } |> should.be_true
      process.sleep(5)
      http2_reconnect(client, port, decoder, stream + 2, deadline)
    }
  }
}

fn http2_credit(client: tcp_socket.Socket, stream: Int) -> Nil {
  http2_send(client, http2_frame(8, 0, stream, <<0:1, 65_535:31>>))
  |> should.equal(Ok(Nil))
}

fn check_http2_heartbeat(
  client: tcp_socket.Socket,
  stream: Int,
  binary: Bool,
) -> Nil {
  http2_send_heartbeat(client, stream) |> should.equal(Ok(Nil))
  http2_websocket_reply(client, stream, binary, <<>>, 16)
  |> should.equal(Ok(bit_array.from_string(heartbeat_reply)))
}

fn http2_websocket_reply(
  client: tcp_socket.Socket,
  stream: Int,
  binary: Bool,
  buffered: BitArray,
  remaining: Int,
) -> Result(BitArray, Http2TestError) {
  let opcode = case binary {
    True -> 0x82
    False -> 0x81
  }
  case buffered {
    <<received, 0:1, length:7, payload:bytes-size(length)>>
      if received == opcode && length < 126
    -> Ok(payload)
    _ if remaining <= 0 -> Error(Http2FrameLimit)
    _ -> {
      use data <- result.try(http2_wait_stream(client, 0, stream, 24))
      http2_websocket_reply(
        client,
        stream,
        binary,
        <<buffered:bits, data:bits>>,
        remaining - 1,
      )
    }
  }
}

fn wait_http2_condition(check: fn() -> Bool, deadline: Int) -> Nil {
  case check() {
    True -> Nil
    False -> {
      { monotonic_ms() < deadline } |> should.be_true
      process.sleep(5)
      wait_http2_condition(check, deadline)
    }
  }
}

fn wait_http2_watcher(runtime: process.Pid, owner: process.Pid) -> process.Pid {
  wait_http2_condition(
    fn() { result.is_ok(lifecycle_watcher(runtime, owner)) },
    monotonic_ms() + 1000,
  )
  let assert Ok(watcher) = lifecycle_watcher(runtime, owner)
  watcher
}

fn http2_stream_down(
  owner: process.Pid,
  watcher: process.Pid,
  action: fn() -> Nil,
) -> Result(process.ExitReason, Nil) {
  let owner_monitor = process.monitor(owner)
  let watcher_monitor = process.monitor(watcher)
  let deadline = monotonic_ms() + 1000
  action()
  let owner_down =
    process.new_selector()
    |> process.select_specific_monitor(owner_monitor, fn(down) { down.reason })
    |> process.selector_receive(int.max(0, deadline - monotonic_ms()))
  let watcher_down =
    process.new_selector()
    |> process.select_specific_monitor(watcher_monitor, fn(down) { down })
    |> process.selector_receive(int.max(0, deadline - monotonic_ms()))
  process.demonitor_process(owner_monitor)
  process.demonitor_process(watcher_monitor)
  watcher_down |> should.be_ok
  owner_down
}

fn http2_send_close(client: tcp_socket.Socket, stream: Int) -> Nil {
  http2_send(client, http2_frame(0, 0, stream, <<0x88, 0x80, 0:32>>))
  |> should.equal(Ok(Nil))
}

// A timeout is success only for this time-limited post-reset observation, never
// for detecting cancellation. Reject DATA (including old stream 5), resets,
// GOAWAY, or anything other than known connection-maintenance frames.
fn http2_no_late_data(
  client: tcp_socket.Socket,
  deadline: Int,
  remaining: Int,
) -> Result(Nil, Http2TestError) {
  use <- bool.guard(remaining <= 0, Error(Http2FrameLimit))
  use <- bool.guard(monotonic_ms() >= deadline, Ok(Nil))
  case http2_read(client, int.max(1, deadline - monotonic_ms())) {
    Error(TcpFailure(tcp_socket.Timeout)) -> Ok(Nil)
    Error(error) -> Error(error)
    Ok(#(8, 0, _, _)) -> http2_no_late_data(client, deadline, remaining - 1)
    Ok(#(6, 0, 0, payload)) -> {
      use _ <- result.try(http2_send(client, http2_frame(6, 1, 0, payload)))
      http2_no_late_data(client, deadline, remaining - 1)
    }
    Ok(#(kind, flags, stream, payload)) ->
      Error(UnexpectedHttp2Frame(http2_frame(kind, flags, stream, payload)))
  }
}

pub fn handler_routes_http_request_to_fallback_test() -> Nil {
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)

  // A normal HTTP request to the socket path hits the fallback, not the upgrade.
  http_get(port, "/socket")
  |> should.equal(Ok(418))

  stop_supervisor(server_pid)
}

pub fn handler_routes_non_matching_path_to_fallback_test() -> Nil {
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)

  // A request to an unrelated path falls through to the fallback handler.
  http_get(port, "/health")
  |> should.equal(Ok(418))

  stop_supervisor(server_pid)
}

pub fn handler_routes_websocket_on_other_path_to_fallback_test() -> Nil {
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)

  // A WebSocket upgrade to a non-matching path is not upgraded (no 101),
  // so the client handshake fails and routing falls back to HTTP.
  connect_websocket(port, "/not-socket")
  |> should.equal(Error(Nil))

  stop_supervisor(server_pid)
}

pub fn handler_rejects_disallowed_origin_and_allows_allowed_origin_test() -> Nil {
  let channels = start_channels()
  let config =
    server.default_config("/socket")
    |> server.with_allowed_origins(["https://app.example.com"])
  let #(port, server_pid) = start_server_with_config(channels, config)

  websocket_upgrade_status_with_origin(
    port,
    "/socket",
    "https://evil.example.com",
  )
  |> should.equal(Ok(403))

  let assert Ok(client) =
    connect_websocket_with_origin(port, "/socket", "https://app.example.com")
  close(client)
  websocket_upgrade_status(port, "/socket") |> should.equal(Ok(403))
  websocket_upgrade_status_with_origin(
    port,
    "/socket",
    "http://app.example.com",
  )
  |> should.equal(Ok(403))
  stop_supervisor(server_pid)
}

pub fn handler_default_rejects_cross_origin_upgrade_test() -> Nil {
  // The default config uses the SameAuthority policy, so a browser upgrade whose
  // Origin does not match the request Host is rejected before the handshake.
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)

  websocket_upgrade_status_with_origin(
    port,
    "/socket",
    "https://evil.example.com",
  )
  |> should.equal(Ok(403))

  stop_supervisor(server_pid)
}

pub fn handler_default_allows_same_authority_upgrade_test() -> Nil {
  // A same-authority browser upgrade (Origin authority matches the Host authority
  // `127.0.0.1:<port>`) is admitted under the default SameAuthority policy.
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)

  let origin = "http://127.0.0.1:" <> int.to_string(port)
  let assert Ok(client) = connect_websocket_with_origin(port, "/socket", origin)
  close(client)

  let origin = "https://127.0.0.1:" <> int.to_string(port)
  let assert Ok(client) = connect_websocket_with_origin(port, "/socket", origin)
  close(client)

  websocket_upgrade_status_with_origin(port, "/socket", "http://127.0.0.1")
  |> should.equal(Ok(403))

  stop_supervisor(server_pid)
}

pub fn handler_default_rejects_origin_port_mismatch_test() -> Nil {
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)

  websocket_upgrade_status_with_origin(
    port,
    "/socket",
    "http://127.0.0.1:" <> int.to_string(port + 1),
  )
  |> should.equal(Ok(403))

  stop_supervisor(server_pid)
}

pub fn handler_default_allows_absent_origin_upgrade_test() -> Nil {
  // Non-browser clients omit the Origin header entirely; the SameAuthority policy
  // admits them (they are not subject to the browser same-origin model).
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)

  let assert Ok(client) = connect_websocket(port, "/socket")
  close(client)

  stop_supervisor(server_pid)
}

pub fn handler_allow_all_origins_admits_cross_origin_test() -> Nil {
  // Explicit opt-out: with_allow_all_origins restores the pre-1.0 allow-all
  // behaviour for apps that intentionally accept cross-origin sockets.
  let channels = start_channels()
  let config =
    server.default_config("/socket")
    |> server.with_allow_all_origins()
  let #(port, server_pid) = start_server_with_config(channels, config)

  let assert Ok(client) =
    connect_websocket_with_origin(port, "/socket", "https://evil.example.com")
  close(client)

  stop_supervisor(server_pid)
}

pub fn handler_rejects_unsupported_protocol_version_test() -> Nil {
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)

  // Phoenix V1 clients are rejected at the handshake instead of connecting
  // successfully and having every frame silently fail to decode.
  websocket_upgrade_status(port, "/socket?vsn=1.0.0")
  |> should.equal(Ok(403))

  // The V2 version Phoenix JS sends is accepted, as is omitting vsn.
  let assert Ok(v2_client) = connect_websocket(port, "/socket?vsn=2.0.0")
  close(v2_client)
  let assert Ok(bare_client) = connect_websocket(port, "/socket")
  close(bare_client)

  stop_supervisor(server_pid)
}

pub fn handler_rejects_connections_over_per_ip_limit_test() -> Nil {
  let #(port, server_pid) = start_limited_server()

  let assert Ok(client) = connect_websocket(port, "/socket")

  websocket_upgrade_status(port, "/socket")
  |> should.equal(Ok(429))

  close(client)
  wait_for_upgrade(port, 1000) |> should.equal(Ok(101))
  stop_supervisor(server_pid)
}

pub fn handler_limits_extracted_client_ips_with_real_peer_test() -> Nil {
  let peers = process.new_subject()
  let channels =
    start_app_system(
      beryl.config(wire.phoenix_codec())
      |> beryl.with_max_connections_per_ip(max_connections: 1),
    )
  let config =
    server.default_config("/socket")
    |> server.with_client_ip_extractor(fn(http_request, peer) {
      process.send(peers, peer)
      // Query addresses are synthetic test inputs, not a trusted proxy policy.
      case request.get_query(http_request) {
        Ok([#("client_ip", client_ip)]) -> Ok(client_ip)
        Ok(_) | Error(Nil) -> Error(server.ClientIpExtractionFailed)
      }
    })
  let #(port, server_pid) = start_server_with_config(channels, config)

  let assert Ok(first) = connect_websocket(port, "/socket?client_ip=192.0.2.1")
  process.receive(peers, 1000) |> should.equal(Ok(Ok("127.0.0.1")))
  let assert Ok(second) = connect_websocket(port, "/socket?client_ip=192.0.2.2")
  process.receive(peers, 1000) |> should.equal(Ok(Ok("127.0.0.1")))
  websocket_upgrade_status(port, "/socket?client_ip=192.0.2.1")
  |> should.equal(Ok(429))
  process.receive(peers, 1000) |> should.equal(Ok(Ok("127.0.0.1")))

  close(first)
  close(second)
  stop_supervisor(server_pid)
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

pub fn handler_rejects_client_ip_extraction_failure_with_per_ip_limits_test() -> Nil {
  [
    beryl.config(wire.phoenix_codec())
      |> beryl.with_max_connections_per_ip(max_connections: 1),
    beryl.config(wire.phoenix_codec())
      |> beryl.with_connection_rate_per_ip(per_second: 1, burst: 1),
  ]
  |> list.each(fn(app_config) {
    let authenticated = process.new_subject()
    let channels = start_app_system(app_config)
    let config =
      server.default_config("/socket")
      |> server.with_client_ip_extractor(fn(_request, _peer) {
        Error(server.ClientIpExtractionFailed)
      })
      |> server.with_on_connect(fn(_request) {
        process.send(authenticated, Nil)
        Ok([])
      })
    let #(port, server_pid) = start_server_with_config(channels, config)

    websocket_upgrade_status(port, "/socket") |> should.equal(Ok(403))
    process.receive(authenticated, 0) |> should.equal(Error(Nil))

    stop_supervisor(server_pid)
    beryl.stop(channels) |> should.equal(Ok(Nil))
  })
}

pub fn abrupt_tcp_close_after_upgrade_releases_per_ip_slot_test() -> Nil {
  let #(port, server_pid) = start_limited_server()

  // This helper closes TCP immediately after reading 101: no WebSocket close
  // frame or heartbeat synchronizes with Ewe's initialization/ownership.
  websocket_upgrade_status(port, "/socket") |> should.equal(Ok(101))
  list.repeat(Nil, 5)
  |> list.each(fn(_) { wait_for_upgrade(port, 1000) |> should.equal(Ok(101)) })

  stop_supervisor(server_pid)
}

fn wait_for_upgrade(port: Int, remaining_ms: Int) -> Result(Int, Nil) {
  case websocket_upgrade_status(port, "/socket") {
    Ok(429) if remaining_ms > 0 -> {
      process.sleep(10)
      wait_for_upgrade(port, remaining_ms - 10)
    }
    Ok(status) -> Ok(status)
    Error(Nil) -> Error(Nil)
  }
}

pub fn handler_releases_slot_when_client_closes_during_init_test() -> Nil {
  let entered = process.new_subject()
  let observed = process.new_subject()
  let assert Ok(channels) =
    app_test_helper.start(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(1),
      init: fn(_) {
        let release = process.new_subject()
        process.send(entered, release)
        process.receive_forever(release)
        #(Nil, [])
      },
      update: fn(model: Nil, _: socket.Input(Nil)) { socket.Next(model, []) },
    )
  let config =
    server.default_config("/socket")
    |> server.with_on_connect(fn(_) {
      process.send(observed, process.self())
      Ok([])
    })
  let #(port, server_pid) = start_server_with_config(channels, config)
  let assert Ok(early) = connect_websocket(port, "/socket")
  let assert Ok(release) = process.receive(entered, 1000)
  let assert Ok(owner) = process.receive(observed, 1000)
  let monitor = process.monitor(owner)
  close(early)
  process.send(release, Nil)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> should.equal(Ok(Nil))
  process.demonitor_process(monitor)

  let assert Ok(healthy) = reconnect_when_released(port, 50)
  let assert Ok(release) = process.receive(entered, 1000)
  let assert Ok(_) = process.receive(observed, 1000)
  process.send(release, Nil)
  let assert Ok(healthy) =
    send_text(healthy, "[null,\"ready\",\"phoenix\",\"heartbeat\",{}]")
  receive_text(healthy, 1000) |> should.be_ok
  close(healthy)
  stop_supervisor(server_pid)
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

pub fn joined_owner_exit_closes_once_and_preserves_healthy_peer_test() -> Nil {
  use <- unitest.tag("serial")
  let connected = process.new_subject()
  let closed = process.new_subject()
  let assert Ok(channels) =
    app_test_helper.start(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections(2)
        |> beryl.with_max_connections_per_ip(2)
        |> beryl.with_heartbeat(60_000),
      init: fn(info: socket.ConnectInfo(Nil)) {
        process.send(connected, info.socket_id)
        #(info.socket_id, [])
      },
      update: fn(model, input) {
        case input {
          socket.Join(_, _, reference) ->
            socket.Next(model, [socket.AcceptJoin(reference, option.None)])
          socket.Closed(topic, reason) -> {
            process.send(closed, #(model, topic, reason))
            socket.Next(model, [])
          }
          socket.Message(..) | socket.Binary(..) | socket.Info(..) ->
            socket.Next(model, [])
        }
      },
    )
  let #(port, server_pid) = start_server(channels)
  let assert Ok(lost_client) = connect_websocket(port, "/socket")
  let assert Ok(lost_id) = process.receive(connected, 1000)
  let assert Ok(healthy_client) = connect_websocket(port, "/socket")
  let assert Ok(healthy_id) = process.receive(connected, 1000)
  let assert Ok(lost_client) =
    send_text(lost_client, "[null,\"lost\",\"room:lobby\",\"phx_join\",{}]")
  let assert Ok(healthy_client) =
    send_text(
      healthy_client,
      "[null,\"healthy\",\"room:lobby\",\"phx_join\",{}]",
    )
  receive_text(lost_client, 1000) |> should.be_ok
  receive_text(healthy_client, 1000) |> should.be_ok
  wait_for_socket_counts(channels, #(2, 2), 1000)
  |> should.equal(Ok(#(2, 2)))
  websocket_upgrade_status(port, "/socket") |> should.equal(Ok(429))

  let assert Ok(owner) = suspend_server_peer(lost_client)
  let monitor = process.monitor(owner)
  process.kill(owner)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> should.equal(Ok(Nil))
  process.demonitor_process(monitor)

  process.receive(closed, 1000)
  |> should.equal(Ok(#(lost_id, "room:lobby", socket.Normal)))
  wait_for_socket_counts(channels, #(1, 1), 1000)
  |> should.equal(Ok(#(1, 1)))
  receive_text(lost_client, 1000) |> should.equal(Error(Nil))
  close(lost_client)
  process.receive(closed, 100) |> should.be_error

  let assert Ok(replacement) = connect_websocket(port, "/socket")
  let assert Ok(_) = process.receive(connected, 1000)
  let assert Ok(replacement) =
    send_text(
      replacement,
      "[null,\"replacement\",\"phoenix\",\"heartbeat\",{}]",
    )
  receive_text(replacement, 1000) |> should.be_ok
  let assert Ok(healthy_client) =
    send_text(healthy_client, "[null,\"alive\",\"phoenix\",\"heartbeat\",{}]")
  receive_text(healthy_client, 1000) |> should.be_ok
  wait_for_socket_counts(channels, #(2, 1), 1000)
  |> should.equal(Ok(#(2, 1)))

  close(replacement)
  close(healthy_client)
  process.receive(closed, 1000)
  |> should.equal(Ok(#(healthy_id, "room:lobby", socket.Normal)))
  wait_for_socket_counts(channels, #(0, 0), 1000)
  |> should.equal(Ok(#(0, 0)))
  process.receive(closed, 100) |> should.be_error
  stop_supervisor(server_pid)
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

fn reconnect_when_released(
  port: Int,
  attempts: Int,
) -> Result(WebsocketClient, Nil) {
  case connect_websocket(port, "/socket") {
    Ok(client) -> Ok(client)
    Error(Nil) if attempts > 1 -> {
      process.sleep(20)
      reconnect_when_released(port, attempts - 1)
    }
    Error(Nil) -> Error(Nil)
  }
}

pub fn handler_allows_unlimited_connections_when_limit_is_zero_test() -> Nil {
  // The default config leaves `max_connections_per_ip` at 0 (unlimited), so
  // multiple concurrent connections from the same peer IP are all admitted.
  let channels = start_channels()
  let #(port, server_pid) = start_server(channels)

  let assert Ok(first) = connect_websocket(port, "/socket")
  let assert Ok(second) = connect_websocket(port, "/socket")
  let assert Ok(third) = connect_websocket(port, "/socket")

  close(first)
  close(second)
  close(third)
  stop_supervisor(server_pid)
}

pub fn handler_sheds_frame_flood_at_the_edge_test() -> Nil {
  let channels =
    start_app_system(
      beryl.config(wire.phoenix_codec())
      |> beryl.with_frame_rate(per_second: 1, burst: 2),
    )
  let #(port, server_pid) = start_server(channels)
  let assert Ok(client) = connect_websocket(port, "/socket")

  // Flood heartbeats: only the burst allowance may produce replies. The
  // rest are shed by the connection process, pre-decode, before reaching
  // the runtime — `with_frame_rate` alone accomplishes this with no
  // `with_message_rate` configured.
  send_heartbeats(client, 10)
  let replies = count_replies(client, 0)
  { replies <= 2 } |> should.be_true
  { replies >= 1 } |> should.be_true

  close(client)
  stop_supervisor(server_pid)
}

pub fn handler_message_rate_alone_does_not_shed_frames_at_the_edge_test() -> Nil {
  use <- unitest.tag("serial")
  // Regression: `with_message_rate` governs the runtime bucket only. A
  // heartbeat flood still gets shed (the runtime's message limiter catches
  // it after decode), but the two settings are independent — this proves
  // `with_message_rate` is not silently doing edge-level frame shedding.
  let channels =
    start_app_system(
      beryl.config(wire.phoenix_codec())
      |> beryl.with_message_rate(per_second: 1, burst: 2)
      |> beryl.with_logging(beryl.logging_config(
        level: beryl.DebugLevel,
        include_payloads: False,
      )),
    )
  let #(port, server_pid) = start_server(channels)
  let assert Ok(client) = connect_websocket(port, "/socket")
  use <- with_capture()
  let selector = captured_selector()
  drain_captured(selector)

  send_heartbeats(client, 10)
  let replies = count_replies(client, 0)
  { replies <= 2 } |> should.be_true
  { replies >= 1 } |> should.be_true
  receive_log(selector, "Message rate limited", 20) |> should.be_ok
  stop_capture()

  close(client)
  stop_supervisor(server_pid)
}

pub fn handler_frame_rate_counts_malformed_frames_test() -> Nil {
  // Regression: the frame-rate bucket counts every complete inbound frame
  // before decoding, so a malformed frame consumes a token the same as a
  // well-formed one — a single-token burst spent on garbage leaves no
  // token for a following valid heartbeat.
  let channels =
    start_app_system(
      beryl.config(wire.phoenix_codec())
      |> beryl.with_frame_rate(per_second: 1, burst: 1),
    )
  let #(port, server_pid) = start_server(channels)
  let assert Ok(client) = connect_websocket(port, "/socket")

  let assert Ok(_) = send_text(client, "not-valid-json")
  let assert Ok(_) =
    send_text(client, "[null,\"hb\",\"phoenix\",\"heartbeat\",{}]")

  receive_text(client, 200) |> should.equal(Error(Nil))

  close(client)
  stop_supervisor(server_pid)
}

pub fn handler_text_decode_preview_uses_shared_logging_config_test() -> Nil {
  use <- unitest.tag("serial")
  let channels =
    start_app_system(
      beryl.config(wire.phoenix_codec())
      |> beryl.with_logging(
        beryl.logging_config(beryl.DebugLevel, True)
        |> beryl.with_payload_preview_graphemes(graphemes: 2),
      ),
    )
  let config =
    server.default_config("/socket")
    |> server.with_on_connect(fn(_) { Ok([#("token", "connect-secret-550")]) })
  let #(port, server_pid) = start_server_with_config(channels, config)
  let assert Ok(client) = connect_websocket(port, "/socket")
  use <- with_capture()
  let selector = captured_selector()
  drain_captured(selector)
  let assert Ok(_) = send_text(client, "👨‍👩‍👧‍👦éprivate")
  let assert Ok(captured) =
    receive_log(selector, "Failed to decode wire protocol message", 30)
  dict.get(captured.metadata, "frame_preview")
  |> should.equal(Ok("👨‍👩‍👧‍👦é"))
  dict.get(captured.metadata, "payload") |> should.equal(Error(Nil))
  dict.get(captured.metadata, "token") |> should.equal(Error(Nil))
  dict.get(captured.metadata, "headers") |> should.equal(Error(Nil))
  stop_capture()
  close(client)
  stop_supervisor(server_pid)
  let _ = beryl.stop(channels)
  Nil
}

fn send_heartbeats(client: WebsocketClient, remaining: Int) -> Nil {
  case remaining <= 0 {
    True -> Nil
    False -> {
      let assert Ok(_) =
        send_text(client, "[null,\"hb\",\"phoenix\",\"heartbeat\",{}]")
      send_heartbeats(client, remaining - 1)
    }
  }
}

fn count_replies(client: WebsocketClient, count: Int) -> Int {
  case receive_text(client, 200) {
    Ok(_) -> count_replies(client, count + 1)
    Error(Nil) -> count
  }
}

pub fn handler_closes_socket_on_oversized_text_frame_test() -> Nil {
  let #(port, server_pid) = start_frame_limited_server()
  let assert Ok(client) = connect_websocket(port, "/socket")

  let oversized_frame = string.repeat("a", 64)
  let assert Ok(_) = send_text(client, oversized_frame)
  receive_text(client, 200)
  |> should.equal(Error(Nil))

  close(client)
  stop_supervisor(server_pid)
}

pub fn outbound_budget_evicts_and_releases_for_healthy_clients_test() -> Nil {
  let channels = start_channels()
  let assert Ok(healthy_config) =
    server.default_config("/socket")
    |> server.with_outbound_limits(max_frames: 1, max_bytes: 1024)
  let #(healthy_port, healthy_server) =
    start_server_with_config(channels, healthy_config)
  let assert Ok(healthy_client) = connect_websocket(healthy_port, "/socket")

  let assert Ok(healthy_client) =
    send_text(healthy_client, "[null,\"one\",\"phoenix\",\"heartbeat\",{}]")
  receive_text(healthy_client, 1000) |> should.be_ok
  let assert Ok(healthy_client) =
    send_text(healthy_client, "[null,\"two\",\"phoenix\",\"heartbeat\",{}]")
  receive_text(healthy_client, 1000) |> should.be_ok
  close(healthy_client)
  stop_supervisor(healthy_server)

  let channels = start_channels()
  let assert Ok(restrictive_config) =
    server.default_config("/socket")
    |> server.with_outbound_limits(max_frames: 1, max_bytes: 1)
  let #(restricted_port, restricted_server) =
    start_server_with_config(channels, restrictive_config)
  let assert Ok(slow_client) = connect_websocket(restricted_port, "/socket")
  let assert Ok(_) =
    send_text(slow_client, "[null,\"too-large\",\"phoenix\",\"heartbeat\",{}]")
  receive_text(slow_client, 1000) |> should.equal(Error(Nil))

  let assert Ok(reconnected) = connect_websocket(restricted_port, "/socket")
  close(reconnected)
  stop_supervisor(restricted_server)
}

pub fn stalled_client_outbound_queue_is_bounded_test() -> Nil {
  let channels = start_mixed_outbound_system()
  let assert Ok(config) =
    server.default_config("/socket")
    |> server.with_outbound_limits(max_frames: 32, max_bytes: 256)
  let #(port, server_pid) = start_server_with_config(channels, config)
  let assert Ok(slow_client) = connect_websocket(port, "/socket")
  let assert Ok(healthy_client) = connect_websocket(port, "/socket")
  let assert Ok(slow_client) =
    send_text(slow_client, "[null,\"slow\",\"room:lobby\",\"phx_join\",{}]")
  let assert Ok(healthy_client) =
    send_text(
      healthy_client,
      "[null,\"healthy\",\"room:lobby\",\"phx_join\",{}]",
    )
  receive_text(slow_client, 1000) |> should.be_ok
  receive_text(healthy_client, 1000) |> should.be_ok
  wait_for_socket_counts(channels, #(2, 2), 1000)
  |> should.equal(Ok(#(2, 2)))
  websocket_upgrade_status(port, "/socket") |> should.equal(Ok(429))

  let assert Ok(connection_pid) = suspend_server_peer(slow_client)
  let monitor = process.monitor(connection_pid)

  // Observe the suspended peer before overflow: Ewe 9 force-close kills the
  // owner, so its mailbox cannot be inspected (or resumed) after overflow.
  send_mixed_broadcasts(channels, healthy_client, 1, 5)
  process.is_alive(connection_pid) |> should.be_true
  // Healthy replies do not order delivery by the slow peer's socket actor.
  let #(frames, bytes) = wait_for_outbound_queue(connection_pid, 10, 1000)
  frames |> should.equal(10)
  { frames > 0 && frames <= 32 } |> should.be_true
  { bytes > 0 && bytes <= 256 } |> should.be_true

  // Every pair also round-trips through the healthy peer, including pairs
  // sent after the slow peer's budget has overflowed.
  send_mixed_broadcasts(channels, healthy_client, 6, 45)
  let stopped =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
  process.demonitor_process(monitor)
  stopped
  |> should.equal(
    Ok(process.ProcessDown(monitor, connection_pid, process.Killed)),
  )
  receive_text(slow_client, 1000) |> should.equal(Error(Nil))
  close(slow_client)

  // Killing bypasses on_close: the forced-close path must unregister the
  // socket and its join, and free capacity while the healthy peer stays open.
  wait_for_socket_counts(channels, #(1, 1), 1000)
  |> should.equal(Ok(#(1, 1)))
  let assert Ok(reconnected) = connect_websocket(port, "/socket")
  let assert Ok(reconnected) =
    send_text(reconnected, "[null,\"healthy\",\"phoenix\",\"heartbeat\",{}]")
  receive_text(reconnected, 1000) |> should.be_ok
  wait_for_socket_counts(channels, #(2, 1), 1000)
  |> should.equal(Ok(#(2, 1)))
  close(reconnected)
  close(healthy_client)
  wait_for_socket_counts(channels, #(0, 0), 1000)
  |> should.equal(Ok(#(0, 0)))
  stop_supervisor(server_pid)
}

fn wait_for_outbound_queue(
  pid: process.Pid,
  expected_frames: Int,
  remaining_ms: Int,
) -> #(Int, Int) {
  let usage = outbound_queue_usage(pid)
  case usage.0 < expected_frames && remaining_ms > 0 {
    True -> {
      process.sleep(10)
      wait_for_outbound_queue(pid, expected_frames, remaining_ms - 10)
    }
    False -> usage
  }
}

fn wait_for_socket_counts(
  channels: beryl.Sockets,
  expected: #(Int, Int),
  remaining_ms: Int,
) -> Result(#(Int, Int), snapshot.SnapshotError) {
  let counts =
    snapshot.get(channels)
    |> result.map(fn(state) {
      #(
        snapshot.connected_sockets(state),
        snapshot.joined_socket_topic_pairs(state),
      )
    })
  case counts {
    Ok(actual) if actual != expected && remaining_ms > 0 -> {
      process.sleep(10)
      wait_for_socket_counts(channels, expected, remaining_ms - 10)
    }
    other -> other
  }
}

fn send_mixed_broadcasts(
  channels: beryl.Sockets,
  healthy_client: WebsocketClient,
  index: Int,
  remaining: Int,
) -> Nil {
  case remaining <= 0 {
    True -> Nil
    False -> {
      // Compact payloads keep the first ten frames below the retained-byte
      // budget on both supported OTP versions.
      let text_event = string.concat(["t", int.to_string(index)])
      beryl.broadcast(channels, "room:lobby", text_event, json.object([]))
      |> should.equal(Ok(Nil))
      receive_text(healthy_client, 1000) |> should.equal(Ok(text_event))

      let binary_event = string.concat(["b", int.to_string(index)])
      beryl.broadcast(channels, "room:lobby", binary_event, json.object([]))
      |> should.equal(Ok(Nil))
      receive_binary(healthy_client, 1000)
      |> should.equal(Ok(bit_array.from_string(binary_event)))

      send_mixed_broadcasts(channels, healthy_client, index + 1, remaining - 1)
    }
  }
}

fn start_mixed_outbound_system() -> beryl.Sockets {
  let phoenix = wire.phoenix_codec()
  let mixed_codec =
    codec.new(
      decode_text: wire.decode_message,
      encode_reply: codec.encode_reply(phoenix),
      encode_push: fn(_topic, event, _payload) {
        case string.starts_with(event, "b") {
          True -> Ok(codec.BinaryFrame(bit_array.from_string(event)))
          False -> Ok(codec.TextFrame(event))
        }
      },
      encode_heartbeat_reply: codec.encode_heartbeat_reply(phoenix),
    )
  let config =
    beryl.config(mixed_codec)
    |> beryl.with_max_connections(max_connections: 2)
    |> beryl.with_max_connections_per_ip(max_connections: 2)
  start_app_system_with_update(config, fn(model, event) {
    case event {
      socket.Join(_, _, reference) ->
        socket.Next(model, [socket.AcceptJoin(reference, option.None)])
      socket.Message(_, _, _, _)
      | socket.Binary(_, _)
      | socket.Closed(_, _)
      | socket.Info(_) -> socket.Next(model, [])
    }
  })
}

fn start_app_system_with_update(
  config: beryl.Config,
  update: fn(Nil, socket.Input(Nil)) -> socket.Next(Nil),
) -> beryl.Sockets {
  let assert Ok(channels) =
    app_test_helper.start(
      config,
      init: fn(_info) { #(Nil, []) },
      update: update,
    )
  channels
}

pub fn encoder_failure_closes_websocket_and_releases_connection_slot_test() -> Nil {
  let phoenix = wire.phoenix_codec()
  let fallible =
    codec.new(
      decode_text: wire.decode_message,
      encode_reply: codec.encode_reply(phoenix),
      encode_push: codec.encode_push(phoenix),
      encode_heartbeat_reply: fn(_) {
        Error(codec.EncodingRejected("heartbeat fixture"))
      },
    )
  let channels =
    start_app_system(
      beryl.config(fallible)
      |> beryl.with_max_connections(max_connections: 1)
      |> beryl.with_max_connections_per_ip(max_connections: 1),
    )
  let #(port, server_pid) = start_server(channels)
  let assert Ok(client) = connect_websocket(port, "/socket")
  let assert Ok(client) =
    send_text(client, "[null,\"heartbeat\",\"phoenix\",\"heartbeat\",{}]")
  receive_text(client, 1000) |> should.equal(Error(Nil))
  wait_for_socket_counts(channels, #(0, 0), 1000)
  |> should.equal(Ok(#(0, 0)))
  let assert Ok(replacement) = connect_websocket(port, "/socket")
  close(replacement)
  stop_supervisor(server_pid)
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

pub fn runtime_death_closes_the_connection_test() -> Nil {
  let assert Ok(channels) =
    app_test_helper.start(
      beryl.config(wire.phoenix_codec()),
      init: fn(_info: socket.ConnectInfo(Nil)) { #(Nil, []) },
      update: fn(model, event) {
        case event {
          socket.Join(_, _, ref) ->
            socket.Next(model, [
              socket.AcceptJoin(
                ref,
                option.Some(json.object([#("joined", json.bool(True))])),
              ),
            ])
          socket.Message(_, _, _, _)
          | socket.Binary(_, _)
          | socket.Closed(_, _)
          | socket.Info(_) -> socket.Next(model, [])
        }
      },
    )
  let #(port, server_pid) = start_server(channels)

  let assert Ok(client) = connect_websocket(port, "/socket")
  let assert Ok(client) =
    send_text(client, "[null,\"jr\",\"room:lobby\",\"phx_join\",{}]")
  let assert Ok(_join_reply) = receive_text(client, 1000)

  // Kill the runtime that accepted the connection. The transport monitors the
  // owning runtime and closes the connection rather than leaving a zombie.
  let assert Ok(runtime) = beryl.app_runtime_pid(channels)
  process.kill(runtime)

  receive_text(client, 2000)
  |> should.equal(Error(Nil))

  stop_supervisor(server_pid)
}

// Socket-level connect/auth hook — on_connect metadata reaches init

fn authentication_query(
  request: request.Request(ewe.Connection),
  name: String,
) -> Result(String, Nil) {
  case request.get_query(request) {
    Ok(parameters) -> list.key_find(parameters, name)
    Error(_) -> Error(Nil)
  }
}

pub fn on_connect_seeds_metadata_visible_in_connect_info_test() -> Nil {
  // `with_on_connect` returns ordered string metadata; it lands verbatim in
  // `ConnectInfo.seed.metadata` for an app-dispatch system's `init`.
  // Duplicate keys must be preserved — the runtime must not deduplicate them.
  let seeds = process.new_subject()
  let assert Ok(channels) =
    app_test_helper.start(
      beryl.config(wire.phoenix_codec()),
      init: fn(info: socket.ConnectInfo(Nil)) {
        process.send(seeds, info.seed)
        #(Nil, [])
      },
      update: fn(model, _event) { socket.Next(model, []) },
    )

  let config =
    server.default_config("/socket")
    |> server.with_on_connect(fn(request) {
      authentication_query(request, "token")
      |> result.map(fn(token) { [#("user", token), #("user", token)] })
      |> result.map_error(fn(_) { server.ConnectRejected })
    })
  let #(port, server_pid) = start_server_with_config(channels, config)

  let assert Ok(client) = connect_websocket(port, "/socket?token=alice")
  let assert Ok(seed) = process.receive(seeds, 1000)

  // Order and duplicate keys are preserved verbatim, not deduplicated.
  seed.metadata |> should.equal([#("user", "alice"), #("user", "alice")])
  seed.path |> should.equal("/socket")

  close(client)
  stop_supervisor(server_pid)
}
