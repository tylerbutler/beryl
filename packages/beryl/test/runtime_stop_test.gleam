//// Shutdown acknowledgement regressions and an opt-in native workload.
//// Run the workload with `gleam run -m runtime_stop_test`.

import app_test_helper
import beryl/runtime
import beryl/socket
import beryl/transport
import beryl/work_queue
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None}
import gleeunit/should
import runtime_cleanup_workload as cleanup
import test_helper
import unitest

@external(erlang, "beryl_runtime_cleanup_test_ffi", "router_subject")
fn router_subject(router: process.Pid) -> process.Subject(runtime.Message(Nil))

@external(erlang, "beryl_runtime_cleanup_test_ffi", "assert_stop_phase")
fn assert_stop_phase(
  router: process.Pid,
  outstanding: List(process.Pid),
  phase_two_started: Bool,
) -> Nil

@external(erlang, "beryl_runtime_cleanup_test_ffi", "with_suspended_actors")
fn with_suspended_actors(
  actors: List(process.Pid),
  action: fn() -> value,
) -> value

@external(erlang, "beryl_runtime_cleanup_test_ffi", "reductions")
fn reductions(router: process.Pid) -> Int

fn sync(subject: process.Subject(runtime.Message(Nil))) -> Nil {
  let reply = process.new_subject()
  process.send(subject, runtime.GetStats(fn(_) { process.send(reply, Nil) }))
  process.receive(reply, 1000) |> should.equal(Ok(Nil))
}

fn begin_stop(fixture: cleanup.Fixture) -> Nil {
  let reply = process.new_subject()
  let barrier = process.new_subject()
  work_queue.send(fixture.queue, runtime.Stop(reply)) |> should.equal(Ok(Nil))
  work_queue.send(
    fixture.queue,
    runtime.GetStats(fn(_) { process.send(barrier, Nil) }),
  )
  |> should.equal(Ok(Nil))
  process.receive(barrier, 1000) |> should.equal(Ok(Nil))
}

pub fn acknowledgements_and_actor_exits_advance_stop_once_test() -> Nil {
  use <- unitest.tag("serial")
  list.each([False, True], check_stop)
}

fn check_stop(actor_exits: Bool) -> Nil {
  use <- test_helper.with_isolated_caller(10_000)
  use fixture <- cleanup.with_fixture(False, app_test_helper.accepting_init)
  let first = cleanup.connect(fixture, "first")
  let second = cleanup.connect(fixture, "second")
  let subject = router_subject(fixture.router)
  use <- with_suspended_actors([first.actor, second.actor])
  // Before Stop, even an owned PID must not count as finalized.
  process.send(subject, runtime.StopPhaseDone(first.actor))
  sync(subject)
  begin_stop(fixture)
  assert_stop_phase(fixture.router, [first.actor, second.actor], False)
  process.send(subject, runtime.StopPhaseDone(process.self()))
  process.send(subject, runtime.StopPhaseDone(first.actor))
  process.send(subject, runtime.StopPhaseDone(first.actor))
  sync(subject)
  assert_stop_phase(fixture.router, [second.actor], False)
  case actor_exits {
    True -> {
      let monitor = process.monitor(second.actor)
      process.kill(second.actor)
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(down) { down })
      |> process.selector_receive(1000)
      |> should.be_ok
      // The router's monitor signal can arrive after our own.
      cleanup.await_counts(fixture, #(1, 0, 0))
    }
    False -> process.send(subject, runtime.StopPhaseDone(second.actor))
  }
  sync(subject)
  assert_stop_phase(fixture.router, [], True)
  process.send(subject, runtime.StopPhaseDone(first.actor))
  process.send(subject, runtime.StopPhaseDone(process.self()))
  sync(subject)
  assert_stop_phase(fixture.router, [], True)
}

pub fn booting_actor_exit_releases_phase_one_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let entered = process.new_subject()
  let gate = process.new_subject()
  use fixture <- cleanup.with_fixture(False, fn(info: socket.ConnectInfo(Nil)) {
    case info.socket_id {
      "booting" -> {
        process.send(entered, process.self())
        process.receive_forever(gate)
      }
      _ -> Nil
    }
    #(Nil, [])
  })
  let active = cleanup.connect(fixture, "active")
  let admission = process.new_subject()
  let _owner =
    process.spawn(fn() {
      process.send(
        admission,
        transport.admit_socket(
          fixture.sockets,
          owner: fixture.router,
          socket_id: "booting",
          send: fn(_) { Ok(Nil) },
          send_binary: fn(_) { Ok(Nil) },
          codec: None,
          seed: socket.empty_seed(),
          close: fn() { process.send(fixture.closed, "booting") },
        ),
      )
    })
  let assert Ok(booting) = process.receive(entered, 1000)
  let subject = router_subject(fixture.router)
  use <- with_suspended_actors([active.actor])
  begin_stop(fixture)
  process.send(subject, runtime.StopPhaseDone(active.actor))
  sync(subject)
  assert_stop_phase(fixture.router, [booting], False)
  process.kill(booting)
  cleanup.await_counts(fixture, #(1, 0, 0))
  assert_stop_phase(fixture.router, [], True)
  process.receive(fixture.closed, 1000) |> should.equal(Ok("booting"))
  process.receive(admission, 1000) |> should.equal(Ok(Error(Nil)))
}

fn sample(population: Int) -> Int {
  let output = process.new_subject()
  test_helper.with_isolated_caller(30_000, fn() {
    let used = {
      use fixture <- cleanup.with_fixture(False, app_test_helper.accepting_init)
      let connections =
        int.range(0, population, [], fn(connections, index) {
          [cleanup.connect(fixture, int.to_string(index)), ..connections]
        })
      let actors = list.map(connections, fn(connection) { connection.actor })
      let subject = router_subject(fixture.router)
      use <- with_suspended_actors(actors)
      begin_stop(fixture)
      let before = reductions(fixture.router)
      list.each(actors, fn(pid) {
        process.send(subject, runtime.StopPhaseDone(pid))
      })
      sync(subject)
      let used = reductions(fixture.router) - before
      // State inspection stays outside the measured interval. Suspended actors
      // cannot close or acknowledge on their own during the measurement.
      assert_stop_phase(fixture.router, [], True)
      used
    }
    process.send(output, used)
  })
  let assert Ok(used) = process.receive(output, 1000)
  used
}

/// Measure real router turns, including the single phase-two fan-out.
/// Setup, initial Stop, actor teardown, and state assertions are excluded.
pub fn main() -> Nil {
  let samples =
    list.map([16, 64, 256, 1024], fn(population) {
      json.object([
        #("sockets", json.int(population)),
        #(
          "router_reductions",
          json.array(
            list.map([1, 2, 3], fn(_) { sample(population) }),
            json.int,
          ),
        ),
      ])
    })
  json.object([
    #("workload", json.string("shutdown_acknowledgements")),
    #("samples", json.array(samples, fn(sample) { sample })),
  ])
  |> json.to_string
  |> io.println
}
