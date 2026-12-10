//// A stop must keep the runtime endpoint it captured, even across a restart.

import app_test_helper
import beryl
import beryl/wire
import gleam/erlang/process
import gleeunit/should
import test_helper
import unitest

type Gate

// Install interpretation before starting the app: its stop closure must belong
// to the instrumented module incarnation, not an earlier loaded version.
@external(erlang, "beryl_stop_endpoint_test_ffi", "with_send_gate")
fn with_send_gate(action: fn(Gate) -> result) -> result

// The helper returns ordinary Erlang tuples, integers and booleans, preserving
// the callback's result verbatim. Setup/coordination defects fail the process.
@external(erlang, "beryl_stop_endpoint_test_ffi", "with_replacement")
fn with_replacement(
  gate: Gate,
  original: process.Pid,
  current: fn() -> Result(process.Pid, Nil),
  stop: fn() -> result,
) -> #(result, Int, Bool, Bool)

/// Restart between capture/monitor and send, not before endpoint capture.
pub fn stop_does_not_follow_restarted_runtime_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(15_000)
  use gate <- with_send_gate
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let original = app_test_helper.runtime_pid(sockets)
  let caller = process.self()
  let monitors = test_helper.monitor_count(caller)
  let messages = test_helper.mailbox_length(caller)

  let #(outcome, replacement_stops, wrapper_alive, wrapper_clean) =
    with_replacement(
      gate,
      original,
      fn() { beryl.app_runtime_pid(sockets) },
      fn() { beryl.stop(sockets) },
    )

  // The replacement was suspended until its mailbox was inspected. On the old
  // implementation this is 1: the named subject follows the replacement.
  replacement_stops |> should.equal(0)
  outcome |> should.equal(Error(beryl.StopTimeout))
  wrapper_alive |> should.be_true
  wrapper_clean |> should.be_true
  test_helper.monitor_count(caller) |> should.equal(monitors)
  test_helper.mailbox_length(caller) |> should.equal(messages)

  // The helper has resumed the replacement and disabled the breakpoint. A new
  // stop must work; the failed stop must not have poisoned wrapper state.
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  test_helper.monitor_count(caller) |> should.equal(monitors)
  test_helper.mailbox_length(caller) |> should.equal(messages)
}
