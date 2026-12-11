import app_test_helper
import beryl
import beryl/app_supervisor
import beryl/presence
import beryl/pubsub
import beryl/runtime
import beryl/socket
import beryl/wire
import beryl/work_queue
import gleam/erlang/process
import gleam/json
import gleam/option.{None}
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleeunit/should
import test_helper
import unitest

@external(erlang, "beryl_timer_test_ffi", "with_timer_trace")
fn with_timer_trace(pid: process.Pid, action: fn() -> value) -> value

@external(erlang, "beryl_timer_test_ffi", "next_timer")
fn next_timer(
  pid: process.Pid,
  message: message,
  timeout: Int,
) -> Result(#(process.Subject(message), process.Timer, Int), Nil)

@external(erlang, "beryl_timer_test_ffi", "next_presence_timer")
fn next_presence_timer(
  pid: process.Pid,
  kind: String,
  timeout: Int,
) -> Result(#(process.Subject(presence.Message), process.Timer, Int), Nil)

@external(erlang, "beryl_timer_test_ffi", "pending_timer")
fn pending_timer(timer: process.Timer) -> Bool

@external(erlang, "beryl_timer_test_ffi", "deadline_barrier")
fn deadline_barrier(timer: process.Timer, timeout: Int) -> Result(Nil, Nil)

@external(erlang, "beryl_timer_test_ffi", "queued_presence_tick_count")
fn queued_presence_tick_count(
  pid: process.Pid,
  subject: process.Subject(presence.Message),
  kind: String,
) -> Int

@external(erlang, "beryl_timer_test_ffi", "trace_caller_exit_cleanup")
fn trace_caller_exit_cleanup() -> Nil

@external(erlang, "beryl_runtime_cleanup_test_ffi", "router_queue")
fn router_queue(router: process.Pid) -> work_queue.Queue(runtime.Message(Nil))

fn barrier(milliseconds: Int) -> Nil {
  let reached = process.new_subject()
  let _timer = process.send_after(reached, milliseconds, Nil)
  process.receive(reached, milliseconds + 1000) |> should.equal(Ok(Nil))
}

fn await_exit(monitor: process.Monitor) -> Nil {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down })
  |> process.selector_receive(1000)
  |> should.be_ok
  process.demonitor_process(monitor)
}

/// A timed-out isolated caller leaves no tracing state for the next test.
pub fn killed_timer_tracer_cleans_its_session_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  trace_caller_exit_cleanup()
}

/// The successor finishes teardown after its predecessor's real deadline.
pub fn replacement_router_gets_its_own_drain_deadline_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let entered = process.new_subject()
  let closed = process.new_subject()
  let actor_started = process.new_subject()
  let assert Ok(#(sockets, specification)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec()),
      init: fn(_info: socket.ConnectInfo(Nil)) {
        process.send(actor_started, process.self())
        #(Nil, [])
      },
      update: fn(model, input) {
        case input {
          socket.Join(_, _, reference) ->
            socket.Next(model, [socket.AcceptJoin(reference, None)])
          socket.Closed(topic, socket.Shutdown) -> {
            let release = process.new_subject()
            process.send(entered, #(topic, release))
            process.receive(release, 5000) |> should.equal(Ok(Nil))
            process.send(closed, topic)
            socket.Next(model, [])
          }
          _ -> socket.Next(model, [])
        }
      },
    )
  let assert Ok(root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(supervision.restart(
      specification,
      supervision.Temporary,
    ))
    |> static_supervisor.start()
  let old_frames = app_test_helper.connect(sockets, "old")
  let assert Ok(old_socket) = process.receive(actor_started, 1000)
  app_test_helper.join_ok(sockets, old_frames, "old", "room:old", "j1", "r1")
  let old_router = app_test_helper.runtime_pid(sockets)
  let old_monitor = process.monitor(old_router)
  let socket_monitor = process.monitor(old_socket)
  let old_reply = process.new_subject()
  let #(old_target, _old_timer, delay) =
    with_timer_trace(old_router, fn() {
      work_queue.send(router_queue(old_router), runtime.Stop(old_reply))
      |> should.equal(Ok(Nil))
      let assert Ok(timer) = next_timer(old_router, runtime.StopTimedOut, 1000)
      timer
    })
  // PID-targeted timers are cancelled on exit. Use a caller-owned marker to
  // cross the old wall-clock deadline even when that cancellation is correct.
  let old_deadline = process.new_subject()
  let _marker = process.send_after(old_deadline, delay + 100, Nil)
  let assert Ok(#("room:old", _old_release)) = process.receive(entered, 1000)
  barrier(1000)
  process.kill(old_router)
  await_exit(old_monitor)
  await_exit(socket_monitor)
  test_helper.wait_until(
    fn() {
      case beryl.app_runtime_pid(sockets) {
        Ok(pid) -> pid != old_router
        Error(_) -> False
      }
    },
    1000,
    5,
  )
  let new_router = app_test_helper.runtime_pid(sockets)
  let frames = app_test_helper.connect(sockets, "new")
  let assert Ok(new_socket) = process.receive(actor_started, 1000)
  let new_socket_monitor = process.monitor(new_socket)
  app_test_helper.join_ok(sockets, frames, "new", "room:new", "j2", "r2")
  let reply = process.new_subject()
  let #(_, new_timer, _) =
    with_timer_trace(new_router, fn() {
      work_queue.send(router_queue(new_router), runtime.Stop(reply))
      |> should.equal(Ok(Nil))
      let assert Ok(timer) = next_timer(new_router, runtime.StopTimedOut, 1000)
      timer
    })
  let assert Ok(#("room:new", release)) = process.receive(entered, 1000)
  process.receive(old_deadline, delay + 1000) |> should.equal(Ok(Nil))
  pending_timer(new_timer) |> should.be_true
  process.is_alive(new_socket) |> should.be_true
  process.receive(reply, 0) |> should.equal(Error(Nil))
  process.send(release, Nil)
  process.receive(closed, 1000) |> should.equal(Ok("room:new"))
  process.receive(reply, 1000)
  |> should.equal(Ok(app_supervisor.StopCompleted))
  // The timer retains the old PID, but the same public handle finds the new one.
  process.subject_owner(old_target) |> should.equal(Ok(old_router))
  await_exit(new_socket_monitor)
  process.receive(old_reply, 0) |> should.equal(Error(Nil))
  process.unlink(root.pid)
  let root_monitor = process.monitor(root.pid)
  process.kill(root.pid)
  await_exit(root_monitor)
}

/// Snapshot requests do not acquire a second chain after restart.
pub fn presence_restart_does_not_inherit_broadcast_chain_test() -> Nil {
  use <- unitest.tag("serial")
  check_presence_timer("broadcast")
}

/// Retention checks do not acquire a second chain after restart.
pub fn presence_restart_does_not_inherit_retirement_chain_test() -> Nil {
  use <- unitest.tag("serial")
  check_presence_timer("retirement")
}

/// Queue recovery keeps its own schedule after restart.
pub fn presence_restart_does_not_inherit_recovery_chain_test() -> Nil {
  use <- unitest.tag("serial")
  check_presence_timer("recovery")
}

fn check_presence_timer(kind: String) -> Nil {
  use <- test_helper.with_isolated_caller(10_000)
  let config =
    presence.default_config("timer-generation-" <> kind)
    |> presence.with_pubsub(pubsub.config_with_scope(
      "presence_timer_generation_" <> kind,
    ))
    |> presence.with_broadcast_interval(600)
  let #(handle, specification) = presence.supervised(config)
  let assert Ok(root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()
  let assert Ok(old_owner) = process.subject_owner(presence.subject(handle))
  let #(old_target, old_timer, delay) =
    with_timer_trace(old_owner, fn() {
      let assert Ok(timer) = next_presence_timer(old_owner, kind, 2000)
      timer
    })
  let monitor = process.monitor(old_owner)
  process.kill(old_owner)
  await_exit(monitor)
  test_helper.wait_until(
    fn() {
      case process.subject_owner(presence.subject(handle)) {
        Ok(pid) ->
          pid != old_owner && result.is_ok(presence.queue_snapshot(handle))
        Error(_) -> False
      }
    },
    1000,
    5,
  )
  let assert Ok(owner) = process.subject_owner(presence.subject(handle))
  // A named mutation round trip also drains the initial broadcast turn.
  let assert Ok(_) =
    presence.track(handle, "room:timer", "user", "socket", json.null())
  process.subject_owner(presence.subject(handle)) |> should.equal(Ok(owner))
  let #(own_target, own_timer, _) =
    with_timer_trace(owner, fn() {
      let assert Ok(timer) = next_presence_timer(owner, kind, delay + 1000)
      timer
    })
  test_helper.suspend_process(owner)
  deadline_barrier(old_timer, delay + 1000) |> should.equal(Ok(Nil))
  deadline_barrier(own_timer, delay + 1000) |> should.equal(Ok(Nil))
  barrier(100)
  queued_presence_tick_count(owner, old_target, kind) |> should.equal(0)
  queued_presence_tick_count(owner, own_target, kind) |> should.equal(1)
  process.subject_owner(old_target) |> should.equal(Ok(old_owner))
  test_helper.resume_process(owner)
  let #(new_target, new_timer, _) =
    with_timer_trace(owner, fn() {
      let assert Ok(timer) = next_presence_timer(owner, kind, delay + 1000)
      timer
    })
  process.subject_owner(new_target) |> should.equal(Ok(owner))
  test_helper.suspend_process(owner)
  deadline_barrier(new_timer, delay + 1000) |> should.equal(Ok(Nil))
  barrier(100)
  queued_presence_tick_count(owner, new_target, kind) |> should.equal(1)
  test_helper.resume_process(owner)
  let assert Ok(_) =
    presence.track(handle, "room:timer", "user2", "socket2", json.null())
  process.unlink(root.pid)
  let root_monitor = process.monitor(root.pid)
  process.kill(root.pid)
  await_exit(root_monitor)
}
