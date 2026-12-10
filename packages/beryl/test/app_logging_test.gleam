//// Logging contracts for app-side dispatch, observed through the palabres
//// capture handler: `start` warns once when no abuse controls are
//// configured and stays quiet when a limit is set, and the runtime's inbound
//// routing log records socket/topic/event metadata without ever logging the
//// message payload by default.

import app_test_helper
import beryl
import beryl/socket.{AcceptJoin, Join, Next}
import beryl/wire
import gleam/dict
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None}
import gleam/string
import gleeunit/should
import test_helper
import unitest

@external(erlang, "beryl_diagnostic_test_ffi", "fail_operation")
fn fail_operation(value: String) -> Nil

pub fn start_warns_when_no_abuse_controls_configured_test() -> Nil {
  use <- unitest.tag("serial")
  use selector <- test_helper.with_capture()

  let assert Ok(channels) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: fn(_info) { #(Nil, []) },
      update: fn(model: Nil, _event: socket.Input(Nil)) { Next(model, []) },
    )

  test_helper.receive_log(selector, "No abuse controls configured", 10)
  |> should.be_ok

  let _ = beryl.stop(channels)
  test_helper.stop_capture()
}

pub fn start_does_not_warn_when_a_limit_is_configured_test() -> Nil {
  use <- unitest.tag("serial")
  use selector <- test_helper.with_capture()

  let assert Ok(channels) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_message_rate(per_second: 100, burst: 200),
      init: fn(_info) { #(Nil, []) },
      update: fn(model: Nil, _event: socket.Input(Nil)) { Next(model, []) },
    )

  test_helper.receive_log(selector, "No abuse controls configured", 2)
  |> should.be_error

  let _ = beryl.stop(channels)
  test_helper.stop_capture()
}

pub fn start_does_not_warn_when_a_topic_rate_is_configured_test() -> Nil {
  use <- unitest.tag("serial")
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_topic_rate(pattern: "room:*", per_second: 1, burst: 0)
  let mixed_config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_topic_rate(pattern: "unlimited:*", per_second: 0, burst: 0)
    |> beryl.with_topic_rate(pattern: "room:*", per_second: 1, burst: 0)

  use config <- list.each([config, mixed_config])
  use selector <- test_helper.with_capture()
  test_helper.with_isolated_caller(2000, fn() {
    let assert Ok(channels) =
      app_test_helper.start_app(
        config,
        init: app_test_helper.accepting_init,
        update: app_test_helper.accepting_update,
      )
    beryl.stop(channels) |> should.equal(Ok(Nil))
    Nil
  })

  test_helper.receive_log(selector, "No abuse controls configured", 2)
  |> should.be_error
}

pub fn start_warns_when_topic_rates_are_disabled_test() -> Nil {
  use <- unitest.tag("serial")
  use rate <- list.each([0, -1])
  use selector <- test_helper.with_capture()
  test_helper.with_isolated_caller(2000, fn() {
    let assert Ok(channels) =
      app_test_helper.start_app(
        beryl.config(wire.phoenix_codec())
          |> beryl.with_topic_rate(
            pattern: "room:*",
            per_second: rate,
            burst: -1,
          ),
        init: app_test_helper.accepting_init,
        update: app_test_helper.accepting_update,
      )
    beryl.stop(channels) |> should.equal(Ok(Nil))
    Nil
  })

  test_helper.receive_log(selector, "No abuse controls configured", 10)
  |> should.be_ok
  Nil
}

pub fn inbound_routing_log_omits_payload_by_default_test() -> Nil {
  use <- unitest.tag("serial")
  use selector <- test_helper.with_capture()

  let assert Ok(channels) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_logging(beryl.logging_config(
          level: beryl.DebugLevel,
          include_payloads: False,
        )),
      init: fn(_info) { #(Nil, []) },
      update: fn(model, event) {
        case event {
          Join(_, _, ref) -> Next(model, [AcceptJoin(ref, None)])
          socket.Message(..)
          | socket.Binary(..)
          | socket.Closed(..)
          | socket.Info(..) -> Next(model, [])
        }
      },
    )
  let frames = app_test_helper.connect(channels, "log-socket")
  app_test_helper.join(channels, "log-socket", "room:lobby", "jr-1", "r-1")
  let _reply = app_test_helper.recv(frames)
  app_test_helper.push(
    channels,
    "log-socket",
    "room:lobby",
    "client_event",
    "message-ref",
  )

  let assert Ok(routed) =
    test_helper.receive_log(selector, "Inbound message routed", 20)
  routed.metadata |> dict.get("socket_id") |> should.equal(Ok("log-socket"))
  routed.metadata |> dict.get("topic") |> should.equal(Ok("room:lobby"))
  routed.metadata |> dict.get("event") |> should.equal(Ok("client_event"))
  // The payload is never logged by default.
  routed.metadata |> dict.get("frame_preview") |> should.equal(Error(Nil))
  routed.metadata |> dict.get("payload") |> should.equal(Error(Nil))

  let _ = beryl.stop(channels)
  test_helper.stop_capture()
}

/// A non-panic callback failure reaches the error log and preserves recovery.
pub fn erlang_update_failure_logs_call_site_and_recovers_test() -> Nil {
  use <- unitest.tag("serial")
  use selector <- test_helper.with_capture()
  let assert Ok(channels) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: fn(_info) { #(Nil, []) },
      update: fn(model, input: socket.Input(Nil)) {
        case input {
          Join(_, _, ref) -> Next(model, [AcceptJoin(ref, None)])
          socket.Message(_, "bad_number", payload, _) -> {
            let assert Ok(value) = decode.run(payload, decode.string)
            fail_operation(value)
            Next(model, [])
          }
          socket.Message(..)
          | socket.Binary(..)
          | socket.Closed(..)
          | socket.Info(..) -> Next(model, [])
        }
      },
    )
  let frames = app_test_helper.connect(channels, "erlang-failure")
  app_test_helper.join_ok(
    channels,
    frames,
    "erlang-failure",
    "room:failure",
    "jr-1",
    "r-1",
  )
  app_test_helper.route(
    channels,
    "erlang-failure",
    "[\"jr-1\",\"r-2\",\"room:failure\",\"bad_number\",\"private-request-payload\"]",
  )
  app_test_helper.recv(frames)
  |> string.contains("\"phx_error\"")
  |> should.be_true

  let assert Ok(captured) =
    test_helper.receive_log(selector, "Update crashed; closing topic", 20)
  let assert Ok(crash) = dict.get(captured.metadata, "crash")
  string.starts_with(crash, "error:badarg") |> should.be_true
  string.contains(crash, "erlang:binary_to_integer/1") |> should.be_true
  string.contains(crash, "beryl_diagnostic_test_ffi:fail_operation/1")
  |> should.be_true
  string.contains(crash, "beryl_diagnostic_test_ffi.erl") |> should.be_true
  string.contains(crash, "private-request-payload") |> should.be_false

  // The failed topic was removed, and the same socket can join it again.
  app_test_helper.join_ok(
    channels,
    frames,
    "erlang-failure",
    "room:failure",
    "jr-2",
    "r-3",
  )
  let _ = beryl.stop(channels)
  test_helper.stop_capture()
}
