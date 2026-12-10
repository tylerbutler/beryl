//// Pending work bounds are independent of the global and per-IP holder limits.

import app_test_helper
import beryl
import beryl/connection_limit
import beryl/overload
import beryl/socket
import beryl/transport
import beryl/transport/server
import beryl/wire
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/io
import gleam/list
import gleam/option
import gleam/string
import gleeunit/should
import test_helper
import unitest

@external(erlang, "beryl_connection_limit_test_ffi", "measure")
fn measure(limiter: process.Pid, action: fn() -> Nil) -> #(Int, Int)

@external(erlang, "beryl_connection_limit_test_ffi", "recover_queue")
fn recover_queue(limiter: process.Pid) -> Nil

@external(erlang, "beryl_connection_limit_test_ffi", "sync")
fn sync(limiter: process.Pid) -> Nil

@external(erlang, "beryl_connection_limit_test_ffi", "publish_cancellation")
fn publish_cancellation(permit: connection_limit.Permit) -> Nil

@external(erlang, "beryl_connection_limit_test_ffi", "no_op_turns")
fn no_op_turns(limiter: process.Pid) -> Nil

@external(erlang, "beryl_connection_limit_test_ffi", "measure_checkpoint")
fn measure_checkpoint(
  limiter: process.Pid,
  action: fn() -> Nil,
) -> #(Int, Int, Int)

fn start_many() -> beryl.Sockets {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(1),
      init: fn(_) { #(Nil, []) },
      update: fn(model: Nil, _: socket.Input(Nil)) { socket.Next(model, []) },
    )
  sockets
}

pub fn rejected_acquires_and_idle_recovery_do_no_registry_work_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let sockets = start_many()
  let permits =
    list.repeat(Nil, 64)
    |> list.index_map(fn(_, index) {
      let assert Ok(permit) =
        transport.acquire_connection_slot(sockets, int.to_string(index))
      permit
    })
  wait_empty(sockets)
  let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
  sync(limiter)
  let #(writes, checks) =
    measure(limiter, fn() {
      list.each(list.repeat(Nil, 32), fn(_) {
        transport.acquire_connection_slot(sockets, "0")
        |> should.equal(Error(Nil))
      })
      list.each(list.repeat(Nil, 8), fn(_) { recover_queue(limiter) })
      sync(limiter)
    })
  io.println(
    "limiter rejection/idle operations: writes="
    <> int.to_string(writes)
    <> ", token checks="
    <> int.to_string(checks),
  )
  writes |> should.equal(0)
  checks |> should.equal(64)
  list.each(permits, transport.release_connection_slot)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn rejection_load_does_not_starve_unrelated_ips_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let sockets = start_many()
  let assert Ok(held) = transport.acquire_connection_slot(sockets, "held")
  let completed = process.new_subject()
  let _spammer =
    process.spawn(fn() {
      list.each(list.repeat(Nil, 128), fn(_) {
        transport.acquire_connection_slot(sockets, "held")
        |> should.equal(Error(Nil))
      })
      process.send(completed, Nil)
    })
  list.repeat(Nil, 64)
  |> list.index_map(fn(_, index) {
    let assert Ok(permit) =
      transport.acquire_connection_slot(sockets, int.to_string(index))
    transport.release_connection_slot(permit)
  })
  |> list.each(fn(_) { Nil })
  process.receive(completed, 5000) |> should.equal(Ok(Nil))
  transport.release_connection_slot(held)
  wait_empty(sockets)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn cancellation_publication_survives_interruption_and_restart_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  list.each([False, True], fn(restart) {
    let sockets = start(4, 4096)
    let assert option.Some(handle) =
      beryl.configured_connection_limiter(sockets)
    let assert Ok(option.Some(cancelled)) =
      connection_limit.acquire_optional(option.Some(handle), "192.0.2.1")
    let assert Ok(held) =
      transport.acquire_connection_slot(sockets, "192.0.2.2")
    wait_empty(sockets)
    let assert Ok(old_limiter) = beryl.app_limiter_pid(sockets)
    test_helper.suspend_process(old_limiter)
    let published = process.new_subject()
    let publisher =
      process.spawn(fn() {
        publish_cancellation(cancelled)
        process.send(published, Nil)
      })
    process.receive(published, 1000) |> should.equal(Ok(Nil))
    test_helper.wait_until(fn() { !process.is_alive(publisher) }, 1000, 1)
    case restart {
      False -> test_helper.resume_process(old_limiter)
      True -> {
        process.kill(old_limiter)
        test_helper.wait_until(
          fn() {
            case beryl.app_limiter_pid(sockets) {
              Ok(limiter) -> limiter != old_limiter
              Error(Nil) -> False
            }
          },
          1000,
          1,
        )
      }
    }
    let assert Ok(replacement) =
      transport.acquire_connection_slot(sockets, "192.0.2.1")
    connection_limit.release_optional(option.Some(cancelled))
    transport.acquire_connection_slot(sockets, "192.0.2.3")
    |> should.equal(Error(Nil))
    transport.acquire_connection_slot(sockets, "192.0.2.1")
    |> should.equal(Error(Nil))
    transport.release_connection_slot(held)
    transport.release_connection_slot(replacement)
    beryl.stop(sockets) |> should.equal(Ok(Nil))
  })
}

pub fn unchanged_bind_release_complete_and_sweep_do_not_persist_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let sockets = start_many()
  let assert Ok(permit) =
    connection_limit.acquire_optional(
      beryl.configured_connection_limiter(sockets),
      "held",
    )
  wait_empty(sockets)
  let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
  sync(limiter)
  let #(writes, _checks) =
    measure(limiter, fn() {
      connection_limit.bind_optional(permit) |> should.equal(Ok(Nil))
      no_op_turns(limiter)
      sync(limiter)
    })
  writes |> should.equal(0)
  connection_limit.release_optional(permit)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn rate_rejections_still_persist_bucket_updates_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_connection_rate_per_ip(per_second: 1, burst: 1),
      init: fn(_) { #(Nil, []) },
      update: fn(model: Nil, _: socket.Input(Nil)) { socket.Next(model, []) },
    )
  let assert Ok(first) = transport.acquire_connection_slot(sockets, "rate")
  transport.release_connection_slot(first)
  let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
  sync(limiter)
  let #(writes, _checks) =
    measure(limiter, fn() {
      list.each(list.repeat(Nil, 2), fn(_) {
        transport.acquire_connection_slot(sockets, "rate")
        |> should.equal(Error(Nil))
      })
      sync(limiter)
    })
  writes |> should.equal(2)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

fn start(items: Int, bytes: Int) -> beryl.Sockets {
  let assert Ok(limits) = overload.limits(items: items, bytes: bytes)
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections(2)
        |> beryl.with_max_connections_per_ip(1)
        |> beryl.with_connection_queue_limits(limits),
      init: fn(_) { #(Nil, []) },
      update: fn(model: Nil, _: socket.Input(Nil)) { socket.Next(model, []) },
    )
  sockets
}

fn occupancy(sockets: beryl.Sockets) -> overload.Occupancy {
  let assert option.Some(limiter) = beryl.configured_connection_limiter(sockets)
  let assert Ok(snapshot) = connection_limit.queue_snapshot(limiter)
  snapshot
}

fn wait_empty(sockets: beryl.Sockets) -> Nil {
  test_helper.wait_until(fn() { occupancy(sockets).items == 0 }, 1000, 1)
}

fn abandon_request(sockets: beryl.Sockets, expected_items: Int) -> Nil {
  let caller =
    process.spawn_unlinked(fn() {
      let _outcome = transport.acquire_connection_slot(sockets, "192.0.2.2")
    })
  test_helper.wait_until(
    fn() { occupancy(sockets).items == expected_items },
    500,
    1,
  )
  process.kill(caller)
  test_helper.wait_until(fn() { !process.is_alive(caller) }, 500, 1)
}

pub fn timed_out_work_and_cancellations_stay_bounded_test() -> Nil {
  use <- unitest.tag("serial")
  // The sequential runner can retain messages from earlier tests.
  let completed = process.new_subject()
  let _caller =
    process.spawn_unlinked(fn() {
      timed_out_work_and_cancellations_stay_bounded()
      process.send(completed, Nil)
    })
  process.receive(completed, 5000) |> should.equal(Ok(Nil))
}

fn timed_out_work_and_cancellations_stay_bounded() -> Nil {
  let sockets = start(6, 4096)
  let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
  test_helper.suspend_process(limiter)

  list.each(list.repeat(Nil, 20), fn(_) {
    transport.acquire_connection_slot(sockets, "192.0.2.1")
    |> should.equal(Error(Nil))
  })
  let snapshot = occupancy(sockets)
  snapshot.items |> should.equal(6)
  snapshot.high_items |> should.equal(6)
  snapshot.rejected |> should.equal(17)
  should.be_true(snapshot.bytes <= snapshot.max_bytes)
  // Only a coalesced wake and one recovery timer can reach the stalled actor.
  should.be_true(test_helper.mailbox_length(limiter) <= 2)

  test_helper.resume_process(limiter)
  wait_empty(sockets)
  let assert Ok(permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.1")
  transport.release_connection_slot(permit)
  wait_empty(sockets)
  test_helper.mailbox_length(process.self()) |> should.equal(0)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn dead_pending_callers_cannot_strand_capacity_test() -> Nil {
  use <- unitest.tag("serial")
  let sockets = start(6, 4096)
  let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
  test_helper.suspend_process(limiter)

  abandon_request(sockets, 2)
  abandon_request(sockets, 4)
  abandon_request(sockets, 6)
  list.each(list.repeat(Nil, 20), fn(_) {
    transport.acquire_connection_slot(sockets, "192.0.2.3")
    |> should.equal(Error(Nil))
  })
  let rejected =
    server.upgrade(
      request: request.new() |> request.set_path("/socket"),
      sockets: sockets,
      config: server.default_config("/socket"),
      telemetry: transport.telemetry(sockets, transport.Mist),
      request_ip: fn(_) { Ok("192.0.2.3") },
      reject: response.new,
      accept: fn(_, permit) {
        transport.release_connection_slot(permit)
        response.new(101)
      },
      next: fn() { response.new(404) },
    )
  rejected.status |> should.equal(429)
  occupancy(sockets).items |> should.equal(6)
  should.be_true(test_helper.mailbox_length(limiter) <= 2)

  test_helper.resume_process(limiter)
  wait_empty(sockets)
  let assert Ok(first) = transport.acquire_connection_slot(sockets, "192.0.2.2")
  let assert Ok(second) =
    transport.acquire_connection_slot(sockets, "192.0.2.3")
  transport.acquire_connection_slot(sockets, "192.0.2.4")
  |> should.equal(Error(Nil))
  transport.release_connection_slot(first)
  transport.release_connection_slot(second)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn completion_is_reclaimed_if_granted_caller_dies_test() -> Nil {
  use <- unitest.tag("serial")
  let sockets = start(4, 4096)
  let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
  test_helper.suspend_process(limiter)
  let caller =
    process.spawn_unlinked(fn() {
      let _outcome = transport.acquire_connection_slot(sockets, "192.0.2.1")
    })
  test_helper.wait_until(fn() { occupancy(sockets).items == 2 }, 500, 1)
  test_helper.suspend_process(caller)
  test_helper.resume_process(limiter)
  // The reply is buffered in the suspended caller. Only its completion remains.
  test_helper.wait_until(fn() { occupancy(sockets).items == 1 }, 500, 1)
  process.kill(caller)
  wait_empty(sockets)
  let assert Ok(permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.1")
  transport.release_connection_slot(permit)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn release_bypasses_saturation_and_is_coalesced_test() -> Nil {
  use <- unitest.tag("serial")
  let sockets = start(4, 4096)
  let assert Ok(permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.1")
  wait_empty(sockets)
  let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
  test_helper.suspend_process(limiter)
  abandon_request(sockets, 2)
  abandon_request(sockets, 4)
  transport.bind_connection_slot(permit) |> should.equal(Error(Nil))
  list.each(list.repeat(Nil, 20), fn(_) {
    transport.release_connection_slot(permit)
  })
  should.be_true(test_helper.mailbox_length(limiter) <= 3)
  occupancy(sockets).items |> should.equal(4)
  test_helper.resume_process(limiter)
  wait_empty(sockets)
  let assert Ok(next) = transport.acquire_connection_slot(sockets, "192.0.2.1")
  transport.release_connection_slot(next)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn bind_and_release_tolerate_unavailable_limiter_test() -> Nil {
  let sockets = start(4, 4096)
  let assert Ok(first) = transport.acquire_connection_slot(sockets, "192.0.2.1")
  let assert Ok(second) =
    transport.acquire_connection_slot(sockets, "192.0.2.2")
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  transport.bind_connection_slot(first) |> should.equal(Error(Nil))
  transport.release_connection_slot(first)
  transport.release_connection_slot(second)
}

pub fn failed_bind_caller_dies_after_cancellation_test() -> Nil {
  use <- unitest.tag("serial")
  let sockets = start(4, 4096)
  let assert option.Some(handle) = beryl.configured_connection_limiter(sockets)
  let assert Ok(first) =
    connection_limit.acquire_optional(option.Some(handle), "192.0.2.1")
  let assert Ok(second) =
    transport.acquire_connection_slot(sockets, "192.0.2.2")
  wait_empty(sockets)
  let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
  test_helper.suspend_process(limiter)
  abandon_request(sockets, 2)
  abandon_request(sockets, 4)
  let cancelled = process.new_subject()
  let blocked = process.new_subject()
  let binder =
    process.spawn_unlinked(fn() {
      connection_limit.bind_optional_with_cancel_hook(first, fn() {
        process.send(cancelled, Nil)
        let _ = process.receive(blocked, 5000)
        panic as "Cancelled binder must be killed before notification"
      })
      |> should.equal(Error(Nil))
    })
  process.receive(cancelled, 1000) |> should.equal(Ok(Nil))
  process.kill(binder)
  test_helper.wait_until(fn() { !process.is_alive(binder) }, 500, 1)
  // The acquiring owner (this process) stays alive. Duplicate releases cannot
  // supply the missing notification, and must not grow the stalled mailbox.
  list.each(list.repeat(Nil, 20), fn(_) {
    connection_limit.release_optional(first)
  })
  should.be_true(test_helper.mailbox_length(limiter) <= 2)
  test_helper.resume_process(limiter)
  wait_empty(sockets)
  let recovered = process.new_subject()
  test_helper.wait_until(
    fn() {
      case transport.acquire_connection_slot(sockets, "192.0.2.1") {
        Ok(permit) -> {
          process.send(recovered, permit)
          True
        }
        Error(Nil) -> False
      }
    },
    1000,
    1,
  )
  let assert Ok(replacement) = process.receive(recovered, 0)
  // Recovery restores both ceilings, without releasing the unaffected holder
  // or decrementing the cancelled reservation more than once.
  transport.acquire_connection_slot(sockets, "192.0.2.1")
  |> should.equal(Error(Nil))
  transport.acquire_connection_slot(sockets, "192.0.2.3")
  |> should.equal(Error(Nil))
  transport.release_connection_slot(second)
  transport.acquire_connection_slot(sockets, "192.0.2.1")
  |> should.equal(Error(Nil))
  let assert Ok(other) = transport.acquire_connection_slot(sockets, "192.0.2.2")
  transport.release_connection_slot(other)
  transport.release_connection_slot(replacement)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn replacement_discards_pending_work_but_preserves_holders_test() -> Nil {
  use <- unitest.tag("serial")
  let sockets = start(4, 4096)
  let assert Ok(first) = transport.acquire_connection_slot(sockets, "192.0.2.1")
  wait_empty(sockets)
  let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
  test_helper.suspend_process(limiter)
  abandon_request(sockets, 2)
  abandon_request(sockets, 4)
  process.kill(limiter)
  test_helper.wait_until(
    fn() {
      case beryl.app_limiter_pid(sockets) {
        Ok(replacement) -> replacement != limiter
        Error(Nil) -> False
      }
    },
    1000,
    1,
  )
  occupancy(sockets).items |> should.equal(0)
  transport.acquire_connection_slot(sockets, "192.0.2.1")
  |> should.equal(Error(Nil))
  let assert Ok(second) =
    transport.acquire_connection_slot(sockets, "192.0.2.2")
  transport.acquire_connection_slot(sockets, "192.0.2.3")
  |> should.equal(Error(Nil))
  transport.release_connection_slot(first)
  let assert Ok(third) = transport.acquire_connection_slot(sockets, "192.0.2.1")
  transport.release_connection_slot(second)
  transport.release_connection_slot(third)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn oversized_peer_ip_is_rejected_before_publication_test() -> Nil {
  let sockets = start(4, 1024)
  transport.acquire_connection_slot(sockets, string.repeat("x", 1025))
  |> should.equal(Error(Nil))
  let snapshot = occupancy(sockets)
  snapshot.items |> should.equal(0)
  snapshot.high_items |> should.equal(0)
  snapshot.rejected |> should.equal(1)
  let assert Ok(permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.1")
  transport.release_connection_slot(permit)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn replacement_rejects_unacknowledged_reply_from_old_limiter_test() -> Nil {
  use <- unitest.tag("serial")
  let sockets = start(4, 4096)
  let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
  test_helper.suspend_process(limiter)
  let result = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      process.send(
        result,
        transport.acquire_connection_slot(sockets, "192.0.2.1"),
      )
    })
  test_helper.wait_until(fn() { occupancy(sockets).items == 2 }, 500, 1)
  test_helper.suspend_process(caller)
  test_helper.resume_process(limiter)
  test_helper.wait_until(fn() { occupancy(sockets).items == 1 }, 500, 1)
  process.kill(limiter)
  test_helper.wait_until(
    fn() {
      case beryl.app_limiter_pid(sockets) {
        Ok(replacement) -> replacement != limiter
        Error(Nil) -> False
      }
    },
    1000,
    1,
  )
  // Acquiring from the replacement is also a barrier for checkpoint recovery.
  let assert Ok(permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.1")
  test_helper.resume_process(caller)
  process.receive(result, 500) |> should.equal(Ok(Error(Nil)))
  transport.release_connection_slot(permit)
  wait_empty(sockets)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn checkpoint_updates_stay_small_as_holder_count_grows_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(15_000)
  list.each([1, 16, 128], fn(holders) {
    let sockets = start_many()
    let held =
      list.repeat(Nil, holders)
      |> list.index_map(fn(_, index) {
        let assert Ok(permit) =
          connection_limit.acquire_optional(
            beryl.configured_connection_limiter(sockets),
            int.to_string(index),
          )
        permit
      })
    wait_empty(sockets)
    let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
    sync(limiter)
    let #(writes, deletes, largest) =
      measure_checkpoint(limiter, fn() {
        let assert Ok(permit) =
          connection_limit.acquire_optional(
            beryl.configured_connection_limiter(sockets),
            "changed",
          )
        let bound = process.new_subject()
        let owner =
          process.spawn(fn() {
            let finish = process.new_subject()
            process.send(bound, #(
              connection_limit.bind_optional(permit),
              finish,
            ))
            process.receive(finish, 5000) |> should.equal(Ok(Nil))
          })
        let assert Ok(#(Ok(Nil), finish)) = process.receive(bound, 1000)
        // Return ownership before letting the temporary owner exit.
        connection_limit.bind_optional(permit) |> should.equal(Ok(Nil))
        process.send(finish, Nil)
        test_helper.wait_until(fn() { !process.is_alive(owner) }, 1000, 1)
        connection_limit.release_optional(permit)
        sync(limiter)
      })
    writes |> should.equal(3)
    deletes |> should.equal(1)
    // One reservation, not the registry; allow for opaque token internals.
    should.be_true(largest < 128)
    list.each(held, connection_limit.release_optional)
    beryl.stop(sockets) |> should.equal(Ok(Nil))
  })
}

pub fn cancellation_batches_preserve_counts_across_restart_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(15_000)
  list.each([False, True], fn(restart) {
    let assert Ok(sockets) =
      app_test_helper.start_app(
        beryl.config(wire.phoenix_codec())
          |> beryl.with_max_connections(33)
          |> beryl.with_max_connections_per_ip(1),
        init: fn(_) { #(Nil, []) },
        update: fn(model: Nil, _: socket.Input(Nil)) { socket.Next(model, []) },
      )
    let cancelled =
      list.repeat(Nil, 32)
      |> list.index_map(fn(_, index) {
        let assert Ok(option.Some(permit)) =
          connection_limit.acquire_optional(
            beryl.configured_connection_limiter(sockets),
            int.to_string(index),
          )
        permit
      })
    let assert Ok(held) = transport.acquire_connection_slot(sockets, "held")
    wait_empty(sockets)
    let assert Ok(old_limiter) = beryl.app_limiter_pid(sockets)
    test_helper.suspend_process(old_limiter)
    list.each(cancelled, publish_cancellation)
    case restart {
      False -> test_helper.resume_process(old_limiter)
      True -> {
        process.kill(old_limiter)
        test_helper.wait_until(
          fn() {
            case beryl.app_limiter_pid(sockets) {
              Ok(replacement) -> replacement != old_limiter
              Error(Nil) -> False
            }
          },
          1000,
          1,
        )
      }
    }
    let assert Ok(limiter) = beryl.app_limiter_pid(sockets)
    recover_queue(limiter)
    let replacements =
      list.repeat(Nil, 32)
      |> list.index_map(fn(_, index) {
        let assert Ok(permit) =
          transport.acquire_connection_slot(sockets, int.to_string(index))
        permit
      })
    list.each(cancelled, fn(permit) {
      connection_limit.release_optional(option.Some(permit))
    })
    transport.acquire_connection_slot(sockets, "held")
    |> should.equal(Error(Nil))
    transport.acquire_connection_slot(sockets, "extra")
    |> should.equal(Error(Nil))
    list.each(replacements, transport.release_connection_slot)
    transport.release_connection_slot(held)
    beryl.stop(sockets) |> should.equal(Ok(Nil))
  })
}
