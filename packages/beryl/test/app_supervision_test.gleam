//// Nested-subtree lifecycle semantics for app-side dispatch systems
//// (ADR 0002 phase 2, task 2): the beryl runtime is a significant transient
//// child under a one-for-one subtree with `auto_shutdown`, so a graceful
//// `beryl.stop` tears down only beryl's subtree (runtime + optional limiter)
//// without restarting under, or disturbing, an embedding application's parent
//// and sibling children. A runtime crash restarts dispatch under the same
//// handle while the limiter survives, and connection owners that monitor the
//// accepting runtime close when it dies.

import app_heartbeat_test
import app_test_helper
import beryl
import beryl/app_supervisor
import beryl/internal
import beryl/pubsub
import beryl/runtime
import beryl/snapshot
import beryl/socket.{AcceptJoin, Broadcast, Join, Next}
import beryl/transport
import beryl/wire
import beryl/work_queue
import beryl_heirloom as heirloom
import gleam/erlang/atom
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleeunit/should
import test_helper
import unitest

type Gate

@external(erlang, "beryl_supervisor_test_ffi", "gate_new")
fn new_gate() -> Gate

@external(erlang, "beryl_supervisor_test_ffi", "gate_wait")
fn wait_for_gate(gate: Gate) -> Nil

@external(erlang, "beryl_supervisor_test_ffi", "gate_release")
fn release_gate(gate: Gate) -> Nil

@external(erlang, "beryl_supervisor_test_ffi", "active_child_count")
fn active_child_count(supervisor: process.Pid) -> Int

@external(erlang, "beryl_supervisor_test_ffi", "connection_limit_checkpoint_heir")
fn connection_limit_checkpoint_heir(
  limiter: process.Pid,
) -> Result(process.Pid, Nil)

type CheckpointValue

type CheckpointTable =
  heirloom.Table(String, CheckpointValue)

@external(erlang, "beryl_supervisor_test_ffi", "connection_limit_checkpoint_table")
fn checkpoint_table(limiter: process.Pid) -> Result(CheckpointTable, Nil)

@external(erlang, "beryl_supervisor_test_ffi", "with_suspended_subtree")
fn with_suspended_subtree(
  factory: process.Pid,
  action: fn(process.Pid, process.Pid) -> value,
) -> value

@external(erlang, "beryl_test_process_ffi", "with_suspended")
fn with_suspended(pid: process.Pid, action: fn() -> value) -> value

@external(erlang, "beryl_runtime_cleanup_test_ffi", "router_queue")
fn router_queue(router: process.Pid) -> work_queue.Queue(runtime.Message(Nil))

type StopDispatch {
  TeardownBroadcast(topic: String, event: String, payload: String)
  StopReply(app_supervisor.StopCompletion)
  PublicStopReply(Result(Nil, beryl.StopError))
}

// ── A trivial named sibling worker used to prove parent/sibling survival ────

fn start_sibling(
  name: process.Name(Nil),
) -> Result(actor.Started(process.Subject(Nil)), actor.StartError) {
  actor.new(0)
  |> actor.on_message(fn(state, _message) { actor.continue(state) })
  |> actor.named(name)
  |> actor.start
}

fn limiter_pid(sockets: beryl.Sockets) -> process.Pid {
  let assert Ok(pid) = beryl.app_limiter_pid(sockets)
  pid
}

fn admit(
  sockets: beryl.Sockets,
  owner: process.Pid,
  socket_id: String,
  close: fn() -> Nil,
) -> Result(Nil, Nil) {
  transport.admit_socket(
    sockets: sockets,
    owner: owner,
    socket_id: socket_id,
    send: fn(_message) { Ok(Nil) },
    send_binary: fn(_data) { Ok(Nil) },
    codec: None,
    seed: socket.empty_seed(),
    close: close,
  )
}

// ── stop targets only the beryl subtree ─────────────────────────────────────

pub fn stop_shuts_down_only_beryl_subtree_test() -> Nil {
  let sibling_name = process.new_name("sibling_worker")
  let assert Ok(#(sockets, beryl_spec)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(5),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  let sibling_spec = supervision.worker(fn() { start_sibling(sibling_name) })

  let assert Ok(root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(beryl_spec)
    |> static_supervisor.add(sibling_spec)
    |> static_supervisor.start()

  // Everything is up.
  test_helper.wait_until(
    fn() { beryl.app_runtime_pid(sockets) |> result.is_ok },
    2000,
    10,
  )
  let sibling_subject = process.named_subject(sibling_name)
  let assert Ok(sibling) = process.subject_owner(sibling_subject)
  let assert Ok(_) = beryl.app_limiter_pid(sockets)
  process.is_alive(app_test_helper.runtime_pid(sockets)) |> should.be_true

  // Stop only the beryl subtree.
  beryl.stop(sockets) |> should.equal(Ok(Nil))

  // beryl's runtime and limiter are gone and stay gone (the parent must not
  // restart the transient subtree after a graceful stop).
  beryl.app_runtime_pid(sockets) |> should.be_error
  beryl.app_limiter_pid(sockets) |> should.be_error
  process.sleep(100)
  beryl.app_runtime_pid(sockets) |> should.be_error

  // The sibling child and the application's root supervisor are untouched.
  process.is_alive(sibling) |> should.be_true
  process.is_alive(root.pid) |> should.be_true
}

// ── stop waits for the whole subtree (runtime + limiter) to terminate ───────

pub fn stop_waits_for_subtree_teardown_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(5),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  let limiter = limiter_pid(sockets)
  let runtime = app_test_helper.runtime_pid(sockets)
  let assert Ok(manager) = connection_limit_checkpoint_heir(limiter)
  let assert Ok(table) = checkpoint_table(limiter)

  beryl.stop(sockets) |> should.equal(Ok(Nil))

  // stop returned only once both subtree workers were down.
  process.is_alive(runtime) |> should.be_false
  process.is_alive(limiter) |> should.be_false
  process.is_alive(manager) |> should.be_false
  heirloom.exists(table) |> should.be_false
}

pub fn stop_waits_for_socket_factory_and_lifecycle_owner_test() -> Nil {
  use <- unitest.tag("serial")
  list.each([False, True], fn(with_limiter) {
    let config = beryl.config(wire.phoenix_codec())
    let config = case with_limiter {
      True -> beryl.with_max_connections(config, 5)
      False -> config
    }
    let assert Ok(sockets) =
      app_test_helper.start_app(
        config,
        init: app_test_helper.accepting_init,
        update: app_test_helper.accepting_update,
      )
    let runtime = app_test_helper.runtime_pid(sockets)
    let assert Ok(factory) = beryl.app_socket_factory_pid(sockets)
    let stopped = process.new_subject()
    let #(supervisor, owner) =
      with_suspended_subtree(factory, fn(supervisor, owner) {
        let _stopper =
          process.spawn_unlinked(fn() {
            process.send(stopped, beryl.stop(sockets))
          })
        test_helper.wait_until(fn() { !process.is_alive(runtime) }, 2000, 5)
        process.receive(stopped, 200) |> should.be_error
        process.is_alive(factory) |> should.be_true
        process.is_alive(owner) |> should.be_true
        #(supervisor, owner)
      })
    process.receive(stopped, 5000) |> should.equal(Ok(Ok(Nil)))
    process.is_alive(factory) |> should.be_false
    process.is_alive(supervisor) |> should.be_false
    process.is_alive(owner) |> should.be_false
  })
}

pub fn timed_out_stop_drops_late_completion_and_monitors_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(15_000)
  list.each([False, True], fn(with_limiter) {
    let config = beryl.config(wire.phoenix_codec())
    let config = case with_limiter {
      True -> beryl.with_max_connections(config, 5)
      False -> config
    }
    let assert Ok(#(sockets, specification)) =
      beryl.supervised(
        config,
        init: app_test_helper.accepting_init,
        update: app_test_helper.accepting_update,
      )
    let assert Ok(root) =
      static_supervisor.new(static_supervisor.OneForOne)
      |> static_supervisor.add(specification)
      |> static_supervisor.start()
    let runtime = app_test_helper.runtime_pid(sockets)
    let assert Ok(factory) = beryl.app_socket_factory_pid(sockets)
    let caller = process.self()
    let monitors = test_helper.monitor_count(caller)
    let messages = test_helper.mailbox_length(caller)
    let #(supervisor, owner, monitor) =
      with_suspended_subtree(factory, fn(supervisor, owner) {
        beryl.stop(sockets) |> should.equal(Error(beryl.StopTimeout))
        test_helper.monitor_count(caller) |> should.equal(monitors)
        test_helper.mailbox_length(caller) |> should.equal(messages)
        process.is_alive(runtime) |> should.be_false
        process.is_alive(factory) |> should.be_true
        process.is_alive(owner) |> should.be_true

        // A second caller must not replace the first stop's completion.
        beryl.stop(sockets) |> should.equal(Error(beryl.NotRunning))
        test_helper.monitor_count(caller) |> should.equal(monitors)
        test_helper.mailbox_length(caller) |> should.equal(messages)
        #(supervisor, owner, process.monitor(owner))
      })
    let assert Ok(_) =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(down) { down })
      |> process.selector_receive(2000)
    process.is_alive(factory) |> should.be_false
    process.is_alive(supervisor) |> should.be_false
    process.is_alive(owner) |> should.be_false
    process.is_alive(root.pid) |> should.be_true
    beryl.app_runtime_pid(sockets) |> should.be_error
    beryl.app_socket_factory_pid(sockets) |> should.be_error
    beryl.app_limiter_pid(sockets) |> should.be_error
    test_helper.monitor_count(caller) |> should.equal(monitors)
    test_helper.mailbox_length(caller) |> should.equal(messages)
  })
}

pub fn stop_acceptance_timeout_cleans_up_and_allows_later_stop_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let assert Ok(factory) = beryl.app_socket_factory_pid(sockets)
  let caller = process.self()
  let monitors = test_helper.monitor_count(caller)
  let messages = test_helper.mailbox_length(caller)
  with_suspended_subtree(factory, fn(_supervisor, owner) {
    test_helper.suspend_process(owner)
    let outcome =
      internal.rescue(fn() {
        beryl.stop(sockets) |> should.equal(Error(beryl.StopTimeout))
        test_helper.monitor_count(caller) |> should.equal(monitors)
        test_helper.mailbox_length(caller) |> should.equal(messages)
      })
    test_helper.resume_process(owner)
    outcome |> should.equal(Ok(Nil))
  })
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  test_helper.monitor_count(caller) |> should.equal(monitors)
  test_helper.mailbox_length(caller) |> should.equal(messages)
}

pub fn heartbeat_then_stop_acceptance_preserves_caller_mailbox_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let caller = process.self()
  let monitors = test_helper.monitor_count(caller)
  let messages = test_helper.mailbox_length(caller)
  // Preserve the fixture order from serial seed 1904618459.
  app_heartbeat_test.active_socket_survives_while_stale_peer_is_evicted_test()
  stop_acceptance_timeout_cleans_up_and_allows_later_stop_test()
  test_helper.monitor_count(caller) |> should.equal(monitors)
  test_helper.mailbox_length(caller) |> should.equal(messages)
}

// ── the limiter survives a runtime crash but stops with the subtree ─────────

pub fn limiter_survives_runtime_restart_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_connection_rate_per_ip(per_second: 1, burst: 1),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  let limiter = limiter_pid(sockets)
  let old_runtime = app_test_helper.runtime_pid(sockets)
  let assert Ok(permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.10")
  transport.release_connection_slot(permit)

  // Crash the runtime abnormally; the transient significant child restarts.
  process.kill(old_runtime)

  // The exhausted IP bucket remains live while dispatch restarts.
  transport.acquire_connection_slot(sockets, "192.0.2.10")
  |> should.be_error

  test_helper.wait_until(
    fn() {
      case beryl.app_runtime_pid(sockets) {
        Ok(pid) -> pid != old_runtime
        Error(Nil) -> False
      }
    },
    2000,
    10,
  )

  // A runtime restart does not restart the limiter: same pid and rate state.
  limiter_pid(sockets) |> should.equal(limiter)
  process.is_alive(limiter) |> should.be_true

  // Stopping the subtree still tears the (surviving) limiter down.
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  process.is_alive(limiter) |> should.be_false
}

pub fn limiter_restart_preserves_connection_state_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(1)
        |> beryl.with_max_connections(2)
        |> beryl.with_connection_rate_per_ip(per_second: 1, burst: 2),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  let rate_ip = "192.0.2.20"
  let assert Ok(first) = transport.acquire_connection_slot(sockets, rate_ip)
  transport.release_connection_slot(first)
  let assert Ok(second) = transport.acquire_connection_slot(sockets, rate_ip)
  transport.release_connection_slot(second)

  let count_ip = "192.0.2.21"
  let assert Ok(counted) = transport.acquire_connection_slot(sockets, count_ip)
  let bound = process.new_subject()
  let caller = process.self()
  let holder =
    process.spawn(fn() {
      let caller_monitor = process.monitor(caller)
      let finish = process.new_subject()
      transport.bind_connection_slot(counted) |> should.equal(Ok(Nil))
      process.send(bound, finish)
      process.new_selector()
      |> process.select(finish)
      |> process.select_specific_monitor(caller_monitor, fn(_) { Nil })
      |> process.selector_receive(10_000)
      |> should.equal(Ok(Nil))
      process.demonitor_process(caller_monitor)
    })
  let holder_monitor = process.monitor(holder)
  let assert Ok(finish) = process.receive(bound, 1000)

  let old_limiter = limiter_pid(sockets)
  let assert Ok(table) = checkpoint_table(old_limiter)
  let assert Ok(manager) = connection_limit_checkpoint_heir(old_limiter)
  heirloom.lookup(table, "state") |> should.equal(Error(heirloom.AccessDenied))
  process.kill(old_limiter)
  test_helper.wait_until(
    fn() {
      case beryl.app_limiter_pid(sockets) {
        Ok(pid) -> pid != old_limiter && checkpoint_table(pid) == Ok(table)
        Error(Nil) -> False
      }
    },
    2000,
    10,
  )
  checkpoint_table(limiter_pid(sockets)) |> should.equal(Ok(table))
  heirloom.owner(table) |> should.equal(Ok(limiter_pid(sockets)))
  connection_limit_checkpoint_heir(limiter_pid(sockets))
  |> should.equal(Ok(manager))
  heirloom.lookup(table, "state") |> should.equal(Error(heirloom.AccessDenied))

  // The exhausted bucket and bound live count both survive worker replacement.
  transport.acquire_connection_slot(sockets, rate_ip) |> should.be_error
  transport.acquire_connection_slot(sockets, count_ip) |> should.be_error
  let assert Ok(other) =
    transport.acquire_connection_slot(sockets, "192.0.2.23")
  transport.acquire_connection_slot(sockets, "192.0.2.24") |> should.be_error

  // Explicit release and remonitoring both work after replacement.
  transport.release_connection_slot(other)
  process.send(finish, Nil)
  process.new_selector()
  |> process.select_specific_monitor(holder_monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> should.equal(Ok(Nil))
  let reclaimed = process.new_subject()
  test_helper.wait_until(
    fn() {
      case transport.acquire_connection_slot(sockets, count_ip) {
        Ok(permit) -> {
          process.send(reclaimed, permit)
          True
        }
        Error(Nil) -> False
      }
    },
    1000,
    1,
  )
  let assert Ok(reclaimed_permit) = process.receive(reclaimed, 0)
  transport.release_connection_slot(reclaimed_permit)

  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn replacement_subtree_owns_a_fresh_checkpoint_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let assert Ok(#(sockets, beryl_spec)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(1),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(beryl_spec)
    |> static_supervisor.start()

  test_helper.wait_until(
    fn() { beryl.app_limiter_pid(sockets) |> result.is_ok },
    2000,
    10,
  )
  let old_limiter = limiter_pid(sockets)
  let assert Ok(_old_permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.22")
  let assert Ok(old_heir) = connection_limit_checkpoint_heir(old_limiter)
  let assert Ok(old_table) = checkpoint_table(old_limiter)

  let runtime1 = app_test_helper.runtime_pid(sockets)
  process.kill(runtime1)
  let runtime2 = wait_for_new_runtime(sockets, runtime1)
  process.kill(runtime2)
  let runtime3 = wait_for_new_runtime(sockets, runtime2)
  process.kill(runtime3)
  let runtime4 = wait_for_new_runtime(sockets, runtime3)
  process.kill(runtime4)
  test_helper.wait_until(
    fn() {
      case beryl.app_limiter_pid(sockets) {
        Ok(pid) -> pid != old_limiter && result.is_ok(checkpoint_table(pid))
        Error(Nil) -> False
      }
    },
    2000,
    10,
  )

  let replacement_limiter = limiter_pid(sockets)
  let assert Ok(replacement_table) = checkpoint_table(replacement_limiter)
  replacement_table |> should.not_equal(old_table)
  heirloom.exists(old_table) |> should.be_false
  process.is_alive(old_heir) |> should.be_false
  // The replacement generation does not inherit the old live connection.
  let assert Ok(replacement_permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.22")
  transport.release_connection_slot(replacement_permit)

  let assert Ok(next) = transport.acquire_connection_slot(sockets, "192.0.2.22")
  limiter_pid(sockets) |> should.equal(replacement_limiter)
  transport.release_connection_slot(next)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn checkpoint_manager_crash_restarts_limiter_with_empty_state_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(1)
        |> beryl.with_max_connections(1)
        |> beryl.with_connection_rate_per_ip(per_second: 1, burst: 1),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let runtime = app_test_helper.runtime_pid(sockets)
  let factory = socket_factory_pid(sockets)
  let limiter = limiter_pid(sockets)
  let assert Ok(manager) = connection_limit_checkpoint_heir(limiter)
  let assert Ok(table) = checkpoint_table(limiter)
  let assert Ok(old_permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.30")
  process.kill(manager)
  test_helper.wait_until(
    fn() {
      case beryl.app_limiter_pid(sockets) {
        Ok(replacement) ->
          replacement != limiter && checkpoint_table(replacement) != Error(Nil)
        Error(Nil) -> False
      }
    },
    2000,
    1,
  )
  let replacement = limiter_pid(sockets)
  let assert Ok(new_manager) = connection_limit_checkpoint_heir(replacement)
  let assert Ok(new_table) = checkpoint_table(replacement)
  new_manager |> should.not_equal(manager)
  new_table |> should.not_equal(table)
  heirloom.exists(table) |> should.be_false
  process.is_alive(limiter) |> should.be_false
  beryl.app_runtime_pid(sockets) |> should.equal(Ok(runtime))
  socket_factory_pid(sockets) |> should.equal(factory)
  let assert Ok(new_permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.30")
  transport.release_connection_slot(old_permit)
  transport.acquire_connection_slot(sockets, "192.0.2.31")
  |> should.equal(Error(Nil))
  transport.release_connection_slot(new_permit)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  process.is_alive(new_manager) |> should.be_false
  heirloom.exists(new_table) |> should.be_false
}

pub fn checkpoint_subtree_restart_exhaustion_restores_admission_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(1),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let runtime = app_test_helper.runtime_pid(sockets)
  let factory = socket_factory_pid(sockets)
  let limiter = limiter_pid(sockets)
  let assert Ok(manager) = connection_limit_checkpoint_heir(limiter)
  let assert Ok(table) = checkpoint_table(limiter)
  let assert Ok(old_permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.40")
  let replacement =
    list.fold(list.repeat(Nil, 4), limiter, fn(previous, _) {
      process.kill(previous)
      test_helper.wait_until(
        fn() {
          case beryl.app_limiter_pid(sockets) {
            Ok(pid) -> pid != previous && result.is_ok(checkpoint_table(pid))
            Error(Nil) -> False
          }
        },
        2000,
        1,
      )
      limiter_pid(sockets)
    })
  process.is_alive(manager) |> should.be_false
  heirloom.exists(table) |> should.be_false
  beryl.app_runtime_pid(sockets) |> should.equal(Ok(runtime))
  socket_factory_pid(sockets) |> should.equal(factory)
  let assert Ok(permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.40")
  transport.release_connection_slot(old_permit)
  transport.acquire_connection_slot(sockets, "192.0.2.40") |> should.be_error
  transport.release_connection_slot(permit)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  process.is_alive(replacement) |> should.be_false
}

// ── a runtime crash while stopping does not poison later lifecycle events ──

pub fn runtime_crash_during_stop_recovers_and_second_stop_succeeds_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  let recovered_runtime = crash_runtime_during_stop(sockets)
  process.is_alive(recovered_runtime) |> should.be_true

  beryl.stop(sockets) |> should.equal(Ok(Nil))
  process.is_alive(recovered_runtime) |> should.be_false
  beryl.app_runtime_pid(sockets) |> should.be_error
}

pub fn unresponsive_socket_stop_returns_timeout_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let gate = new_gate()
  let stop_entered = process.new_subject()
  let stop_result = process.new_subject()

  admit(sockets, app_test_helper.runtime_pid(sockets), "stuck-stop", fn() {
    process.send(stop_entered, Nil)
    wait_for_gate(gate)
  })
  |> should.equal(Ok(Nil))

  let _stopper =
    process.spawn(fn() {
      let monitors = test_helper.monitor_count(process.self())
      let messages = test_helper.mailbox_length(process.self())
      let outcome = beryl.stop(sockets)
      test_helper.monitor_count(process.self()) |> should.equal(monitors)
      test_helper.mailbox_length(process.self()) |> should.equal(messages)
      process.send(stop_result, outcome)
    })

  process.receive(stop_entered, 1000) |> should.equal(Ok(Nil))
  process.receive(stop_result, 4000)
  |> should.equal(Ok(Error(beryl.StopTimeout)))
  release_gate(gate)
}

pub fn runtime_crash_during_stop_does_not_hide_later_exhaustion_test() -> Nil {
  use <- unitest.tag("serial")
  let assert Ok(#(sockets, beryl_spec)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(5),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let assert Ok(root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(beryl_spec)
    |> static_supervisor.start()

  test_helper.wait_until(
    fn() { beryl.app_runtime_pid(sockets) |> result.is_ok },
    2000,
    10,
  )
  let original_limiter = limiter_pid(sockets)
  let runtime2 = crash_runtime_during_stop(sockets)

  // The crash during stop counts as the first failure in the nested
  // supervisor's restart window. Three more rapid crashes must therefore
  // exhaust it and restart the whole beryl subtree under the application root.
  process.kill(runtime2)
  let runtime3 = wait_for_new_runtime(sockets, runtime2)
  process.kill(runtime3)
  let runtime4 = wait_for_new_runtime(sockets, runtime3)
  process.kill(runtime4)

  test_helper.wait_until(
    fn() {
      case beryl.app_limiter_pid(sockets), beryl.app_runtime_pid(sockets) {
        Ok(limiter), Ok(runtime) ->
          limiter != original_limiter && runtime != runtime4
        Ok(_), Error(_) | Error(_), Ok(_) | Error(_), Error(_) -> False
      }
    },
    3000,
    10,
  )

  process.is_alive(root.pid) |> should.be_true
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

fn crash_runtime_during_stop(sockets: beryl.Sockets) -> process.Pid {
  let gate = new_gate()
  let stop_entered = process.new_subject()
  let stop_result = process.new_subject()
  let old_runtime = app_test_helper.runtime_pid(sockets)

  admit(
    sockets,
    app_test_helper.runtime_pid(sockets),
    "crash-during-stop",
    fn() {
      process.send(stop_entered, Nil)
      wait_for_gate(gate)
    },
  )
  |> should.equal(Ok(Nil))

  let _stopper =
    process.spawn(fn() {
      let monitors = test_helper.monitor_count(process.self())
      let messages = test_helper.mailbox_length(process.self())
      let outcome = beryl.stop(sockets)
      test_helper.monitor_count(process.self()) |> should.equal(monitors)
      test_helper.mailbox_length(process.self()) |> should.equal(messages)
      process.send(stop_result, outcome)
    })

  process.receive(stop_entered, 1000) |> should.equal(Ok(Nil))
  process.kill(old_runtime)
  process.receive(stop_result, 2000)
  |> should.equal(Ok(Error(beryl.StopTimeout)))

  wait_for_new_runtime(sockets, old_runtime)
}

// ── restart-intensity exhaustion is escalated to the application root ──────

pub fn restart_intensity_exhaustion_restarts_outer_subtree_test() -> Nil {
  use <- unitest.tag("serial")
  let assert Ok(#(sockets, beryl_spec)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(5),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  let assert Ok(root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(beryl_spec)
    |> static_supervisor.start()

  test_helper.wait_until(
    fn() { beryl.app_runtime_pid(sockets) |> result.is_ok },
    2000,
    10,
  )

  let original_limiter = limiter_pid(sockets)
  let runtime1 = app_test_helper.runtime_pid(sockets)
  process.kill(runtime1)
  let runtime2 = wait_for_new_runtime(sockets, runtime1)
  process.kill(runtime2)
  let runtime3 = wait_for_new_runtime(sockets, runtime2)
  process.kill(runtime3)
  let runtime4 = wait_for_new_runtime(sockets, runtime3)

  // The fourth rapid crash exceeds the nested supervisor's intensity of
  // three. The lifecycle wrapper converts its `shutdown` into an abnormal
  // exit, so the application root restarts the whole subtree.
  process.kill(runtime4)
  test_helper.wait_until(
    fn() {
      case beryl.app_limiter_pid(sockets), beryl.app_runtime_pid(sockets) {
        Ok(limiter), Ok(runtime) ->
          limiter != original_limiter && runtime != runtime4
        Ok(_), Error(_) | Error(_), Ok(_) | Error(_), Error(_) -> False
      }
    },
    3000,
    10,
  )

  let recovered_runtime = app_test_helper.runtime_pid(sockets)
  limiter_pid(sockets) |> should.not_equal(original_limiter)

  // The original name-backed Sockets handle is re-registered and usable.
  admit(sockets, app_test_helper.runtime_pid(sockets), "after-exhaustion", fn() {
    Nil
  })
  |> should.equal(Ok(Nil))
  process.is_alive(recovered_runtime) |> should.be_true

  // Intentional stop still terminates normally, so the outer transient child
  // stays down instead of undoing beryl.stop.
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  process.sleep(100)
  beryl.app_runtime_pid(sockets) |> should.be_error
  beryl.app_limiter_pid(sockets) |> should.be_error
  process.is_alive(root.pid) |> should.be_true
}

fn wait_for_new_runtime(
  sockets: beryl.Sockets,
  old_runtime: process.Pid,
) -> process.Pid {
  test_helper.wait_until(
    fn() {
      case beryl.app_runtime_pid(sockets) {
        Ok(pid) -> pid != old_runtime
        Error(Nil) -> False
      }
    },
    2000,
    10,
  )
  app_test_helper.runtime_pid(sockets)
}

// ── a runtime crash closes connections that monitor the accepting runtime ──

pub fn runtime_crash_closes_owned_connection_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  let closed = process.new_subject()
  let ready = process.new_subject()

  // Simulate a transport connection process: it monitors the runtime that
  // accepted it before registration and closes when that exact runtime dies.
  let _connection =
    process.spawn(fn() {
      case transport.runtime_pid(sockets) {
        Ok(pid) -> {
          let monitor = process.monitor(pid)
          let selector =
            process.new_selector()
            |> process.select_specific_monitor(monitor, fn(_down) { Nil })
          process.send(ready, Nil)
          let _ = process.selector_receive(selector, 2000)
          process.send(closed, Nil)
        }
        Error(_) -> Nil
      }
    })

  // Wait for the monitor-installation handshake rather than sleeping.
  process.receive(ready, 1000) |> should.equal(Ok(Nil))
  process.kill(app_test_helper.runtime_pid(sockets))

  // The owned connection observed the runtime's death and closed itself.
  process.receive(closed, 2000) |> should.equal(Ok(Nil))
}

// ── an update crash closes the affected socket through its close callback ───

fn capturing_init(
  senders: process.Subject(socket.Sender(Nil)),
) -> fn(socket.ConnectInfo(Nil)) -> #(Nil, List(socket.Effect)) {
  fn(info: socket.ConnectInfo(Nil)) {
    process.send(senders, info.self)
    #(Nil, [])
  }
}

fn crashing_update(model: Nil, event: socket.Input(Nil)) -> socket.Next(Nil) {
  case event {
    Join(_, _, ref) -> Next(model, [AcceptJoin(ref, None)])
    socket.Info(_) -> panic as "boom"
    socket.Message(..) | socket.Binary(..) | socket.Closed(..) ->
      Next(model, [])
  }
}

pub fn update_crash_runs_socket_close_callback_test() -> Nil {
  let senders = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: capturing_init(senders),
      update: crashing_update,
    )

  let closed = process.new_subject()
  let owner = app_test_helper.runtime_pid(sockets)
  admit(sockets, owner, "s1", fn() { process.send(closed, Nil) })
  |> should.equal(Ok(Nil))
  let assert Ok(sender) = process.receive(senders, 1000)

  // Drive an app-info event into the crashing update; the runtime rescues the
  // crash, tears the socket down, and runs its registered close callback.
  let assert Ok(_) = socket.notify(sender, Nil)

  process.receive(closed, 1000) |> should.equal(Ok(Nil))
  // The runtime itself survives the rescued crash and keeps serving.
  process.is_alive(app_test_helper.runtime_pid(sockets)) |> should.be_true
}

pub fn failed_registration_closes_connection_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: fn(_info: socket.ConnectInfo(Nil)) { panic as "init failed" },
      update: app_test_helper.accepting_update,
    )
  let closed = process.new_subject()

  admit(sockets, app_test_helper.runtime_pid(sockets), "failed-init", fn() {
    process.send(closed, Nil)
  })
  |> should.be_error

  process.receive(closed, 1000) |> should.equal(Ok(Nil))
  process.is_alive(app_test_helper.runtime_pid(sockets)) |> should.be_true
}

pub fn stale_runtime_owner_cannot_register_with_successor_test() -> Nil {
  let initialized = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: fn(info: socket.ConnectInfo(Nil)) {
        process.send(initialized, info.socket_id)
        #(Nil, [])
      },
      update: app_test_helper.accepting_update,
    )
  let assert Ok(old_runtime) = transport.runtime_pid(sockets)
  let monitor = process.monitor(old_runtime)
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_down) { Nil })

  process.kill(old_runtime)
  process.selector_receive(selector, 2000) |> should.equal(Ok(Nil))
  test_helper.wait_until(
    fn() {
      case beryl.app_runtime_pid(sockets) {
        Ok(pid) -> pid != old_runtime
        Error(Nil) -> False
      }
    },
    2000,
    10,
  )

  let closed = process.new_subject()
  admit(sockets, old_runtime, "stale-owner", fn() { process.send(closed, Nil) })
  |> should.be_error
  process.receive(closed, 1000) |> should.equal(Ok(Nil))
  process.receive(initialized, 100) |> should.be_error
  process.is_alive(app_test_helper.runtime_pid(sockets)) |> should.be_true
}

pub fn timed_out_admission_cannot_register_or_apply_init_effects_test() -> Nil {
  let initialized = process.new_subject()
  let init_entered = process.new_subject()
  let gate = new_gate()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(1),
      init: fn(info: socket.ConnectInfo(Nil)) {
        case info.socket_id {
          "late" -> {
            process.send(init_entered, Nil)
            wait_for_gate(gate)
            #(Nil, [
              Broadcast("room:a", "late_init_effect", json.object([])),
            ])
          }
          _ -> {
            process.send(initialized, #(info.socket_id, info.self))
            #(Nil, [])
          }
        }
      },
      update: fn(model, input) {
        case input {
          Join(_, _, ref) -> Next(model, [AcceptJoin(ref, None)])
          socket.Message(..)
          | socket.Binary(..)
          | socket.Closed(..)
          | socket.Info(..) -> Next(model, [])
        }
      },
    )

  let observer_frames = app_test_helper.connect(sockets, "observer")
  let assert Ok(#("observer", _observer)) = process.receive(initialized, 1000)
  app_test_helper.join(
    sockets,
    "observer",
    "room:a",
    "jr-observer",
    "r-observer",
  )
  let _join_reply = app_test_helper.recv(observer_frames)

  let admission_result = process.new_subject()
  let connection_closed = process.new_subject()
  let late_frames = process.new_subject()
  let _connection =
    process.spawn(fn() {
      let assert Ok(permit) =
        transport.acquire_connection_slot(sockets, "203.0.113.10")
      let assert Ok(Nil) = transport.bind_connection_slot(permit)
      let assert Ok(owner) = transport.runtime_pid(sockets)
      let result =
        transport.admit_socket(
          sockets: sockets,
          owner: owner,
          socket_id: "late",
          send: fn(frame) {
            process.send(late_frames, frame)
            Ok(Nil)
          },
          send_binary: fn(_data) { Ok(Nil) },
          codec: None,
          seed: socket.empty_seed(),
          close: fn() {
            transport.release_connection_slot(permit)
            process.send(connection_closed, Nil)
          },
        )
      process.send(admission_result, result)
    })

  process.receive(init_entered, 1000) |> should.equal(Ok(Nil))
  process.receive(admission_result, 1500)
  |> should.equal(Ok(Error(Nil)))
  process.receive(connection_closed, 1000) |> should.equal(Ok(Nil))

  let assert Ok(reclaimed) =
    transport.acquire_connection_slot(sockets, "203.0.113.10")
  transport.release_connection_slot(reclaimed)

  release_gate(gate)
  let _fresh_frames = app_test_helper.connect(sockets, "fresh")
  let assert Ok(#(initialized_socket, _fresh_sender)) =
    process.receive(initialized, 1000)
  initialized_socket |> should.equal("fresh")
  process.receive(initialized, 100) |> should.be_error
  app_test_helper.recv_none(observer_frames)

  app_test_helper.join(sockets, "late", "room:a", "jr-late", "r-late")
  process.receive(late_frames, 100) |> should.be_error
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

// ── transport connection ownership status ───────────────────────────────────

pub fn runtime_pid_reports_alive_when_running_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  transport.runtime_pid(sockets)
  |> should.equal(Ok(app_test_helper.runtime_pid(sockets)))

  let assert Ok(_) = beryl.stop(sockets)
  Nil
}

pub fn runtime_pid_unavailable_before_start_test() -> Nil {
  let assert Ok(#(sockets, _spec)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  // The runtime is not running yet: a new connection cannot be owned, so the
  // transport must refuse it rather than admit a dead socket.
  transport.runtime_pid(sockets) |> should.be_error
}

// ── the embedded subtree dies with the application root ─────────────────────

pub fn application_root_shutdown_tears_down_beryl_subtree_test() -> Nil {
  let assert Ok(#(sockets, beryl_spec)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(5),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let assert Ok(root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(beryl_spec)
    |> static_supervisor.start()
  test_helper.wait_until(
    fn() { beryl.app_runtime_pid(sockets) |> result.is_ok },
    2000,
    10,
  )
  let runtime = app_test_helper.runtime_pid(sockets)
  let limiter = limiter_pid(sockets)
  let assert Ok(manager) = connection_limit_checkpoint_heir(limiter)
  let assert Ok(table) = checkpoint_table(limiter)

  // The application root goes down; the embedded beryl subtree, linked under
  // it, is torn down with it (unlink first so the test process survives).
  process.unlink(root.pid)
  process.kill(root.pid)

  test_helper.wait_until(fn() { !process.is_alive(runtime) }, 2000, 10)
  process.is_alive(runtime) |> should.be_false
  process.is_alive(limiter) |> should.be_false
  test_helper.wait_until(fn() { !process.is_alive(manager) }, 2000, 1)
  heirloom.exists(table) |> should.be_false
  beryl.app_runtime_pid(sockets) |> should.be_error
}

// ── parent exit stops the nested supervisor through the lifecycle owner ────

type ShutdownTarget {
  Responsive
  AlreadyDead
  Unresponsive
}

pub fn lifecycle_owner_parent_shutdown_stops_supervisor_test() -> Nil {
  check_lifecycle_owner_parent_shutdown(Responsive)
}

pub fn lifecycle_owner_parent_shutdown_accepts_dead_supervisor_test() -> Nil {
  check_lifecycle_owner_parent_shutdown(AlreadyDead)
}

pub fn lifecycle_owner_parent_shutdown_forces_unresponsive_supervisor_test() -> Nil {
  use <- unitest.tag("serial")
  check_lifecycle_owner_parent_shutdown(Unresponsive)
}

fn check_lifecycle_owner_parent_shutdown(target: ShutdownTarget) -> Nil {
  use <- test_helper.with_isolated_caller(10_000)
  let nested = process.new_subject()
  let assert Ok(owner) =
    app_supervisor.start(
      process.new_name("shutdown_owner"),
      fn(_) { Error(Nil) },
      fn() {
        let assert Ok(started) =
          static_supervisor.new(static_supervisor.OneForOne)
          |> static_supervisor.start()
        case target {
          Responsive -> Nil
          AlreadyDead -> kill_connection(started.pid)
          Unresponsive -> test_helper.suspend_process(started.pid)
        }
        process.send(nested, started.pid)
        Ok(started)
      },
    )
  let assert Ok(supervisor) = process.receive(nested, 1000)
  let caller = process.self()
  let monitors = test_helper.monitor_count(caller)
  let messages = test_helper.mailbox_length(caller)
  let owner_monitor = process.monitor(owner.pid)
  let supervisor_monitor = process.monitor(supervisor)

  process.send_abnormal_exit(owner.pid, atom.create("shutdown"))
  let supervisor_reason = case target {
    Responsive -> process.Abnormal(atom.to_dynamic(atom.create("shutdown")))
    AlreadyDead -> process.Abnormal(atom.to_dynamic(atom.create("noproc")))
    Unresponsive -> process.Killed
  }
  list.each(
    [
      #(owner_monitor, owner.pid, process.Normal),
      #(supervisor_monitor, supervisor, supervisor_reason),
    ],
    fn(expected) {
      process.new_selector()
      |> process.select_specific_monitor(expected.0, fn(down) { down })
      |> process.selector_receive(7000)
      |> should.equal(
        Ok(process.ProcessDown(expected.0, expected.1, expected.2)),
      )
      process.demonitor_process(expected.0)
    },
  )

  process.is_alive(owner.pid) |> should.be_false
  process.is_alive(supervisor) |> should.be_false
  test_helper.monitor_count(caller) |> should.equal(monitors)
  test_helper.mailbox_length(caller) |> should.equal(messages)
}

// ── a partial startup failure leaks no beryl processes ──────────────────────

pub fn partial_startup_failure_tears_down_beryl_subtree_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let assert Ok(#(sockets, beryl_spec)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(5),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  // A sibling that always fails to start. The supervisor tears down the
  // already-started beryl subtree and exits, so the doomed startup is run in
  // an unlinked child process to keep its failure signal off the test.
  let checkpoint = process.new_subject()
  let failing =
    supervision.worker(fn() -> Result(
      actor.Started(process.Subject(Nil)),
      actor.StartError,
    ) {
      let limiter = limiter_pid(sockets)
      let assert Ok(manager) = connection_limit_checkpoint_heir(limiter)
      let assert Ok(table) = checkpoint_table(limiter)
      process.send(checkpoint, #(manager, table))
      Error(actor.InitFailed("intentional"))
    })
  process.spawn_unlinked(fn() {
    let _ =
      static_supervisor.new(static_supervisor.OneForOne)
      |> static_supervisor.add(beryl_spec)
      |> static_supervisor.add(failing)
      |> static_supervisor.start()
    Nil
  })
  let assert Ok(#(manager, table)) = process.receive(checkpoint, 2000)

  // Whether or not the doomed supervisor reported an error, no beryl runtime
  // or limiter is left running.
  test_helper.wait_until(
    fn() { beryl.app_runtime_pid(sockets) |> result.is_error },
    3000,
    20,
  )
  beryl.app_runtime_pid(sockets) |> should.be_error
  beryl.app_limiter_pid(sockets) |> should.be_error
  test_helper.wait_until(fn() { !process.is_alive(manager) }, 2000, 1)
  heirloom.exists(table) |> should.be_false
}

// ── stop waits for the runtime even with no limiter ─────────────────────────

pub fn stop_without_limiter_waits_for_runtime_teardown_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  // No connection limit is configured, so there is no limiter in the subtree.
  beryl.app_limiter_pid(sockets) |> should.be_error
  let runtime = app_test_helper.runtime_pid(sockets)

  beryl.stop(sockets) |> should.equal(Ok(Nil))

  // stop still waited for the runtime itself to terminate before returning.
  process.is_alive(runtime) |> should.be_false
}

// ── stop leaves no registered name or live process behind ───────────────────

pub fn stop_leaves_no_registered_name_or_process_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(3),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let runtime = app_test_helper.runtime_pid(sockets)
  let limiter = limiter_pid(sockets)

  beryl.stop(sockets) |> should.equal(Ok(Nil))

  // Both processes are gone and their registered names no longer resolve.
  process.is_alive(runtime) |> should.be_false
  process.is_alive(limiter) |> should.be_false
  beryl.app_runtime_pid(sockets) |> should.be_error
  beryl.app_limiter_pid(sockets) |> should.be_error
  // The system is fully gone: a fresh connection cannot be admitted.
  transport.acquire_connection_slot(sockets, "1.2.3.4") |> should.be_error
}

// ── the socket factory owns the socket actors (ADR 0005) ────────────────────

fn socket_factory_pid(sockets: beryl.Sockets) -> process.Pid {
  let assert Ok(pid) = beryl.app_socket_factory_pid(sockets)
  pid
}

fn connected_sockets(sockets: beryl.Sockets) -> Int {
  case snapshot.get(sockets) {
    Ok(current_snapshot) -> snapshot.connected_sockets(current_snapshot)
    Error(_) -> -1
  }
}

fn connect_owned_socket(
  sockets: beryl.Sockets,
  socket_id: String,
  frames: process.Subject(String),
  closed: process.Subject(Nil),
) -> process.Pid {
  let admitted = process.new_subject()
  let connection =
    process.spawn(fn() {
      let assert Ok(permit) =
        transport.acquire_connection_slot(sockets, "127.0.0.1")
      transport.bind_connection_slot(permit) |> should.equal(Ok(Nil))
      let assert Ok(owner) = transport.runtime_pid(sockets)
      let result =
        transport.admit_socket(
          sockets: sockets,
          owner: owner,
          socket_id: socket_id,
          send: fn(frame) {
            process.send(frames, frame)
            Ok(Nil)
          },
          send_binary: fn(_) { Ok(Nil) },
          codec: None,
          seed: socket.empty_seed(),
          close: fn() { process.send(closed, Nil) },
        )
      process.send(admitted, result)
      process.sleep_forever()
    })
  process.receive(admitted, 1000) |> should.equal(Ok(Ok(Nil)))
  connection
}

fn kill_connection(connection: process.Pid) -> Nil {
  let monitor = process.monitor(connection)
  process.unlink(connection)
  process.kill(connection)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> should.equal(Ok(Nil))
  process.demonitor_process(monitor)
}

pub fn admitted_transport_owner_exit_closes_joined_socket_test() -> Nil {
  use <- unitest.tag("serial")
  check_admitted_owner_exit(False)
}

pub fn normal_disconnect_and_owner_exit_close_join_once_test() -> Nil {
  use <- unitest.tag("serial")
  check_admitted_owner_exit(True)
}

fn check_admitted_owner_exit(disconnect_first: Bool) -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let closed = process.new_subject()
  let close_gate = new_gate()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(2)
        |> beryl.with_heartbeat(60_000),
      init: fn(info: socket.ConnectInfo(Nil)) { #(info.socket_id, []) },
      update: fn(model, input) {
        case input {
          Join(_, _, ref) -> Next(model, [AcceptJoin(ref, None)])
          socket.Closed(topic, reason) -> {
            process.send(closed, #(model, topic, reason))
            case model {
              "owned" -> wait_for_gate(close_gate)
              _ -> Nil
            }
            Next(model, [])
          }
          socket.Message(..) | socket.Binary(..) | socket.Info(..) ->
            Next(model, [])
        }
      },
    )
  let assert Ok(healthy_permit) =
    transport.acquire_connection_slot(sockets, "127.0.0.1")
  transport.bind_connection_slot(healthy_permit) |> should.equal(Ok(Nil))
  let healthy_frames = app_test_helper.connect(sockets, "healthy")
  app_test_helper.join_ok(
    sockets,
    healthy_frames,
    "healthy",
    "room:a",
    "healthy-join",
    "healthy-ref",
  )

  let frames = process.new_subject()
  let transport_closed = process.new_subject()
  let connection =
    connect_owned_socket(sockets, "owned", frames, transport_closed)
  app_test_helper.join_ok(sockets, frames, "owned", "room:a", "jr-1", "r-1")
  connected_sockets(sockets) |> should.equal(2)
  transport.acquire_connection_slot(sockets, "127.0.0.1") |> should.be_error

  case disconnect_first {
    True -> {
      transport.socket_disconnected(sockets, "owned")
      process.receive(closed, 1000)
      |> should.equal(Ok(#("owned", "room:a", socket.Normal)))
    }
    False -> Nil
  }
  kill_connection(connection)
  case disconnect_first {
    False ->
      process.receive(closed, 1000)
      |> should.equal(Ok(#("owned", "room:a", socket.Normal)))
    True -> Nil
  }
  release_gate(close_gate)
  process.receive(transport_closed, 1000) |> should.equal(Ok(Nil))
  let factory = socket_factory_pid(sockets)
  test_helper.wait_until(
    fn() { connected_sockets(sockets) == 1 && active_child_count(factory) == 1 },
    1000,
    10,
  )
  let assert Ok(current) = snapshot.get(sockets)
  snapshot.joined_socket_topic_pairs(current) |> should.equal(1)
  active_child_count(factory) |> should.equal(1)
  process.receive(closed, 100) |> should.be_error
  process.receive(transport_closed, 0) |> should.be_error

  let assert Ok(replacement_permit) =
    transport.acquire_connection_slot(sockets, "127.0.0.1")
  transport.bind_connection_slot(replacement_permit) |> should.equal(Ok(Nil))
  let replacement_frames = app_test_helper.connect(sockets, "replacement")
  app_test_helper.route(
    sockets,
    "replacement",
    "[null,\"replacement-ref\",\"phoenix\",\"heartbeat\",{}]",
  )
  app_test_helper.recv(replacement_frames)
  |> string.contains("replacement-ref")
  |> should.be_true
  beryl.broadcast(sockets, "room:a", "still-connected", json.null())
  |> should.equal(Ok(Nil))
  app_test_helper.recv(healthy_frames)
  |> string.contains("still-connected")
  |> should.be_true

  beryl.stop(sockets) |> should.equal(Ok(Nil))
  process.receive(closed, 1000)
  |> should.equal(Ok(#("healthy", "room:a", socket.Shutdown)))
  transport.release_connection_slot(healthy_permit)
  transport.release_connection_slot(replacement_permit)
}

pub fn pending_admission_owner_exit_removes_booting_socket_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let gate = new_gate()
  let entered = process.new_subject()
  let closed = process.new_subject()
  let transport_closed = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: fn(_info: socket.ConnectInfo(Nil)) {
        process.send(entered, Nil)
        wait_for_gate(gate)
        #(Nil, [])
      },
      update: fn(model, input) {
        case input {
          socket.Closed(topic, reason) -> {
            process.send(closed, #(topic, reason))
            Next(model, [])
          }
          Join(_, _, _)
          | socket.Message(..)
          | socket.Binary(..)
          | socket.Info(..) -> Next(model, [])
        }
      },
    )
  let connection =
    process.spawn(fn() {
      admit(sockets, app_test_helper.runtime_pid(sockets), "booting", fn() {
        process.send(transport_closed, Nil)
      })
    })
  process.receive(entered, 1000) |> should.equal(Ok(Nil))
  let factory = socket_factory_pid(sockets)
  active_child_count(factory) |> should.equal(1)

  kill_connection(connection)
  test_helper.wait_until(fn() { active_child_count(factory) == 0 }, 1000, 10)
  test_helper.wait_until(fn() { connected_sockets(sockets) == 0 }, 1000, 10)
  release_gate(gate)
  process.receive(transport_closed, 1000) |> should.equal(Ok(Nil))
  process.receive(closed, 100) |> should.be_error
  process.receive(transport_closed, 0) |> should.be_error
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn owner_exit_drains_accepted_router_and_socket_work_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let gate = new_gate()
  let messages = process.new_subject()
  let closed = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: fn(model, input) {
        case input {
          Join(_, _, ref) -> Next(model, [AcceptJoin(ref, None)])
          socket.Message(_, event, _, _) -> {
            process.send(messages, event)
            case event {
              "first" -> wait_for_gate(gate)
              _ -> Nil
            }
            Next(model, [])
          }
          socket.Closed(topic, reason) -> {
            process.send(closed, #(topic, reason))
            Next(model, [])
          }
          socket.Binary(..) | socket.Info(..) -> Next(model, [])
        }
      },
    )
  let frames = process.new_subject()
  let transport_closed = process.new_subject()
  let connection =
    connect_owned_socket(sockets, "owned", frames, transport_closed)
  app_test_helper.join_ok(sockets, frames, "owned", "room:a", "jr-1", "r-1")
  app_test_helper.push(sockets, "owned", "room:a", "first", "r-2")
  process.receive(messages, 1000) |> should.equal(Ok("first"))

  // The second accepted event is still in the router when owner loss arrives.
  let runtime = app_test_helper.runtime_pid(sockets)
  test_helper.suspend_process(runtime)
  app_test_helper.push(sockets, "owned", "room:a", "second", "r-3")
  kill_connection(connection)
  test_helper.resume_process(runtime)
  process.receive(closed, 0) |> should.be_error
  release_gate(gate)

  process.receive(messages, 1000) |> should.equal(Ok("second"))
  process.receive(closed, 1000) |> should.equal(Ok(#("room:a", socket.Normal)))
  process.receive(transport_closed, 1000) |> should.equal(Ok(Nil))
  test_helper.wait_until(fn() { connected_sockets(sockets) == 0 }, 1000, 10)
  process.receive(messages, 0) |> should.be_error
  process.receive(closed, 100) |> should.be_error
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn socket_factory_crash_closes_sockets_and_recovers_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  let closed = process.new_subject()
  let runtime = app_test_helper.runtime_pid(sockets)
  admit(sockets, runtime, "factory-a", fn() {
    process.send(closed, "factory-a")
  })
  |> should.equal(Ok(Nil))
  admit(sockets, runtime, "factory-b", fn() {
    process.send(closed, "factory-b")
  })
  |> should.equal(Ok(Nil))

  // Both socket actors are owned children of the shared factory.
  let factory = socket_factory_pid(sockets)
  active_child_count(factory) |> should.equal(2)

  process.kill(factory)

  // The factory took its whole socket population with it, and the router
  // swept both actors through its monitors and closed their transports.
  let assert Ok(first) = process.receive(closed, 2000)
  let assert Ok(second) = process.receive(closed, 2000)
  [first, second]
  |> list.sort(string.compare)
  |> should.equal(["factory-a", "factory-b"])
  test_helper.wait_until(fn() { connected_sockets(sockets) == 0 }, 2000, 10)
  connected_sockets(sockets) |> should.equal(0)

  // Only the factory restarted: the permanent child comes back under the same
  // name while the router keeps running.
  test_helper.wait_until(
    fn() {
      case beryl.app_socket_factory_pid(sockets) {
        Ok(pid) -> pid != factory && process.is_alive(pid)
        Error(Nil) -> False
      }
    },
    2000,
    10,
  )
  let recovered = socket_factory_pid(sockets)
  recovered |> should.not_equal(factory)
  beryl.app_runtime_pid(sockets) |> should.equal(Ok(runtime))
  active_child_count(recovered) |> should.equal(0)

  // New connections are accepted, and are children of the replacement.
  admit(sockets, runtime, "after-factory-crash", fn() { Nil })
  |> should.equal(Ok(Nil))
  active_child_count(recovered) |> should.equal(1)
  connected_sockets(sockets) |> should.equal(1)

  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn cancelled_admission_leaves_no_booting_factory_child_test() -> Nil {
  let gate = new_gate()
  let init_entered = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: fn(_info: socket.ConnectInfo(Nil)) {
        process.send(init_entered, Nil)
        wait_for_gate(gate)
        #(Nil, [])
      },
      update: app_test_helper.accepting_update,
    )

  let factory = socket_factory_pid(sockets)
  let admission_result = process.new_subject()
  let connection_closed = process.new_subject()
  let _connection =
    process.spawn(fn() {
      let assert Ok(owner) = transport.runtime_pid(sockets)
      process.send(
        admission_result,
        transport.admit_socket(
          sockets: sockets,
          owner: owner,
          socket_id: "cancelled",
          send: fn(_message) { Ok(Nil) },
          send_binary: fn(_data) { Ok(Nil) },
          codec: None,
          seed: socket.empty_seed(),
          close: fn() { process.send(connection_closed, Nil) },
        ),
      )
    })

  // Phase one is done: the actor exists as a factory child while it is still
  // booting, before the application `init` has registered anything.
  process.receive(init_entered, 1000) |> should.equal(Ok(Nil))
  active_child_count(factory) |> should.equal(1)

  // The transport's admission wait expires and cancels the token.
  process.receive(admission_result, 2000) |> should.equal(Ok(Error(Nil)))
  process.receive(connection_closed, 1000) |> should.equal(Ok(Nil))

  // The booting actor finds its admission cancelled and stops instead of
  // leaking as a never-admitted child of the factory.
  release_gate(gate)
  test_helper.wait_until(fn() { active_child_count(factory) == 0 }, 2000, 10)
  active_child_count(factory) |> should.equal(0)
  test_helper.wait_until(fn() { connected_sockets(sockets) == 0 }, 2000, 10)
  connected_sockets(sockets) |> should.equal(0)

  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn stop_drains_socket_actors_before_stopping_the_factory_test() -> Nil {
  let closes = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: fn(model, input) {
        case input {
          socket.Closed(topic, reason) -> {
            process.send(closes, #(topic, reason))
            Next(model, [])
          }
          Join(_, _, ref) -> Next(model, [AcceptJoin(ref, None)])
          socket.Message(..) | socket.Binary(..) | socket.Info(..) ->
            Next(model, [])
        }
      },
    )

  let transport_closed = process.new_subject()
  let frames =
    app_test_helper.connect_with_close(sockets, "drained", fn() {
      process.send(transport_closed, Nil)
    })
  app_test_helper.join_ok(sockets, frames, "drained", "room:a", "jr-1", "r-1")
  let factory = socket_factory_pid(sockets)
  active_child_count(factory) |> should.equal(1)

  beryl.stop(sockets) |> should.equal(Ok(Nil))

  // The socket actor ran its shutdown teardown before the factory was
  // stopped: a factory shutdown that preceded the drain would have killed the
  // actor without ever delivering `Closed`.
  process.receive(closes, 1000)
  |> should.equal(Ok(#("room:a", socket.Shutdown)))
  process.receive(transport_closed, 1000) |> should.equal(Ok(Nil))

  // The factory is then torn down with the rest of the subtree.
  test_helper.wait_until(fn() { !process.is_alive(factory) }, 2000, 10)
  process.is_alive(factory) |> should.be_false
  beryl.app_socket_factory_pid(sockets) |> should.be_error
}

/// Regression #759: the last actor's terminal signal must not overtake its
/// accepted teardown outputs, even when all three wait in the router queue.
pub fn stop_drains_last_socket_broadcasts_before_completion_test() -> Nil {
  use <- unitest.tag("serial")
  list.each([False, True], check_last_socket_broadcast_drain)
}

fn check_last_socket_broadcast_drain(public_stop: Bool) -> Nil {
  use <- test_helper.with_isolated_caller(10_000)
  let gate = new_gate()
  let entered = process.new_subject()
  let actor_started = process.new_subject()
  let transport_closed = process.new_subject()
  let topic = "room:last-socket-teardown"
  let assert Ok(instance) =
    pubsub.start(pubsub.config_with_scope("last_socket_teardown_regression_759"))
  let subscriber = pubsub.subscriber(instance)
  pubsub.join(subscriber, topic) |> should.equal(Ok(Nil))
  let assert Ok(#(sockets, specification)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec()) |> beryl.with_pubsub(instance),
      init: fn(_info: socket.ConnectInfo(Nil)) {
        process.send(actor_started, process.self())
        #(Nil, [])
      },
      update: fn(model, input) {
        case input {
          Join(_, _, ref) -> Next(model, [AcceptJoin(ref, None)])
          socket.Closed(closed_topic, reason) -> {
            process.send(entered, #(closed_topic, reason))
            wait_for_gate(gate)
            Next(model, [
              Broadcast(topic, "first", json.string("one")),
              Broadcast(topic, "second", json.string("two")),
              Broadcast(topic, "third", json.string("three")),
            ])
          }
          socket.Message(..) | socket.Binary(..) | socket.Info(..) ->
            Next(model, [])
        }
      },
    )
  // Direct Stop bypasses the lifecycle owner's intentional-stop bookkeeping.
  // Do not restart this fixture when that owner observes subtree shutdown.
  let assert Ok(root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(supervision.restart(
      specification,
      supervision.Temporary,
    ))
    |> static_supervisor.start()
  let frames =
    app_test_helper.connect_with_close(sockets, "last", fn() {
      process.send(transport_closed, Nil)
    })
  let assert Ok(socket_actor) = process.receive(actor_started, 1000)
  let actor_monitor = process.monitor(socket_actor)
  app_test_helper.join_ok(sockets, frames, "last", topic, "jr-last", "r-last")
  let router = app_test_helper.runtime_pid(sockets)
  let router_monitor = process.monitor(router)
  let factory = socket_factory_pid(sockets)
  let factory_monitor = process.monitor(factory)
  let queue = router_queue(router)
  let reply = process.new_subject()
  let public_reply = process.new_subject()
  let selector =
    process.new_selector()
    |> pubsub.selecting(subscriber, fn(message) {
      TeardownBroadcast(
        message.topic,
        message.event,
        json.to_string(message.payload),
      )
    })
    |> process.select_map(reply, StopReply)
    |> process.select_map(public_reply, PublicStopReply)

  case public_stop {
    True -> {
      let _stopper =
        process.spawn(fn() { process.send(public_reply, beryl.stop(sockets)) })
      Nil
    }
    False ->
      work_queue.send(queue, runtime.Stop(reply)) |> should.equal(Ok(Nil))
  }
  process.receive(entered, 1000)
  |> should.equal(Ok(#(topic, socket.Shutdown)))
  with_suspended(router, fn() {
    let assert Ok(baseline) = work_queue.snapshot(queue)
    // The already-dequeued Stop may still hold its credit until the next turn.
    list.contains([0, 1], baseline.items) |> should.be_true
    release_gate(gate)
    let assert Ok(process.ProcessDown(monitor, pid, _)) =
      process.new_selector()
      |> process.select_specific_monitor(actor_monitor, fn(down) { down })
      |> process.selector_receive(1000)
    monitor |> should.equal(actor_monitor)
    pid |> should.equal(socket_actor)
    process.demonitor_process(actor_monitor)
    let assert Ok(queued) = work_queue.snapshot(queue)
    queued.items |> should.equal(baseline.items + 3)
    queued.rejected |> should.equal(baseline.rejected)
    process.selector_receive(selector, 0) |> should.be_error
  })

  // One selector preserves the router's send order across raw PubSub messages
  // and the completion subject; separate receives could skip an early reply.
  list.each(
    [#("first", "\"one\""), #("second", "\"two\""), #("third", "\"three\"")],
    fn(expected) {
      process.selector_receive(selector, 1000)
      |> should.equal(Ok(TeardownBroadcast(topic, expected.0, expected.1)))
    },
  )
  let expected_completion = case public_stop {
    True -> PublicStopReply(Ok(Nil))
    False -> StopReply(app_supervisor.StopCompleted)
  }
  process.selector_receive(selector, 1000)
  |> should.equal(Ok(expected_completion))
  process.selector_receive(selector, 0) |> should.be_error
  process.receive(transport_closed, 1000) |> should.equal(Ok(Nil))
  list.each([router_monitor, factory_monitor], fn(monitor) {
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
    |> should.be_ok
    process.demonitor_process(monitor)
  })
  // Public completion cannot be requested after this direct internal stop:
  // its runtime is gone. Explicitly clean up the non-restarting fixture root.
  beryl.stop(sockets) |> should.equal(Error(beryl.NotRunning))
  pubsub.leave(subscriber, topic) |> should.equal(Ok(Nil))
  kill_connection(root.pid)
}

// ── transport close during `Booting` discards init effects (ADR 0005) ──────

pub fn cancelled_admission_during_booting_discards_init_effects_test() -> Nil {
  let gate = new_gate()
  let init_entered = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: fn(info: socket.ConnectInfo(Nil)) {
        case info.socket_id {
          "cancelled-with-effects" -> {
            process.send(init_entered, Nil)
            wait_for_gate(gate)
            #(Nil, [Broadcast("room:a", "leak", json.string("leaked"))])
          }
          _ -> #(Nil, [])
        }
      },
      update: app_test_helper.accepting_update,
    )

  // A bystander already joined to the topic the cancelled init would
  // broadcast to: if the cancelled `init`'s effects ever leaked into the
  // runtime, this socket would see the broadcast frame.
  let frames = app_test_helper.connect(sockets, "bystander")
  app_test_helper.join_ok(sockets, frames, "bystander", "room:a", "jr-0", "r-0")

  let factory = socket_factory_pid(sockets)
  active_child_count(factory) |> should.equal(1)

  let admission_result = process.new_subject()
  let connection_closed = process.new_subject()
  let _connection =
    process.spawn(fn() {
      let assert Ok(owner) = transport.runtime_pid(sockets)
      process.send(
        admission_result,
        transport.admit_socket(
          sockets: sockets,
          owner: owner,
          socket_id: "cancelled-with-effects",
          send: fn(_message) { Ok(Nil) },
          send_binary: fn(_data) { Ok(Nil) },
          codec: None,
          seed: socket.empty_seed(),
          close: fn() { process.send(connection_closed, Nil) },
        ),
      )
    })

  // Phase one is done: the actor exists as a factory child while `init` is
  // still running, before it has registered anything.
  process.receive(init_entered, 1000) |> should.equal(Ok(Nil))
  active_child_count(factory) |> should.equal(2)

  // The transport's admission wait expires and closes the connection while
  // `init` is still running -- a transport close/disconnect during
  // `Booting`.
  process.receive(admission_result, 2000) |> should.equal(Ok(Error(Nil)))
  process.receive(connection_closed, 1000) |> should.equal(Ok(Nil))

  release_gate(gate)

  // The cancelled actor stops instead of leaking as a factory child, and its
  // `init` effects -- queued behind the cancellation check -- never apply:
  // the bystander never sees the broadcast.
  test_helper.wait_until(fn() { active_child_count(factory) == 1 }, 2000, 10)
  active_child_count(factory) |> should.equal(1)
  app_test_helper.recv_none(frames)

  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

// ── graceful stop drains a `Booting` socket alongside an `Active` one ──────
// (ADR 0005)

pub fn stop_drains_active_and_booting_socket_actors_test() -> Nil {
  let gate = new_gate()
  let init_entered = process.new_subject()
  let closes = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: fn(info: socket.ConnectInfo(Nil)) {
        case info.socket_id {
          "booting" -> {
            process.send(init_entered, Nil)
            wait_for_gate(gate)
            Nil
          }
          _ -> Nil
        }
        #(Nil, [])
      },
      update: fn(model, input) {
        case input {
          socket.Closed(topic, reason) -> {
            process.send(closes, #(topic, reason))
            Next(model, [])
          }
          Join(_, _, ref) -> Next(model, [AcceptJoin(ref, None)])
          socket.Message(..) | socket.Binary(..) | socket.Info(..) ->
            Next(model, [])
        }
      },
    )

  let transport_closed = process.new_subject()
  let frames =
    app_test_helper.connect_with_close(sockets, "active", fn() {
      process.send(transport_closed, Nil)
    })
  app_test_helper.join_ok(sockets, frames, "active", "room:a", "jr-1", "r-1")

  let factory = socket_factory_pid(sockets)
  active_child_count(factory) |> should.equal(1)

  // A second connection whose `init` is gated: it stays `Booting`.
  let admission_result = process.new_subject()
  let booting_closed = process.new_subject()
  let _connection =
    process.spawn(fn() {
      let assert Ok(owner) = transport.runtime_pid(sockets)
      process.send(
        admission_result,
        transport.admit_socket(
          sockets: sockets,
          owner: owner,
          socket_id: "booting",
          send: fn(_message) { Ok(Nil) },
          send_binary: fn(_data) { Ok(Nil) },
          codec: None,
          seed: socket.empty_seed(),
          close: fn() { process.send(booting_closed, Nil) },
        ),
      )
    })
  process.receive(init_entered, 1000) |> should.equal(Ok(Nil))
  active_child_count(factory) |> should.equal(2)

  // `stop` blocks until the whole subtree drains, so it runs in its own
  // process.
  let stop_result = process.new_subject()
  process.spawn(fn() { process.send(stop_result, beryl.stop(sockets)) })

  // The drain waits for every socket actor to finish shutdown phase one
  // before it tears any of them down: the already-`Active` socket's
  // `Closed` and transport close have not fired while its sibling is still
  // `Booting`.
  process.receive(closes, 150) |> should.be_error
  process.receive(transport_closed, 150) |> should.be_error

  release_gate(gate)

  // The booting socket finishes `init`, registers, and immediately reports
  // its own shutdown phase one; only then does the drain proceed for both
  // sockets.
  process.receive(admission_result, 2000) |> should.equal(Ok(Ok(Nil)))
  process.receive(booting_closed, 1000) |> should.equal(Ok(Nil))
  process.receive(closes, 1000)
  |> should.equal(Ok(#("room:a", socket.Shutdown)))
  process.receive(transport_closed, 1000) |> should.equal(Ok(Nil))

  // `stop` completes with its documented result once the drain finishes.
  process.receive(stop_result, 2000) |> should.equal(Ok(Ok(Nil)))

  // No booting factory child is left behind; the whole subtree is gone.
  test_helper.wait_until(fn() { !process.is_alive(factory) }, 2000, 10)
  process.is_alive(factory) |> should.be_false
  beryl.app_socket_factory_pid(sockets) |> should.be_error
}
