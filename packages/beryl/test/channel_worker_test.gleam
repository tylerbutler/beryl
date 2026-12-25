//// One process per accepted topic (#337).
////
//// Every joined channel runs in its own worker under a per-socket
//// supervisor, so the isolation boundaries match Phoenix's: a slow or
//// crashing callback affects one topic, a leave still delivers the replies
//// computed before it, and a socket's workers die with the socket. These
//// tests pin that topology through beryl's public transport SPI.

import beryl
import beryl/app_supervisor
import beryl/channel
import beryl/overload
import beryl/presence
import beryl/runtime
import beryl/socket
import beryl/transport
import beryl/wire
import beryl/work_queue
import channel_dispatch_helper as helper
import channel_readme_example_test
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import rasa/monotonic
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

type BacklogInfo {
  Add(Int)
  Drain
  Crash
}

pub type Poke {
  Poke
}

type QueueRecoveryTick {
  WorkerRecoveryTick
}

type Gate

@external(erlang, "beryl_supervisor_test_ffi", "gate_new")
fn new_gate() -> Gate

@external(erlang, "beryl_supervisor_test_ffi", "gate_wait")
fn wait_for_gate(gate: Gate) -> Nil

@external(erlang, "beryl_supervisor_test_ffi", "gate_release")
fn release_gate(gate: Gate) -> Nil

@external(erlang, "beryl_test_process_ffi", "socket_queue")
fn socket_queue(
  router: process.Pid,
  socket_id: String,
) -> work_queue.Queue(runtime.Message(Nil))

@external(erlang, "beryl_test_process_ffi", "socket_actor")
fn socket_actor(router: process.Pid, socket_id: String) -> process.Pid

@external(erlang, "beryl_test_process_ffi", "socket_subject")
fn socket_subject(
  router: process.Pid,
  socket_id: String,
) -> process.Subject(runtime.Message(Nil))

@external(erlang, "beryl_test_process_ffi", "socket_shutdown_snapshot")
fn socket_shutdown_snapshot(
  actor: process.Pid,
  socket_id: String,
) -> #(Bool, Int, Bool)

@external(erlang, "beryl_test_process_ffi", "awaiting_stopping_worker")
fn awaiting_stopping_worker(actor: process.Pid) -> Bool

@external(erlang, "beryl_test_process_ffi", "socket_control_counts")
fn socket_control_counts(
  actor: process.Pid,
  subject: process.Subject(runtime.Message(Nil)),
) -> #(Int, Int)

@external(erlang, "beryl_test_process_ffi", "worker_report_pending")
fn worker_report_pending(
  router: process.Pid,
  socket_id: String,
  worker: process.Pid,
) -> Bool

@external(erlang, "beryl_test_process_ffi", "with_suspended")
fn with_suspended(pid: process.Pid, action: fn() -> Nil) -> Nil

/// What a test channel reports as it runs.
type Report {
  /// The process a callback ran in.
  Ran(topic: String, callback: String, pid: process.Pid)
  /// `on_terminate` ran with this reason.
  Terminated(topic: String, reason: String)
}

/// A channel whose `on_message` sleeps for `slow_ms` before replying, and
/// whose `on_terminate` sleeps for `terminate_ms`.
fn sleepy(
  pattern: String,
  reports: process.Subject(Report),
  senders: process.Subject(channel.Sender(Poke)),
  slow_ms slow_ms: Int,
  terminate_ms terminate_ms: Int,
) -> channel.Handler {
  channel.handler(pattern, fn(context) {
    process.send(reports, Ran(context.topic, "join", process.self()))
    process.send(senders, context.self)
    channel.accept(Nil)
    |> channel.on_message(fn(_state, message) {
      process.send(reports, Ran(context.topic, "on_message", process.self()))
      process.sleep(slow_ms)
      case message.event {
        "quit" -> channel.close([])
        "silent" -> channel.next(Nil, [])
        "echo" ->
          channel.next(Nil, [
            channel.push("pong", json.string(context.topic)),
            channel.reply_ok(
              message.reply,
              json.object([#("from", json.string(context.topic))]),
            ),
          ])
        _ ->
          channel.next(Nil, [
            channel.reply_ok(
              message.reply,
              json.object([#("from", json.string(context.topic))]),
            ),
          ])
      }
    })
    |> channel.on_info(fn(_state, _poke) {
      process.send(reports, Ran(context.topic, "on_info", process.self()))
      channel.next(Nil, [channel.push("poked", json.string(context.topic))])
    })
    |> channel.on_terminate(fn(_state, reason) {
      process.sleep(terminate_ms)
      process.send(
        reports,
        Terminated(context.topic, helper.reason_name(reason)),
      )
      [channel.broadcast("left", json.string(context.topic))]
    })
  })
}

fn quick(
  pattern: String,
  reports: process.Subject(Report),
  senders: process.Subject(channel.Sender(Poke)),
) -> channel.Handler {
  sleepy(pattern, reports, senders, slow_ms: 0, terminate_ms: 0)
}

fn config() -> beryl.Config {
  beryl.config(wire.phoenix_codec())
  |> beryl.with_heartbeat(timeout_milliseconds: 60_000)
}

pub fn idle_router_socket_and_worker_stop_recovery_timers_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(8000)
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels = helper.start(config(), [quick("room:*", reports, senders)])
  let frames = helper.connect(channels, "idle")
  helper.join(channels, "idle", "room:idle", "j", "join")
  let _reply = helper.recv(frames)
  let worker = ran_pid(reports, "join")
  let assert Ok(_) = process.receive(senders, 1000)
  let assert Ok(router) = transport.runtime_pid(channels)
  let actor = socket_actor(router, "idle")

  // Cross trailing admission timers before observing the socket and worker.
  with_timer_trace(router, fn() {
    next_timer(router, runtime.WorkRecoveryTick, 400)
    |> should.equal(Error(Nil))
  })
  with_timer_trace(actor, fn() {
    next_timer(actor, runtime.WorkRecoveryTick, 350)
    |> should.equal(Error(Nil))
  })
  with_timer_trace(worker, fn() {
    next_timer(worker, WorkerRecoveryTick, 350)
    |> should.equal(Error(Nil))
  })

  helper.push(channels, "idle", "room:idle", "echo", "echo")
  ran_pid(reports, "on_message") |> should.equal(worker)
  helper.recv(frames) |> string.contains("\"pong\"") |> should.be_true()
  helper.recv(frames) |> string.contains("\"echo\"") |> should.be_true()
  beryl.stop(channels) |> should.equal(Ok(Nil))
  terminated(reports, "room:idle", "shutdown")
  helper.recv(frames) |> string.contains("\"phx_close\"") |> should.be_true()
}

fn next_report(reports: process.Subject(Report)) -> Report {
  let assert Ok(report) = process.receive(reports, 1000) as "a report arrived"
  report
}

fn ran_pid(reports: process.Subject(Report), callback: String) -> process.Pid {
  let assert Ran(callback: got, pid: pid, ..) = next_report(reports)
    as "a callback ran"
  got |> should.equal(callback)
  pid
}

fn terminated(
  reports: process.Subject(Report),
  topic: String,
  reason: String,
) -> Nil {
  next_report(reports) |> should.equal(Terminated(topic, reason))
}

fn wait_until_dead(pid: process.Pid) -> Nil {
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(process.monitor(pid), fn(down) { down })
    |> process.selector_receive(1000)
    as "the process exited"
  Nil
}

// --- isolation ---------------------------------------------------------------

pub fn queued_info_keeps_callback_order_and_failed_state_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let senders = process.new_subject()
  let cleanup = process.new_subject()
  let entered = process.new_subject()
  let gate = new_gate()
  let handler =
    channel.handler("room:*", fn(context) {
      process.send(senders, context.self)
      channel.accept([])
      |> channel.on_info(fn(amounts: List(Int), info) {
        let count = list.fold(amounts, 0, fn(total, amount) { total + amount })
        case info {
          Add(0) -> {
            process.send(entered, Nil)
            wait_for_gate(gate)
            channel.stay(amounts)
          }
          Add(amount) ->
            channel.next([amount, ..amounts], [
              channel.push("before", json.int(count)),
              channel.push("after", json.int(count + amount)),
            ])
          Drain ->
            channel.next(amounts, [channel.push("drained", json.int(count))])
          Crash -> panic as "info cleanup probe"
        }
      })
      |> channel.on_terminate(fn(amounts, _) {
        process.send(cleanup, amounts)
        []
      })
    })
  let channels = helper.start(config(), [handler])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  let assert Ok(sender) = process.receive(senders, 1000)
  channel.notify(sender, Add(0)) |> should.be_ok
  process.receive(entered, 1000) |> should.equal(Ok(Nil))
  channel.notify(sender, Add(2)) |> should.be_ok
  channel.notify(sender, Add(3)) |> should.be_ok
  channel.notify(sender, Drain) |> should.be_ok
  release_gate(gate)
  [
    "[null,null,\"room:a\",\"before\",0]",
    "[null,null,\"room:a\",\"after\",2]",
    "[null,null,\"room:a\",\"before\",2]",
    "[null,null,\"room:a\",\"after\",5]",
    "[null,null,\"room:a\",\"drained\",5]",
  ]
  |> list.each(fn(expected) { helper.recv(frames) |> should.equal(expected) })
  channel.notify(sender, Crash) |> should.be_ok
  let _ = helper.recv(frames)
  process.receive(cleanup, 1000) |> should.equal(Ok([3, 2]))
  channel.notify(sender, Add(9)) |> should.be_error
  beryl.stop(channels) |> should.be_ok
}

pub fn each_topic_runs_in_its_own_process_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels = helper.start(config(), [quick("room:*", reports, senders)])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  let _ = helper.recv(frames)

  let a = ran_pid(reports, "join")
  let b = ran_pid(reports, "join")
  a |> should.not_equal(b)
  let assert Ok(router) = transport.runtime_pid(channels)
  a |> should.not_equal(router)

  // Every later callback of a topic runs in that same process.
  helper.push(channels, "s1", "room:a", "ping", "r-3")
  ran_pid(reports, "on_message") |> should.equal(a)
  let _ = helper.recv(frames)
  Nil
}

pub fn a_slow_callback_on_one_topic_does_not_delay_another_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels =
    helper.start(config(), [
      sleepy("slow:*", reports, senders, slow_ms: 400, terminate_ms: 0),
      quick("room:*", reports, senders),
    ])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "slow:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  let _ = helper.recv(frames)

  helper.push(channels, "s1", "slow:a", "ping", "r-3")
  helper.push(channels, "s1", "room:b", "ping", "r-4")

  // The quick topic answers while the slow one is still sleeping, then
  // the slow one answers in its own time.
  let assert Ok(first) = process.receive(frames, 200) as "the quick reply"
  first |> string.contains("\"r-4\"") |> should.be_true
  let assert Ok(second) = process.receive(frames, 1000) as "the slow reply"
  second |> string.contains("\"r-3\"") |> should.be_true
}

pub fn a_slow_join_on_one_socket_does_not_block_another_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let handler =
    channel.handler("room:*", fn(context) {
      case context.topic {
        "room:slow" -> process.sleep(400)
        _ -> Nil
      }
      process.send(reports, Ran(context.topic, "join", process.self()))
      process.send(senders, context.self)
      channel.accept(Nil)
    })
  let channels = helper.start(config(), [handler])
  let slow = helper.connect(channels, "s1")
  let fast = helper.connect(channels, "s2")

  helper.join(channels, "s1", "room:slow", "jr-1", "r-1")
  helper.join(channels, "s2", "room:fast", "jr-1", "r-1")

  // Each socket has its own worker supervisor, so a join never queues
  // behind another socket's join.
  let assert Ok(_) = process.receive(fast, 200) as "the fast socket's join"
  let assert Ok(_) = process.receive(slow, 1000) as "the slow socket's join"
  Nil
}

// --- leave ordering ----------------------------------------------------------

pub fn ignored_and_broadcast_only_messages_release_reply_capacity_test() -> Nil {
  list.each([False, True], fn(broadcast) {
    let assert Ok(limits) = overload.limits(items: 4, bytes: 4096)
    let handler = case broadcast {
      False -> channel.handler("room:*", fn(_) { channel.accept(Nil) })
      True -> channel_readme_example_test.room()
    }
    let channels =
      helper.start(config() |> beryl.with_socket_queue_limits(limits), [handler])
    let frames = helper.connect(channels, "s1")
    helper.join(channels, "s1", "room:a", "j", "r")
    let _ = helper.recv(frames)
    let assert Ok(router) = transport.runtime_pid(channels)
    let queue = socket_queue(router, "s1")
    wait_for_empty_socket_queue(queue)

    int.range(1, 65, Nil, fn(_, index) {
      helper.push(channels, "s1", "room:a", "ignored", int.to_string(index))
      helper.route(channels, "s1", "[null,\"h\",\"phoenix\",\"heartbeat\",{}]")
      let expected_frames = case broadcast {
        True -> 2
        False -> 1
      }
      let received =
        list.map(list.repeat(Nil, expected_frames), fn(_) {
          helper.recv(frames)
        })
      list.any(received, string.contains(_, "\"phoenix\"")) |> should.be_true
      case broadcast {
        True ->
          list.any(received, string.contains(_, "\"ignored\""))
          |> should.be_true
        False -> Nil
      }
      wait_for_empty_socket_queue(queue)
    })
    let assert Ok(current) = work_queue.snapshot(queue)
    current.high_items |> fn(items) { items <= 4 } |> should.be_true
    helper.recv_none(frames)
    beryl.stop(channels) |> should.equal(Ok(Nil))
  })
}

pub fn custom_handler_keeps_deferred_refs_and_rejects_duplicate_wire_refs_test() -> Nil {
  let senders = process.new_subject()
  let assert Ok(limits) = overload.limits(items: 4, bytes: 4096)
  let channels =
    helper.start(config() |> beryl.with_socket_queue_limits(limits), [
      channel.handler("room:*", fn(context) {
        process.send(senders, context.self)
        channel.accept(None)
        |> channel.on_message(fn(_, message) { channel.stay(message.reply) })
        |> channel.on_info(fn(reply, _: Nil) {
          channel.next(None, [channel.reply_ok(reply, json.string("later"))])
        })
      }),
    ])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "j", "r")
  let _ = helper.recv(frames)
  let assert Ok(sender) = process.receive(senders, 1000)
  let assert Ok(router) = transport.runtime_pid(channels)
  let queue = socket_queue(router, "s1")
  list.each([1, 2], fn(_) {
    helper.push(channels, "s1", "room:a", "deferred", "same")
    helper.route(channels, "s1", "[null,\"h\",\"phoenix\",\"heartbeat\",{}]")
    helper.recv(frames) |> string.contains("\"phoenix\"") |> should.be_true
    let assert Ok(current) = work_queue.snapshot(queue)
    current.items |> fn(items) { items >= 1 } |> should.be_true
    helper.push(channels, "s1", "room:a", "duplicate", "same")
    helper.recv(frames) |> string.contains("duplicate_ref") |> should.be_true
    channel.notify(sender, Nil) |> should.equal(Ok(Nil))
    helper.recv(frames) |> string.contains("\"later\"") |> should.be_true
    wait_for_empty_socket_queue(queue)
  })
  helper.recv_none(frames)
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

pub fn failures_while_draining_send_error_and_preserve_sibling_test() -> Nil {
  use <- unitest.tag("serial")
  list.each([True, False], fn(crash) {
    let entered = process.new_subject()
    let gate = new_gate()
    let assert Ok(limits) = overload.limits(items: 2, bytes: 4096)
    let channels =
      helper.start(config() |> beryl.with_effect_limits(limits), [
        channel.handler("room:*", fn(context) {
          channel.accept(Nil)
          |> channel.on_message(fn(_, message) {
            case context.topic {
              "room:failing" -> {
                process.send(entered, process.self())
                wait_for_gate(gate)
                case crash {
                  True -> panic as "callback failed during close"
                  False ->
                    channel.next(
                      Nil,
                      list.repeat(channel.push("unexpected", json.null()), 3),
                    )
                }
              }
              _ ->
                channel.next(Nil, [channel.reply_ok(message.reply, json.null())])
            }
          })
        }),
      ])
    let frames = helper.connect(channels, "s1")
    helper.join(channels, "s1", "room:failing", "j1", "r1")
    let _ = helper.recv(frames)
    helper.join(channels, "s1", "room:healthy", "j2", "r2")
    let _ = helper.recv(frames)
    helper.push(channels, "s1", "room:failing", "fail", "r3")
    let assert Ok(worker) = process.receive(entered, 1000)
    helper.leave(channels, "s1", "room:failing", "j1", "leave")
    helper.recv(frames) |> string.contains("\"leave\"") |> should.be_true
    release_gate(gate)
    helper.recv(frames) |> string.contains("phx_error") |> should.be_true
    wait_until_dead(worker)
    helper.push(channels, "s1", "room:healthy", "echo", "healthy")
    helper.recv(frames) |> string.contains("\"healthy\"") |> should.be_true
    helper.recv_none(frames)
    beryl.stop(channels) |> should.equal(Ok(Nil))
  })
}

pub fn a_reply_computed_before_a_leave_is_still_delivered_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels =
    helper.start(config(), [
      sleepy("room:*", reports, senders, slow_ms: 200, terminate_ms: 0),
    ])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  let _ = ran_pid(reports, "join")

  // The push is in the worker's mailbox before the leave reaches it, so
  // its push and reply are computed first and delivered before the topic
  // closes — the ordering Phoenix's channel process gives for free.
  helper.push(channels, "s1", "room:a", "echo", "r-2")
  helper.leave(channels, "s1", "room:a", "jr-1", "r-3")

  helper.recv(frames) |> string.contains("\"r-3\"") |> should.be_true
  let assert Ok(pushed) = process.receive(frames, 1000) as "the echo's push"
  pushed |> string.contains("\"pong\"") |> should.be_true
  let reply = helper.recv(frames)
  reply |> string.contains("\"r-2\"") |> should.be_true
  reply |> string.contains("\"from\":\"room:a\"") |> should.be_true
  helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  let _ = ran_pid(reports, "on_message")
  terminated(reports, "room:a", "normal")
}

pub fn a_leave_followed_immediately_by_a_rejoin_is_ordered_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels =
    helper.start(config(), [
      sleepy("room:*", reports, senders, slow_ms: 0, terminate_ms: 200),
    ])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  let first = ran_pid(reports, "join")
  let assert Ok(stale) = process.receive(senders, 500)

  helper.leave(channels, "s1", "room:a", "jr-1", "r-2")
  helper.join(channels, "s1", "room:a", "jr-2", "r-3")

  // The rejoin waits for the old worker to terminate, then gets a fresh
  // worker; the wire sees leave ack, close, join ack in that order.
  helper.recv(frames) |> string.contains("\"r-2\"") |> should.be_true
  let assert Ok(close) = process.receive(frames, 1000) as "the close frame"
  close |> string.contains("phx_close") |> should.be_true
  terminated(reports, "room:a", "normal")
  let assert Ok(joined) = process.receive(frames, 1000) as "the rejoin ack"
  joined |> string.contains("\"r-3\"") |> should.be_true
  let second = ran_pid(reports, "join")
  second |> should.not_equal(first)
  let assert Ok(fresh) = process.receive(senders, 500)

  // The old join's sender reaches nothing; the new one works.
  let assert Error(_) = channel.notify(stale, Poke)
  process.receive(reports, 100) |> should.be_error
  let assert Ok(_) = channel.notify(fresh, Poke)
  ran_pid(reports, "on_info") |> should.equal(second)
  helper.recv(frames) |> string.contains("poked") |> should.be_true
}

pub fn a_ref_left_unanswered_before_a_leave_is_dropped_by_the_close_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels = helper.start(config(), [quick("room:*", reports, senders)])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  let _ = ran_pid(reports, "join")

  // "silent" never answers r-2, so its ref is outstanding until the close.
  helper.push(channels, "s1", "room:a", "silent", "r-2")
  let _ = ran_pid(reports, "on_message")
  helper.leave(channels, "s1", "room:a", "jr-1", "r-3")
  helper.recv(frames) |> string.contains("\"r-3\"") |> should.be_true
  helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  terminated(reports, "room:a", "normal")

  // A rejoin that reuses the same refs is answered, not refused as a
  // duplicate: the close dropped the old join's refs.
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  helper.recv(frames) |> string.contains("\"status\":\"ok\"") |> should.be_true
  let _ = ran_pid(reports, "join")
  helper.push(channels, "s1", "room:a", "ping", "r-2")
  let _ = ran_pid(reports, "on_message")
  let reply = helper.recv(frames)
  reply |> string.contains("\"r-2\"") |> should.be_true
  reply |> string.contains("\"status\":\"ok\"") |> should.be_true
}

pub fn a_message_behind_a_close_is_not_handled_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels =
    helper.start(config(), [
      sleepy("room:*", reports, senders, slow_ms: 200, terminate_ms: 0),
    ])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  let _ = ran_pid(reports, "join")

  // "ping" reaches the worker's mailbox while "quit" is still running, so
  // it sits behind the close the channel asked for.
  helper.push(channels, "s1", "room:a", "quit", "r-2")
  helper.push(channels, "s1", "room:a", "ping", "r-3")
  let _ = ran_pid(reports, "on_message")

  helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  terminated(reports, "room:a", "shutdown")
  // The closed channel ran no further callback and answered nothing.
  helper.recv_none(frames)
  process.receive(reports, 100) |> should.be_error
}

pub fn a_notify_from_join_is_served_after_the_join_is_indexed_test() -> Nil {
  let tracker = process.new_name("roster_tracker")
  let handler =
    channel.handler("room:*", fn(context) {
      // As a presence tracker would: the join asks itself to publish the
      // roster, and the publish goes through a third process.
      let assert Ok(_) = channel.notify(context.self, Poke)
      channel.accept(Nil)
      |> channel.on_info(fn(_state, _poke) {
        process.send(process.named_subject(tracker), context.topic)
        channel.stay(Nil)
      })
    })
  let channels = helper.start(config(), [handler])
  let _publisher =
    process.spawn_unlinked(fn() {
      let assert Ok(Nil) = process.register(process.self(), tracker)
      let assert Ok(topic) =
        process.receive(process.named_subject(tracker), 5000)
      let _ = beryl.broadcast(channels, topic, "roster", json.string("r"))
      Nil
    })
  let frames = helper.connect(channels, "s1")

  helper.join(channels, "s1", "room:a", "jr-1", "r-1")

  // The worker serves the join's own mail only once the socket has indexed
  // the join, so the third process's broadcast finds the subscriber.
  helper.recv(frames) |> string.contains("\"r-1\"") |> should.be_true
  let assert Ok(roster) = process.receive(frames, 1000) as "the roster"
  roster |> string.contains("\"roster\"") |> should.be_true
}

// --- worker death -------------------------------------------------------------

pub fn pending_worker_reports_match_only_the_requested_worker_test() -> Nil {
  let reports = process.new_subject()
  let handler =
    channel.handler("room:*", fn(context) {
      process.send(reports, Ran(context.topic, "join", process.self()))
      channel.accept(Nil)
    })
  let channels = helper.start(config(), [handler])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  let _ = helper.recv(frames)
  let expected_worker = ran_pid(reports, "join")
  let other_worker = ran_pid(reports, "join")
  expected_worker |> should.not_equal(other_worker)
  let assert Ok(router) = transport.runtime_pid(channels)

  use <- with_suspended(socket_actor(router, "s1"))
  let queue = socket_queue(router, "s1")
  // Publish synchronously while the consumer cannot drain the report. Use the
  // typed constructor so this also pins the exact Erlang work-queue format.
  let assert Ok(reservation) =
    work_queue.publish_value(
      queue,
      runtime.WorkerReport(
        "s1",
        "room:a",
        expected_worker,
        runtime.WorkerPresenceReady,
        None,
      ),
    )
  let expected_pending = worker_report_pending(router, "s1", expected_worker)
  let other_pending = worker_report_pending(router, "s1", other_worker)
  // Remove the fixture before resuming, including when an assertion fails.
  work_queue.release(queue, reservation)
  expected_pending |> should.be_true
  other_pending |> should.be_false
  worker_report_pending(router, "s1", expected_worker) |> should.be_false
}

pub fn a_dead_worker_committed_report_runs_before_its_topic_closes_test() -> Nil {
  let gate = new_gate()
  let reports = process.new_subject()
  let entered = process.new_subject()
  let terminating = process.new_subject()
  let handler =
    channel.handler("room:*", fn(context) {
      process.send(reports, Ran(context.topic, "join", process.self()))
      channel.accept(Nil)
      |> channel.on_message(fn(_state, message) {
        process.send(entered, Nil)
        wait_for_gate(gate)
        channel.next(Nil, [
          channel.push("committed", json.null()),
          channel.reply_ok(message.reply, json.null()),
        ])
      })
      |> channel.on_terminate(fn(_state, _reason) {
        process.send(terminating, Nil)
        []
      })
    })
  let channels = helper.start(config(), [handler])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  let worker = ran_pid(reports, "join")
  let assert Ok(router) = transport.runtime_pid(channels)
  let actor = socket_actor(router, "s1")

  helper.push(channels, "s1", "room:a", "echo", "r-2")
  process.receive(entered, 1000) |> should.equal(Ok(Nil))
  test_helper.suspend_process(actor)
  helper.leave(channels, "s1", "room:a", "jr-1", "r-3")

  release_gate(gate)
  test_helper.wait_until(
    fn() { worker_report_pending(router, "s1", worker) },
    1000,
    5,
  )
  process.kill(worker)
  wait_until_dead(worker)
  test_helper.resume_process(actor)

  helper.recv(frames) |> string.contains("\"r-3\"") |> should.be_true
  helper.recv(frames) |> string.contains("\"committed\"") |> should.be_true
  helper.recv(frames) |> string.contains("\"r-2\"") |> should.be_true
  helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  helper.recv_none(frames)
  process.receive(terminating, 100) |> should.be_error
  test_helper.wait_until(
    fn() {
      let assert Ok(occupancy) = work_queue.snapshot(socket_queue(router, "s1"))
      occupancy.items == 0
    },
    1000,
    5,
  )
}

pub fn worker_down_survives_a_second_presence_wait_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(8000)
  let callback_gate = new_gate()
  let presence_gate = new_gate()
  let entered = process.new_subject()
  let tracking = process.new_subject()
  let assert Ok(handle) =
    presence.start(
      presence.default_config("deferred-down")
      |> presence.with_on_diff(fn(diff) {
        case presence.diff_joins(diff, "room:a") {
          [] -> Nil
          _ -> {
            process.send(tracking, Nil)
            wait_for_gate(presence_gate)
          }
        }
      }),
    )
  let channels =
    helper.start(config() |> beryl.with_presence_handle(handle), [
      channel.handler("room:*", fn(context) {
        channel.accept(Nil)
        |> channel.on_message(fn(_, message) {
          case context.topic {
            "room:b" -> {
              process.send(entered, process.self())
              wait_for_gate(callback_gate)
            }
            _ -> Nil
          }
          let reply = channel.reply_ok(message.reply, json.null())
          case message.event {
            "track" ->
              channel.next(Nil, [
                channel.presence_track("user", json.null()),
                reply,
              ])
            _ -> channel.next(Nil, [reply])
          }
        })
      }),
    ])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "ja", "ra")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:b", "jb", "rb")
  let _ = helper.recv(frames)
  let assert Ok(router) = transport.runtime_pid(channels)
  let actor = socket_actor(router, "s1")

  // Both callbacks must start before the first presence wait parks the socket.
  helper.push(channels, "s1", "room:b", "track", "second")
  let assert Ok(worker) = process.receive(entered, 1000)
  helper.push(channels, "s1", "room:a", "track", "first")
  process.receive(tracking, 1000) |> should.equal(Ok(Nil))
  release_gate(callback_gate)
  test_helper.wait_until(
    fn() { worker_report_pending(router, "s1", worker) },
    1000,
    5,
  )
  process.kill(worker)
  test_helper.wait_until(
    fn() { socket_shutdown_snapshot(actor, "s1") == #(False, 1, False) },
    1000,
    5,
  )
  release_gate(presence_gate)

  list.each(["presence_diff", "first", "presence_diff", "second"], fn(value) {
    helper.recv(frames)
    |> string.contains("\"" <> value <> "\"")
    |> should.be_true
  })
  let close = helper.recv(frames)
  close |> string.contains("room:b") |> should.be_true
  close |> string.contains("phx_error") |> should.be_true
  presence.count(handle, "room:b") |> should.equal(Ok(0))
  helper.push(channels, "s1", "room:a", "ping", "still-live")
  helper.recv(frames) |> string.contains("\"still-live\"") |> should.be_true
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

pub fn a_close_of_a_dead_worker_does_not_wait_for_the_terminate_timeout_test() -> Nil {
  let reports = process.new_subject()
  let terminating = process.new_subject()
  let handler =
    channel.handler("room:*", fn(context) {
      process.send(reports, Ran(context.topic, "join", process.self()))
      channel.accept(Nil)
      |> channel.on_terminate(fn(_state, _reason) {
        process.send(terminating, context.topic)
        process.sleep(300)
        []
      })
    })
  let channels = helper.start(config(), [handler])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  let _ = helper.recv(frames)
  let _a = ran_pid(reports, "join")
  let b = ran_pid(reports, "join")

  // The teardown closes room:a first and parks on its `on_terminate`;
  // room:b's worker dies meanwhile, so its exit is queued behind the park.
  helper.disconnect(channels, "s1")
  let assert Ok("room:a") = process.receive(terminating, 1000)
    as "room:a is terminating"
  process.kill(b)
  wait_until_dead(b)

  // room:b's close finds the worker gone and completes at once instead of
  // waiting out the terminate timeout.
  helper.recv(frames) |> string.contains("room:a") |> should.be_true
  let assert Ok(close) = process.receive(frames, 500) as "room:b's close"
  close |> string.contains("room:b") |> should.be_true
  process.receive(terminating, 100) |> should.be_error
}

pub fn a_killed_worker_closes_only_its_topic_with_phx_error_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels = helper.start(config(), [quick("room:*", reports, senders)])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  let _ = helper.recv(frames)
  let a = ran_pid(reports, "join")
  let _b = ran_pid(reports, "join")

  process.kill(a)

  // The state died with the process, so `on_terminate` cannot run; the
  // client learns to rejoin from the error frame.
  let close = helper.recv(frames)
  close |> string.contains("phx_error") |> should.be_true
  close |> string.contains("room:a") |> should.be_true
  process.receive(reports, 100) |> should.be_error

  // The sibling topic and the socket are untouched, and the topic can be
  // joined again.
  helper.push(channels, "s1", "room:b", "ping", "r-3")
  let _ = ran_pid(reports, "on_message")
  helper.recv(frames) |> string.contains("\"r-3\"") |> should.be_true
  helper.join(channels, "s1", "room:a", "jr-3", "r-4")
  helper.recv(frames) |> string.contains("\"status\":\"ok\"") |> should.be_true
}

pub fn a_blocking_terminate_is_bounded_and_the_worker_killed_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels =
    helper.start(config(), [
      sleepy("room:*", reports, senders, slow_ms: 0, terminate_ms: 60_000),
    ])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  let worker = ran_pid(reports, "join")

  helper.leave(channels, "s1", "room:a", "jr-1", "r-2")
  let _acknowledgement = helper.recv(frames)

  // The close waits for the worker up to the terminate timeout (5s), then
  // kills it and still sends the terminal frame.
  let assert Ok(close) = process.receive(frames, 7000) as "the close frame"
  close |> string.contains("phx_close") |> should.be_true
  wait_until_dead(worker)
  // The socket is still usable afterwards.
  helper.join(channels, "s1", "room:a", "jr-2", "r-3")
  helper.recv(frames) |> string.contains("\"status\":\"ok\"") |> should.be_true
}

// --- socket lifetime -----------------------------------------------------------

pub fn full_socket_output_does_not_skip_termination_test() -> Nil {
  use <- unitest.tag("serial")
  list.each(["leave", "disconnect", "shutdown"], fn(close) {
    list.each([0, 1, 3], fn(action_count) {
      let entered = process.new_subject()
      let workers = process.new_subject()
      let assert Ok(limits) = overload.limits(items: 4, bytes: 4096)
      let assert Ok(effect_limits) = overload.limits(items: 2, bytes: 4096)
      let channels =
        helper.start(
          config()
            |> beryl.with_socket_queue_limits(limits)
            |> beryl.with_effect_limits(effect_limits),
          [
            channel.handler("room:*", fn(_) {
              process.send(workers, process.self())
              channel.accept(Nil)
              |> channel.on_terminate(fn(_, reason) {
                process.send(entered, helper.reason_name(reason))
                list.repeat(
                  channel.broadcast("rejected", json.null()),
                  action_count,
                )
              })
            }),
          ],
        )
      let frames = helper.connect(channels, "s1")
      let peer = helper.connect(channels, "s2")
      helper.join(channels, "s1", "room:a", "j", "r")
      let _ = helper.recv(frames)
      let assert Ok(worker) = process.receive(workers, 1000)
      helper.join(channels, "s2", "room:a", "j", "r")
      let _ = helper.recv(peer)
      let assert Ok(_) = process.receive(workers, 1000)
      let assert Ok(router) = transport.runtime_pid(channels)
      let queue = socket_queue(router, "s1")
      wait_for_empty_socket_queue(queue)
      // A leave holds its own input reservation until the close completes.
      let retained = case close {
        "leave" -> 3
        _ -> 4
      }
      let reservations =
        list.map(list.repeat(Nil, retained), fn(_) {
          let assert Ok(reservation) = work_queue.retain(queue, Nil)
          reservation
        })

      case close {
        "leave" -> {
          helper.leave(channels, "s1", "room:a", "j", "leave")
          helper.recv(frames) |> string.contains("\"leave\"") |> should.be_true
        }
        "disconnect" -> helper.disconnect(channels, "s1")
        _ -> beryl.stop(channels) |> should.equal(Ok(Nil))
      }
      let expected = case close {
        "shutdown" -> "shutdown"
        _ -> "normal"
      }
      process.receive(entered, 1000) |> should.equal(Ok(expected))
      helper.recv(frames) |> string.contains("phx_close") |> should.be_true
      wait_until_dead(worker)
      case close {
        "leave" -> {
          let assert Ok(current) = work_queue.snapshot(queue)
          current.high_items |> should.equal(4)
          list.each(reservations, work_queue.release(queue, _))
          wait_for_empty_socket_queue(queue)
          helper.disconnect(channels, "s1")
        }
        "disconnect" | "shutdown" ->
          test_helper.wait_until(
            fn() { work_queue.snapshot(queue) == Error(overload.Unavailable) },
            1000,
            5,
          )
        _ -> should.fail()
      }
      case close {
        "shutdown" -> {
          process.receive(entered, 1000) |> should.equal(Ok("shutdown"))
          helper.recv(peer) |> string.contains("phx_close") |> should.be_true
        }
        _ -> {
          helper.recv_none(peer)
          process.receive(entered, 0) |> should.equal(Error(Nil))
          beryl.stop(channels) |> should.equal(Ok(Nil))
          process.receive(entered, 1000) |> should.equal(Ok("shutdown"))
          helper.recv(peer) |> string.contains("phx_close") |> should.be_true
        }
      }
      process.receive(entered, 0) |> should.equal(Error(Nil))
    })
  })
}

pub fn full_socket_output_keeps_termination_panic_and_timeout_bounded_test() -> Nil {
  use <- unitest.tag("serial")
  list.each([True, False], fn(crash) {
    let entered = process.new_subject()
    let workers = process.new_subject()
    let assert Ok(limits) = overload.limits(items: 4, bytes: 4096)
    let channels =
      helper.start(config() |> beryl.with_socket_queue_limits(limits), [
        channel.handler("room:*", fn(_) {
          process.send(workers, process.self())
          channel.accept(Nil)
          |> channel.on_terminate(fn(_, _) {
            process.send(entered, Nil)
            case crash {
              True -> panic as "cleanup failed with full output"
              False -> process.receive_forever(process.new_subject())
            }
          })
        }),
      ])
    let frames = helper.connect(channels, "s1")
    helper.join(channels, "s1", "room:a", "j", "r")
    let _ = helper.recv(frames)
    let assert Ok(worker) = process.receive(workers, 1000)
    let assert Ok(router) = transport.runtime_pid(channels)
    let queue = socket_queue(router, "s1")
    wait_for_empty_socket_queue(queue)
    list.each(list.repeat(Nil, 4), fn(_) {
      let assert Ok(_) = work_queue.retain(queue, Nil)
      Nil
    })
    beryl.stop(channels) |> should.equal(Ok(Nil))
    process.receive(entered, 1000) |> should.equal(Ok(Nil))
    helper.recv(frames) |> string.contains("phx_close") |> should.be_true
    wait_until_dead(worker)
    work_queue.snapshot(queue) |> should.equal(Error(overload.Unavailable))
    process.receive(entered, 0) |> should.equal(Error(Nil))
  })
}

pub fn empty_termination_preserves_committed_initial_presence_output_test() -> Nil {
  use <- unitest.tag("serial")
  committed_initial_presence_during_close(False)
}

pub fn empty_termination_preserves_committed_initial_presence_crash_test() -> Nil {
  use <- unitest.tag("serial")
  committed_initial_presence_during_close(True)
}

fn committed_initial_presence_during_close(crash: Bool) -> Nil {
  let initial_gate = new_gate()
  let initial_started = process.new_subject()
  let socket_blocked = process.new_subject()
  let terminating = process.new_subject()
  let assert Ok(presence) =
    presence.start(presence.default_config("termination-order"))
  let channels =
    helper.start(config() |> beryl.with_presence_handle(presence), [
      channel.handler("room:*", fn(_) {
        channel.accept(Nil)
        |> channel.on_presence(fn(_, _) {
          process.send(initial_started, process.self())
          wait_for_gate(initial_gate)
          case crash {
            True -> panic as "initial presence failed during leave"
            False -> channel.next(Nil, [channel.push("initial", json.null())])
          }
        })
        |> channel.on_terminate(fn(_, _) {
          process.send(terminating, Nil)
          []
        })
      }),
      channel.handler("other:*", fn(_) { channel.accept(Nil) }),
    ])
  let frames = process.new_subject()
  let assert Ok(router) = transport.runtime_pid(channels)
  transport.admit_socket(
    sockets: channels,
    owner: router,
    socket_id: "s1",
    send: fn(frame) {
      case string.contains(frame, "\"hold\"") {
        True -> {
          let release = process.new_subject()
          process.send(socket_blocked, release)
          process.receive(release, 5000) |> should.equal(Ok(Nil))
        }
        False -> Nil
      }
      process.send(frames, frame)
      Ok(Nil)
    },
    send_binary: fn(_) { Ok(Nil) },
    codec: None,
    seed: socket.empty_seed(),
    close: fn() { Nil },
  )
  |> should.equal(Ok(Nil))
  helper.join(channels, "s1", "other:a", "o", "o")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:a", "j", "j")
  let _ = helper.recv(frames)
  let assert Ok(worker) = process.receive(initial_started, 1000)
  let queue = socket_queue(router, "s1")
  with_suspended(socket_actor(router, "s1"), fn() {
    let assert Ok(before) = work_queue.snapshot(queue)
    helper.leave(channels, "s1", "room:a", "j", "leave")
    test_helper.wait_until(
      fn() {
        let assert Ok(current) = work_queue.snapshot(queue)
        current.items == before.items + 1
      },
      1000,
      5,
    )
    // Keep the committed report in ETS while the worker sends its terminal signal.
    list.each(["hold", "noise", "noise", "noise", "noise"], fn(event) {
      work_queue.send(
        queue,
        runtime.Broadcast("other:a", event, json.null(), None),
      )
      |> should.equal(Ok(Nil))
    })
    release_gate(initial_gate)
    test_helper.wait_until(
      fn() { worker_report_pending(router, "s1", worker) },
      1000,
      5,
    )
  })
  let assert Ok(release_socket) = process.receive(socket_blocked, 1000)
  process.receive(terminating, 1000) |> should.equal(Ok(Nil))
  wait_until_dead(worker)
  process.send(release_socket, Nil)
  let frame_count = case crash {
    True -> 7
    False -> 8
  }
  let received =
    list.map(list.repeat(Nil, frame_count), fn(_) { helper.recv(frames) })
  let lifecycle =
    list.filter(received, fn(frame) {
      string.contains(frame, "\"initial\"")
      || string.contains(frame, "\"phx_close\"")
      || string.contains(frame, "\"phx_error\"")
    })
  case crash {
    True -> {
      let assert [failed] = lifecycle
      failed |> string.contains("\"phx_error\"") |> should.be_true
    }
    False -> {
      let assert [initial, closed] = lifecycle
      initial |> string.contains("\"initial\"") |> should.be_true
      closed |> string.contains("\"phx_close\"") |> should.be_true
    }
  }
  list.each(
    [#("\"leave\"", 1), #("\"hold\"", 1), #("\"noise\"", 4)],
    fn(expected) {
      received
      |> list.filter(string.contains(_, expected.0))
      |> list.length
      |> should.equal(expected.1)
    },
  )
  wait_for_empty_socket_queue(queue)
  beryl.broadcast(channels, "other:a", "alive", json.null())
  |> should.equal(Ok(Nil))
  helper.recv(frames) |> string.contains("\"alive\"") |> should.be_true
  wait_for_empty_socket_queue(queue)
  process.receive(terminating, 0) |> should.equal(Error(Nil))
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

fn wait_for_empty_socket_queue(
  queue: work_queue.Queue(runtime.Message(Nil)),
) -> Nil {
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = work_queue.snapshot(queue)
      current.items == 0 && current.bytes == 0
    },
    1000,
    5,
  )
}

pub fn a_disconnect_terminates_busy_workers_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels =
    helper.start(config(), [
      sleepy("room:*", reports, senders, slow_ms: 300, terminate_ms: 0),
    ])
  let frames = helper.connect(channels, "s1")
  let peer = helper.connect(channels, "s2")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  let _ = helper.recv(frames)
  helper.join(channels, "s2", "room:a", "jr-1", "r-1")
  let _ = helper.recv(peer)
  let a = ran_pid(reports, "join")
  let b = ran_pid(reports, "join")
  let _peer = ran_pid(reports, "join")

  helper.push(channels, "s1", "room:a", "ping", "r-3")
  let _ = ran_pid(reports, "on_message")
  helper.disconnect(channels, "s1")

  // The busy worker finishes its callback, then both topics terminate in
  // order and every worker of the socket is gone.
  terminated(reports, "room:a", "normal")
  terminated(reports, "room:b", "normal")
  helper.recv(peer) |> string.contains("\"left\"") |> should.be_true
  wait_until_dead(a)
  wait_until_dead(b)
}

pub fn stopping_beryl_runs_on_terminate_for_every_worker_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels = helper.start(config(), [quick("room:*", reports, senders)])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  let _ = helper.recv(frames)
  let a = ran_pid(reports, "join")
  let b = ran_pid(reports, "join")

  beryl.stop(channels) |> should.be_ok

  terminated(reports, "room:a", "shutdown")
  terminated(reports, "room:b", "shutdown")
  wait_until_dead(a)
  wait_until_dead(b)
}

pub fn stopping_beryl_while_a_leave_is_parked_lets_on_terminate_finish_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels =
    helper.start(config(), [
      sleepy("room:*", reports, senders, slow_ms: 0, terminate_ms: 300),
    ])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  let a = ran_pid(reports, "join")

  // The leave parks the socket on room:a's `on_terminate`; the stop lands
  // while it is still running. The callback finishes, its close still
  // answers the leave, and only then does the socket tear down.
  helper.leave(channels, "s1", "room:a", "jr-1", "r-2")
  process.sleep(50)
  beryl.stop(channels) |> should.be_ok

  terminated(reports, "room:a", "normal")
  helper.recv(frames) |> string.contains("\"r-2\"") |> should.be_true
  helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  wait_until_dead(a)
}

pub fn stopping_a_parked_worker_discards_queued_socket_work_test() -> Nil {
  use <- unitest.tag("serial")
  list.each([False, True], fn(queued_stop) {
    use logs <- test_helper.with_capture()
    test_helper.with_isolated_caller(5000, fn() {
      let gate = new_gate()
      let entered = process.new_subject()
      let joined = process.new_subject()
      let callbacks = process.new_subject()
      let closed = process.new_subject()
      let stop_reply: process.Subject(app_supervisor.StopCompletion) =
        process.new_subject()
      let channels =
        helper.start(config(), [
          channel.handler("room:*", fn(context) {
            process.send(joined, context.topic)
            channel.accept(Nil)
            |> channel.on_message(fn(_, message) {
              process.send(callbacks, message.event)
              channel.next(Nil, [])
            })
            |> channel.on_terminate(fn(_, _) {
              case context.topic {
                "room:a" -> {
                  process.send(entered, Nil)
                  wait_for_gate(gate)
                }
                _ -> Nil
              }
              []
            })
          }),
        ])
      let frames = process.new_subject()
      let assert Ok(router) = transport.runtime_pid(channels)
      transport.admit_socket(
        sockets: channels,
        owner: router,
        socket_id: "s1",
        send: fn(frame) {
          process.send(frames, frame)
          Ok(Nil)
        },
        send_binary: fn(_) { Ok(Nil) },
        codec: None,
        seed: socket.empty_seed(),
        close: fn() { process.send(closed, Nil) },
      )
      |> should.equal(Ok(Nil))
      helper.join(channels, "s1", "room:a", "j", "join")
      let _ = helper.recv(frames)
      process.receive(joined, 1000) |> should.equal(Ok("room:a"))
      helper.join(channels, "s1", "room:b", "b", "join-b")
      let _ = helper.recv(frames)
      process.receive(joined, 1000) |> should.equal(Ok("room:b"))
      let actor = socket_actor(router, "s1")
      let subject = socket_subject(router, "s1")
      let queue = socket_queue(router, "s1")
      helper.leave(channels, "s1", "room:a", "j", "leave")
      process.receive(entered, 1000) |> should.equal(Ok(Nil))
      socket_shutdown_snapshot(actor, "s1") |> should.equal(#(True, 0, False))

      let assert Ok(late_join) =
        wire.decode_message("[\"late\",\"late\",\"room:late\",\"phx_join\",{}]")
      process.send(subject, runtime.RouteDecoded("s1", late_join))
      process.send(
        subject,
        runtime.HandleBinary("s1", <<
          0,
          0,
          0,
          6,
          6,
          "room:b":utf8,
          "binary":utf8,
          1,
          2,
          3,
        >>),
      )
      case queued_stop {
        False -> process.send(subject, runtime.SocketDisconnected("s1"))
        True -> Nil
      }
      let queued_count = case queued_stop {
        True -> 2
        False -> 3
      }
      socket_shutdown_snapshot(actor, "s1")
      |> should.equal(#(True, queued_count, False))
      // Inbox work must also stay parked after phase one, even when its wake survives.
      work_queue.send(queue, runtime.RouteDecoded("s1", late_join))
      |> should.equal(Ok(Nil))
      case queued_stop {
        True ->
          work_queue.send(queue, runtime.Stop(stop_reply))
          |> should.equal(Ok(Nil))
        False -> Nil
      }
      process.send(subject, runtime.FinalizeForStop)
      test_helper.wait_until(fn() { awaiting_stopping_worker(actor) }, 1000, 1)
      release_gate(gate)
      socket_shutdown_snapshot(actor, "s1") |> should.equal(#(False, 0, True))
      beryl.stop(channels) |> should.equal(Ok(Nil))
      process.receive(joined, 0) |> should.equal(Error(Nil))
      process.receive(callbacks, 0) |> should.equal(Error(Nil))
      process.receive(stop_reply, 0) |> should.equal(Error(Nil))
      process.receive(closed, 1000) |> should.equal(Ok(Nil))
      process.receive(closed, 0) |> should.equal(Error(Nil))
      helper.recv(frames) |> string.contains("\"leave\"") |> should.be_true
      helper.recv(frames) |> string.contains("phx_close") |> should.be_true
      helper.recv(frames) |> string.contains("phx_close") |> should.be_true
      helper.recv_none(frames)
    })
    assert_no_abnormal_socket_sweep(logs)
  })
}

fn assert_no_abnormal_socket_sweep(
  logs: process.Selector(test_helper.CapturedLog),
) -> Nil {
  case process.selector_receive(logs, 0) {
    Ok(captured) -> {
      captured.message
      |> should.not_equal("Socket actor exited without reporting; sweeping")
      assert_no_abnormal_socket_sweep(logs)
    }
    Error(Nil) -> Nil
  }
}

pub fn stopping_worker_wait_applies_output_published_during_the_wait_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let gate = new_gate()
  let entered = process.new_subject()
  let terminated = process.new_subject()
  let channels =
    helper.start(config(), [
      channel.handler("room:*", fn(_) {
        channel.accept(Nil)
        |> channel.on_message(fn(_, message) {
          process.send(entered, Nil)
          wait_for_gate(gate)
          channel.next(Nil, [
            channel.reply_ok(message.reply, json.string("committed")),
          ])
        })
        |> channel.on_terminate(fn(_, reason) {
          process.send(terminated, reason)
          []
        })
      }),
    ])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "room:a", "j", "join")
  let _ = helper.recv(frames)
  let assert Ok(router) = transport.runtime_pid(channels)
  let actor = socket_actor(router, "s1")
  let subject = socket_subject(router, "s1")
  helper.push(channels, "s1", "room:a", "hold", "callback")
  process.receive(entered, 1000) |> should.equal(Ok(Nil))
  helper.leave(channels, "s1", "room:a", "j", "leave")
  test_helper.wait_until(
    fn() { socket_shutdown_snapshot(actor, "s1") == #(True, 0, False) },
    1000,
    1,
  )
  process.send(subject, runtime.FinalizeForStop)
  test_helper.wait_until(fn() { awaiting_stopping_worker(actor) }, 1000, 1)
  release_gate(gate)
  process.receive(terminated, 1000) |> should.equal(Ok(socket.Normal))
  helper.recv(frames) |> string.contains("\"leave\"") |> should.be_true
  helper.recv(frames) |> string.contains("\"committed\"") |> should.be_true
  helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  beryl.stop(channels) |> should.equal(Ok(Nil))
  process.receive(terminated, 0) |> should.equal(Error(Nil))
  helper.recv_none(frames)
}

pub fn shutdown_presence_wait_settles_an_already_closing_worker_test() -> Nil {
  use <- unitest.tag("serial")
  shutdown_closing_presence_wait(Leave)
}

pub fn shutdown_presence_wait_does_not_replay_replacement_join_test() -> Nil {
  use <- unitest.tag("serial")
  shutdown_closing_presence_wait(Replace)
}

pub fn shutdown_presence_wait_settles_every_disconnecting_worker_test() -> Nil {
  use <- unitest.tag("serial")
  use logs <- test_helper.with_capture()
  shutdown_closing_presence_wait(Disconnect)
  assert_no_abnormal_socket_sweep(logs)
}

type ClosingAction {
  Leave
  Replace
  Disconnect
}

fn shutdown_closing_presence_wait(action: ClosingAction) -> Nil {
  use <- test_helper.with_isolated_caller(8000)
  let callback_gate = new_gate()
  let presence_gate = new_gate()
  let callback_entered = process.new_subject()
  let presence_entered = process.new_subject()
  let ready = process.new_subject()
  let terminated = process.new_subject()
  let sibling_terminated = process.new_subject()
  let closed = process.new_subject()
  let assert Ok(handle) =
    presence.start(
      presence.default_config("closing-presence")
      |> presence.with_on_diff(fn(diff) {
        case presence.diff_joins(diff, "room:a") {
          [] -> Nil
          _ -> {
            process.send(presence_entered, Nil)
            wait_for_gate(presence_gate)
          }
        }
      }),
    )
  let channels =
    helper.start(config() |> beryl.with_presence_handle(handle), [
      channel.handler("room:*", fn(context) {
        process.send(ready, #(context.self, process.self()))
        channel.accept(None)
        |> channel.on_info(fn(_, queue) {
          process.send(callback_entered, Nil)
          wait_for_gate(callback_gate)
          channel.next(Some(queue), [
            channel.presence_track("user", json.null()),
            channel.presence_track("abandoned", json.null()),
            channel.broadcast("abandoned", json.null()),
          ])
        })
        |> channel.on_terminate(fn(model, reason) {
          case model {
            None ->
              case context.topic {
                "room:b" ->
                  process.send(sibling_terminated, #(
                    reason,
                    channel.queue_snapshot(context.self),
                  ))
                _ -> Nil
              }
            Some(queue) ->
              process.send(terminated, #(
                reason,
                channel.queue_snapshot(context.self),
                work_queue.snapshot(queue),
              ))
          }
          []
        })
      }),
    ])
  let watcher = helper.connect(channels, "watcher")
  helper.join(channels, "watcher", "room:a", "w", "watcher-join")
  let _ = helper.recv(watcher)
  let assert Ok(_) = process.receive(ready, 1000)
  let frames = process.new_subject()
  let assert Ok(router) = transport.runtime_pid(channels)
  transport.admit_socket(
    sockets: channels,
    owner: router,
    socket_id: "closing",
    send: fn(frame) {
      process.send(frames, frame)
      Ok(Nil)
    },
    send_binary: fn(_) { Ok(Nil) },
    codec: None,
    seed: socket.empty_seed(),
    close: fn() {
      process.send(closed, work_queue.snapshot(socket_queue(router, "closing")))
    },
  )
  |> should.equal(Ok(Nil))
  helper.join(channels, "closing", "room:a", "j", "join")
  let _ = helper.recv(frames)
  let assert Ok(#(sender, worker)) = process.receive(ready, 1000)
  let monitor = process.monitor(worker)
  let sibling_monitor = case action {
    Disconnect -> {
      helper.join(channels, "closing", "room:b", "sibling", "sibling-join")
      let _ = helper.recv(frames)
      let assert Ok(#(_, sibling)) = process.receive(ready, 1000)
      Some(process.monitor(sibling))
    }
    Leave | Replace -> None
  }
  let queue = socket_queue(router, "closing")
  let actor = socket_actor(router, "closing")
  channel.notify(sender, queue) |> should.equal(Ok(Nil))
  process.receive(callback_entered, 1000) |> should.equal(Ok(Nil))
  case action {
    Replace ->
      helper.join(
        channels,
        "closing",
        "room:a",
        "replacement",
        "replacement-join",
      )
    Leave -> helper.leave(channels, "closing", "room:a", "j", "leave")
    Disconnect -> helper.disconnect(channels, "closing")
  }
  test_helper.wait_until(
    fn() { socket_shutdown_snapshot(actor, "closing") == #(True, 0, False) },
    1000,
    1,
  )
  release_gate(callback_gate)
  process.receive(presence_entered, 1000) |> should.equal(Ok(Nil))

  // The callback report parks on presence inside the real WorkerWait.
  beryl.stop(channels) |> should.equal(Ok(Nil))
  let assert Ok(#(reason, Ok(input), Ok(output))) =
    process.receive(terminated, 0)
    as "on_terminate finished before shutdown returned"
  reason |> should.equal(socket.Normal)
  #(input.items, input.bytes) |> should.equal(#(0, 0))
  let assert Error(Nil) = process.receive(ready, 0)
    as "shutdown did not deliver the abandoned replacement join"
  // Client leave/join inputs stay charged; transport disconnects have no input.
  output.items
  |> should.equal(case action {
    Disconnect -> 0
    Leave | Replace -> 1
  })
  let assert Ok(process.ProcessDown(reason: process.Normal, ..)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(3000)
  process.receive(terminated, 0) |> should.equal(Error(Nil))
  case sibling_monitor {
    Some(monitor) -> {
      let assert Ok(#(socket.Normal, Ok(input))) =
        process.receive(sibling_terminated, 0)
        as "the second worker terminated before shutdown returned"
      #(input.items, input.bytes) |> should.equal(#(0, 0))
      let assert Ok(process.ProcessDown(reason: process.Normal, ..)) =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(down) { down })
        |> process.selector_receive(3000)
      Nil
    }
    None -> Nil
  }
  process.receive(sibling_terminated, 0) |> should.equal(Error(Nil))
  case action {
    Replace -> {
      helper.recv(frames) |> string.contains("phx_close") |> should.be_true
      let rejected = helper.recv(frames)
      rejected |> string.contains("\"replacement-join\"") |> should.be_true
      rejected |> string.contains("\"error\"") |> should.be_true
    }
    Leave -> {
      helper.recv(frames) |> string.contains("\"leave\"") |> should.be_true
      helper.recv(frames) |> string.contains("phx_close") |> should.be_true
    }
    Disconnect ->
      list.each(["room:a", "room:b"], fn(topic) {
        let frame = helper.recv(frames)
        frame |> string.contains("phx_close") |> should.be_true
        frame |> string.contains(topic) |> should.be_true
      })
  }
  let assert Ok(Ok(settled)) = process.receive(closed, 1000)
  #(settled.items, settled.bytes) |> should.equal(#(0, 0))
  process.receive(closed, 0) |> should.equal(Error(Nil))
  helper.recv_none(frames)
  helper.recv(watcher) |> string.contains("phx_close") |> should.be_true
  helper.recv_none(watcher)
  process.receive(ready, 0) |> should.equal(Error(Nil))

  release_gate(presence_gate)
  let assert Ok(_) = presence.untrack(handle, "no-such-ref")
  presence.list(handle, "room:a") |> should.equal(Ok([]))
  process.receive(presence_entered, 0) |> should.equal(Error(Nil))
  helper.recv_none(frames)
  helper.recv_none(watcher)
  process.receive(ready, 0) |> should.equal(Error(Nil))
}

pub fn stopping_worker_wait_preserves_queue_controls_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let gate = new_gate()
  let entered = process.new_subject()
  let controls = process.new_subject()
  let terminated = process.new_subject()
  let channels =
    helper.start(config() |> beryl.with_heartbeat(timeout_milliseconds: 1000), [
      channel.handler("room:*", fn(context) {
        channel.accept(Nil)
        |> channel.on_terminate(fn(_, reason) {
          case context.topic {
            "room:a" -> {
              process.send(entered, Nil)
              wait_for_gate(gate)
            }
            _ -> process.send(terminated, reason)
          }
          []
        })
      }),
    ])
  let frames = process.new_subject()
  let assert Ok(router) = transport.runtime_pid(channels)
  transport.admit_socket(
    sockets: channels,
    owner: router,
    socket_id: "s1",
    send: fn(frame) {
      case
        string.contains(frame, "\"phx_close\"")
        && string.contains(frame, "\"room:a\"")
      {
        True -> {
          let subject = socket_subject(router, "s1")
          process.send(controls, socket_control_counts(process.self(), subject))
        }
        False -> Nil
      }
      process.send(frames, frame)
      Ok(Nil)
    },
    send_binary: fn(_) { Ok(Nil) },
    codec: None,
    seed: socket.empty_seed(),
    close: fn() { Nil },
  )
  |> should.equal(Ok(Nil))
  helper.join(channels, "s1", "room:a", "j", "join")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:b", "b", "join-b")
  let _ = helper.recv(frames)
  let actor = socket_actor(router, "s1")
  let subject = socket_subject(router, "s1")
  helper.leave(channels, "s1", "room:a", "j", "leave")
  process.receive(entered, 1000) |> should.equal(Ok(Nil))
  socket_shutdown_snapshot(actor, "s1") |> should.equal(#(True, 0, False))
  // Let the heartbeat deadline expire while the real WorkerWait defers it.
  let expired_at = monotonic.time(monotonic.Millisecond) + 1001
  test_helper.wait_until(
    fn() { monotonic.time(monotonic.Millisecond) >= expired_at },
    1500,
    5,
  )
  process.send(subject, runtime.FinalizeForStop)
  test_helper.wait_until(fn() { awaiting_stopping_worker(actor) }, 1000, 1)
  list.each(list.repeat(runtime.WorkAvailable, 3), process.send(subject, _))
  process.send(subject, runtime.WorkRecoveryTick)
  process.send(subject, runtime.CheckHeartbeats)
  release_gate(gate)
  let assert Ok(#(wakes, ticks)) = process.receive(controls, 1000)
  should.be_true(wakes >= 3)
  should.be_true(ticks >= 1)
  helper.recv(frames) |> string.contains("\"leave\"") |> should.be_true
  helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  // Phase-one actors must still consume peer teardown broadcasts.
  beryl.broadcast(channels, "room:b", "peer-left", json.null())
  |> should.equal(Ok(Nil))
  helper.recv(frames) |> string.contains("\"peer-left\"") |> should.be_true
  beryl.stop(channels) |> should.equal(Ok(Nil))
  process.receive(terminated, 1000) |> should.equal(Ok(socket.Shutdown))
  helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  helper.recv_none(frames)
}

pub fn stopping_beryl_bounds_a_blocking_terminate_inside_the_drain_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels =
    helper.start(config(), [
      sleepy("slow:*", reports, senders, slow_ms: 0, terminate_ms: 3000),
      quick("room:*", reports, senders),
    ])
  let frames = helper.connect(channels, "s1")
  helper.join(channels, "s1", "slow:a", "jr-1", "r-1")
  let _ = helper.recv(frames)
  helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  let _ = helper.recv(frames)
  let slow = ran_pid(reports, "join")
  let sibling = ran_pid(reports, "join")

  // The slow worker's `on_terminate` outlives the stop-driven terminate
  // timeout, so the runtime kills that worker. The stop still completes
  // inside its budget and the sibling topic still runs `on_terminate`.
  beryl.stop(channels) |> should.be_ok

  terminated(reports, "room:b", "shutdown")
  wait_until_dead(slow)
  wait_until_dead(sibling)
}

pub fn many_topics_on_one_socket_each_get_a_worker_test() -> Nil {
  let reports = process.new_subject()
  let senders = process.new_subject()
  let channels = helper.start(config(), [quick("room:*", reports, senders)])
  let frames = helper.connect(channels, "s1")
  [1, 2, 3, 4, 5]
  |> list.map(fn(n) {
    let topic = "room:" <> int.to_string(n)
    helper.join(channels, "s1", topic, "jr-" <> int.to_string(n), "r")
    let _ = helper.recv(frames)
    ran_pid(reports, "join")
  })
  |> list.unique
  |> list.length
  |> should.equal(5)
}
