import app_test_helper
import beryl
import beryl/channel
import beryl/group
import beryl/overload
import beryl/presence
import beryl/snapshot
import beryl/socket
import beryl/transport
import beryl/transport/server
import beryl/wire
import channel_dispatch_helper as helper
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option
import gleam/set
import gleam/string
import gleeunit/should
import rasa/atomic
import test_helper
import unitest

@external(erlang, "beryl_test_process_ffi", "with_suspended")
fn with_suspended(pid: process.Pid, action: fn() -> a) -> a

@external(erlang, "beryl_test_process_ffi", "recovery_wake_counts")
fn recovery_wake_counts(router: process.Pid) -> List(Int)

pub fn recovery_ticks_do_not_multiply_pending_drain_wakes_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config() |> beryl.with_router_queue_limits(limits(64, 32_768)),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let router = app_test_helper.runtime_pid(sockets)
  recovery_wake_counts(router) |> should.equal(list.repeat(1, 8))
  transport.runtime_pid(sockets) |> should.equal(Ok(router))
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn rejected_socket_closer_does_not_block_or_kill_router_test() -> Nil {
  use <- unitest.tag("serial")
  list.each([False, True], fn(raise) {
    use <- test_helper.with_isolated_caller(5000)
    let entered = process.new_subject()
    let closing = process.new_subject()
    // Match real transports' coalesced close callback.
    let close_once = atomic.new()
    let senders = process.new_subject()
    let assert Ok(sockets) =
      app_test_helper.start_app(
        config() |> beryl.with_socket_queue_limits(limits(2, 4096)),
        init: fn(info) {
          case info.socket_id {
            "overloaded" -> process.send(senders, info.self)
            _ -> Nil
          }
          #(Nil, [])
        },
        update: fn(model, input) {
          case input {
            socket.Info(Nil) -> {
              let release = process.new_subject()
              process.send(entered, release)
              process.receive(release, 2000) |> should.equal(Ok(Nil))
              socket.Next(model, [])
            }
            socket.Join(..)
            | socket.Message(..)
            | socket.Binary(..)
            | socket.Closed(..) ->
              app_test_helper.accepting_update(model, input)
          }
        },
      )
    let router = app_test_helper.runtime_pid(sockets)
    let assert Ok(owner) = transport.runtime_pid(sockets)
    transport.admit_socket(
      sockets:,
      owner:,
      socket_id: "overloaded",
      send: fn(_) { Ok(Nil) },
      send_binary: fn(_) { Ok(Nil) },
      codec: option.None,
      seed: socket.empty_seed(),
      close: fn() {
        case atomic.compare_exchange(close_once, 0, 1) {
          Error(_) -> Nil
          Ok(Nil) -> {
            let close_release = process.new_subject()
            process.send(closing, #(process.self(), close_release))
            case raise {
              True -> panic as "test closer failed"
              False ->
                process.receive(close_release, 2000) |> should.equal(Ok(Nil))
            }
          }
        }
      },
    )
    |> should.equal(Ok(Nil))
    let healthy = app_test_helper.connect(sockets, "healthy")
    let assert Ok(sender) = process.receive(senders, 1000)
    socket.notify(sender, Nil) |> should.equal(Ok(Nil))
    let assert Ok(release) = process.receive(entered, 1000)
    app_test_helper.route(
      sockets,
      "overloaded",
      "[null,\"fill\",\"phoenix\",\"heartbeat\",{}]",
    )
    app_test_helper.route(
      sockets,
      "overloaded",
      "[null,\"overflow\",\"phoenix\",\"heartbeat\",{}]",
    )
    let assert Ok(#(closer, close_release)) = process.receive(closing, 1000)
    app_test_helper.route(
      sockets,
      "healthy",
      "[null,\"live-router\",\"phoenix\",\"heartbeat\",{}]",
    )
    app_test_helper.recv(healthy)
    |> should.equal(
      "[null,\"live-router\",\"phoenix\",\"phx_reply\",{\"status\":\"ok\",\"response\":{}}]",
    )
    transport.runtime_pid(sockets) |> should.equal(Ok(router))
    let monitor = process.monitor(closer)
    process.send(close_release, Nil)
    process.send(release, Nil)
    test_helper.wait_until(
      fn() {
        let assert Ok(current) = snapshot.get(sockets)
        snapshot.connected_sockets(current) == 1
      },
      1000,
      5,
    )
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
    |> should.be_ok
    process.demonitor_process(monitor)
    process.receive(closing, 0) |> should.be_error
    beryl.stop(sockets) |> should.equal(Ok(Nil))
  })
}

pub fn rejected_broadcast_aborts_later_effects_test() -> Nil {
  use <- unitest.tag("serial")
  list.each([False, True], rejected_broadcast_aborts_later_effects)
}

fn rejected_broadcast_aborts_later_effects(disconnect_first: Bool) -> Nil {
  let entered = process.new_subject()
  let closed = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config()
        |> beryl.with_effect_limits(limits(2, 32_768))
        |> beryl.with_router_queue_limits(limits(64, 4096)),
      init: app_test_helper.accepting_init,
      update: fn(model, input) {
        case input {
          socket.Message(topic, "reject", _, _) -> {
            let release = process.new_subject()
            process.send(entered, release)
            process.receive_forever(release)
            socket.Next(model, [
              socket.Broadcast(
                topic,
                "oversized",
                json.string(string.repeat("x", 8192)),
              ),
              socket.Push(topic, "unexpected", json.null()),
            ])
          }
          socket.Join(..)
          | socket.Message(..)
          | socket.Binary(..)
          | socket.Closed(..)
          | socket.Info(..) -> app_test_helper.accepting_update(model, input)
        }
      },
    )
  let frames = process.new_subject()
  let assert Ok(owner) = transport.runtime_pid(sockets)
  transport.admit_socket(
    sockets:,
    owner:,
    socket_id: "broadcast-rejected",
    send: fn(frame) {
      process.send(frames, frame)
      Ok(Nil)
    },
    send_binary: fn(_) { Ok(Nil) },
    codec: option.None,
    seed: socket.empty_seed(),
    close: fn() { process.send(closed, Nil) },
  )
  |> should.equal(Ok(Nil))
  helper.join(sockets, "broadcast-rejected", "room:a", "j", "r")
  helper.recv(frames) |> string.contains("\"status\":\"ok\"") |> should.be_true
  helper.push(sockets, "broadcast-rejected", "room:a", "reject", "message")
  let assert Ok(release) = process.receive(entered, 1000)
  case disconnect_first {
    False -> Nil
    True -> {
      transport.socket_disconnected(sockets, "broadcast-rejected")
      snapshot.get(sockets) |> should.be_ok
      Nil
    }
  }
  process.send(release, Nil)
  process.receive(closed, 1000) |> should.equal(Ok(Nil))
  helper.recv(frames) |> string.contains("phx_error") |> should.be_true
  app_test_helper.recv_none(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn full_presence_queue_during_close_finishes_teardown_test() -> Nil {
  use <- unitest.tag("serial")
  list.each(
    [#(False, False), #(True, False), #(False, True), #(True, True)],
    fn(scenario) {
      use <- test_helper.with_isolated_caller(5000)
      let #(explicit_untrack, stale_ack) = scenario
      let entered = process.new_subject()
      let assert Ok(handle) =
        presence.start(
          presence.default_config("close-admission")
          |> presence.with_queue_limits(limits(4, 4096))
          |> presence.with_on_diff(fn(diff) {
            case
              stale_ack
              && {
                presence.diff_joins(diff, "room:stale") != []
                || presence.diff_leaves(diff, "room:a") != []
              }
            {
              True -> {
                let release = process.new_subject()
                process.send(entered, release)
                process.receive_forever(release)
              }
              False -> Nil
            }
          }),
        )
      let started = process.new_subject()
      let assert Ok(sockets) =
        app_test_helper.start_app(
          beryl.config(wire.phoenix_codec())
            |> beryl.with_presence_handle(handle)
            |> beryl.with_presence_op_timeout(500),
          init: fn(info) {
            case info.socket_id {
              "closing" -> process.send(started, #(info.self, process.self()))
              _ -> Nil
            }
            #(info.socket_id, [])
          },
          update: fn(id, input: socket.Input(Nil)) {
            case input {
              socket.Join(topic, _, ref) if id == "closing" ->
                socket.Next(id, [
                  socket.AcceptJoin(ref, option.None),
                  socket.PresenceTrack(topic, "user", json.null()),
                  socket.Push(topic, "ready", json.null()),
                ])
              socket.Closed("room:a" as topic, _)
                if explicit_untrack && id == "closing"
              ->
                socket.Next(id, [
                  socket.PresenceUntrack(topic, "user"),
                  socket.Broadcast("room:watch", "unexpected", json.null()),
                ])
              socket.Join(_, _, ref) ->
                socket.Next(id, [socket.AcceptJoin(ref, option.None)])
              socket.Closed(..)
              | socket.Message(..)
              | socket.Binary(..)
              | socket.Info(..) -> socket.Next(id, [])
            }
          },
        )
      let healthy = helper.connect(sockets, "healthy")
      helper.join(sockets, "healthy", "room:watch", "watch", "watch")
      let _ = helper.recv(healthy)
      helper.join(sockets, "healthy", "room:a", "observer", "observer")
      let _ = helper.recv(healthy)
      let closed = process.new_subject()
      let frames =
        app_test_helper.connect_with_close(sockets, "closing", fn() {
          process.send(closed, Nil)
        })
      let assert Ok(#(sender, pid)) = process.receive(started, 1000)
      let monitor = process.monitor(pid)
      helper.join(sockets, "closing", "room:a", "j", "join")
      helper.recv(frames) |> string.contains("phx_reply") |> should.be_true
      let tracked = [helper.recv(frames), helper.recv(frames)]
      list.each(["presence_diff", "ready"], fn(event) {
        tracked |> list.any(string.contains(_, event)) |> should.be_true
      })
      helper.recv(healthy) |> string.contains("\"user\"") |> should.be_true
      test_helper.wait_until(
        fn() {
          let assert Ok(current) = presence.queue_snapshot(handle)
          current.items == 1
        },
        1000,
        5,
      )
      let assert Ok(presence_pid) =
        process.subject_owner(presence.subject(handle))
      let acknowledgements = process.new_subject()
      let fill = fn(operation_ids) {
        list.each(operation_ids, fn(operation_id) {
          presence.untrack_async(
            handle,
            [],
            "fill",
            operation_id,
            acknowledgements,
          )
          |> should.equal(Ok(Nil))
        })
      }
      let filled = case stale_ack {
        False -> {
          with_suspended(presence_pid, fn() {
            fill([1, 2, 3])
            helper.leave(sockets, "closing", "room:a", "j", "leave")
            helper.recv(frames)
            |> string.contains("\"leave\"")
            |> should.be_true
            helper.recv(frames)
            |> string.contains("phx_error")
            |> should.be_true
            process.receive(closed, 1000) |> should.equal(Ok(Nil))
          })
          [1, 2, 3]
        }
        True -> {
          helper.join(sockets, "closing", "room:stale", "stale", "stale")
          helper.recv(frames) |> string.contains("phx_reply") |> should.be_true
          let assert Ok(release_track) = process.receive(entered, 1000)
          let assert Ok(ready) = process.receive(frames, 2000)
          ready |> string.contains("ready") |> should.be_true
          helper.leave(sockets, "closing", "room:a", "j", "leave")
          helper.recv(frames) |> string.contains("\"leave\"") |> should.be_true
          test_helper.wait_until(
            fn() {
              let assert Ok(current) = presence.queue_snapshot(handle)
              current.items == 3
            },
            1000,
            5,
          )
          // Hold the stale ack until cleanup is parked and its queue is full.
          let release_untrack =
            with_suspended(pid, fn() {
              process.send(release_track, Nil)
              let assert Ok(release_untrack) = process.receive(entered, 1000)
              fill([1, 2])
              release_untrack
            })
          helper.recv(frames) |> string.contains("phx_error") |> should.be_true
          helper.recv(frames) |> string.contains("phx_error") |> should.be_true
          process.receive(closed, 1000) |> should.equal(Ok(Nil))
          process.send(release_untrack, Nil)
          [1, 2]
        }
      }
      let leave = helper.recv(healthy)
      leave |> string.contains("presence_diff") |> should.be_true
      leave |> string.contains("\"leaves\":{\"user\"") |> should.be_true
      let assert Ok(process.ProcessDown(reason: process.Normal, ..)) =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(down) { down })
        |> process.selector_receive(1000)
      socket.queue_snapshot(sender) |> should.equal(Error(overload.Unavailable))
      test_helper.wait_until(
        fn() {
          let assert Ok(current) = snapshot.get(sockets)
          snapshot.connected_sockets(current) == 1
        },
        1000,
        5,
      )
      test_helper.wait_until(
        fn() { presence.list(handle, "room:a") == Ok([]) },
        1000,
        5,
      )
      list.each(filled, fn(_) {
        let assert Ok(presence.MutationAck(outcome: presence.Untracked, ..)) =
          process.receive(acknowledgements, 1000)
        Nil
      })
      app_test_helper.recv_none(frames)
      app_test_helper.recv_none(healthy)
      beryl.stop(sockets) |> should.equal(Ok(Nil))
    },
  )
}

pub fn rejected_index_closes_without_join_success_or_later_effects_test() -> Nil {
  use <- unitest.tag("serial")
  list.each([False, True], rejected_index_closes)
}

fn rejected_index_closes(disconnect_first: Bool) -> Nil {
  let entered = process.new_subject()
  let healthy_entered = process.new_subject()
  let senders = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config()
        |> beryl.with_effect_limits(limits(3, 4096))
        |> beryl.with_router_queue_limits(limits(1, 4096)),
      init: fn(info) {
        case info.socket_id {
          "rejected" -> process.send(senders, info.self)
          _ -> Nil
        }
        app_test_helper.accepting_init(info)
      },
      update: fn(model, input) {
        case input {
          socket.Join("room:a", _, _) | socket.Join("room:existing", _, _) -> {
            let release = process.new_subject()
            process.send(healthy_entered, release)
            process.receive_forever(release)
            app_test_helper.accepting_update(model, input)
          }
          socket.Join("room:reject", _, ref) -> {
            let release = process.new_subject()
            process.send(entered, release)
            process.receive_forever(release)
            socket.Next(model, [
              socket.AcceptJoin(ref, option.None),
              socket.Push("room:existing", "unexpected", json.null()),
              socket.Broadcast("room:a", "unexpected", json.null()),
            ])
          }
          socket.Join(..)
          | socket.Message(..)
          | socket.Binary(..)
          | socket.Closed(..)
          | socket.Info(..) -> app_test_helper.accepting_update(model, input)
        }
      },
    )
  let healthy = helper.connect(sockets, "healthy")
  test_helper.wait_until(
    fn() {
      let assert Ok(queue) = snapshot.queue(sockets)
      queue.items == 0
    },
    1000,
    5,
  )
  helper.join(sockets, "healthy", "room:a", "j", "r")
  let assert Ok(healthy_release) = process.receive(healthy_entered, 1000)
  // AcceptJoin must not compete with its inbound join's router reservation.
  test_helper.wait_until(
    fn() {
      let assert Ok(queue) = snapshot.queue(sockets)
      queue.items == 0
    },
    1000,
    5,
  )
  process.send(healthy_release, Nil)
  helper.recv(healthy)
  |> string.contains("\"status\":\"ok\"")
  |> should.be_true
  test_helper.wait_until(
    fn() {
      let assert Ok(queue) = snapshot.queue(sockets)
      queue.items == 0
    },
    1000,
    5,
  )
  let frames = process.new_subject()
  let closed = process.new_subject()
  let assert Ok(owner) = transport.runtime_pid(sockets)
  let assert Ok(Nil) =
    transport.admit_socket(
      sockets:,
      owner:,
      socket_id: "rejected",
      send: fn(frame) {
        process.send(frames, frame)
        Ok(Nil)
      },
      send_binary: fn(_) { Ok(Nil) },
      codec: option.None,
      seed: socket.empty_seed(),
      close: fn() { process.send(closed, Nil) },
    )
  let assert Ok(sender) = process.receive(senders, 1000)
  test_helper.wait_until(
    fn() {
      let assert Ok(queue) = snapshot.queue(sockets)
      queue.items == 0
    },
    1000,
    5,
  )
  helper.join(sockets, "rejected", "room:existing", "existing", "first")
  let assert Ok(existing_release) = process.receive(healthy_entered, 1000)
  test_helper.wait_until(
    fn() {
      let assert Ok(queue) = snapshot.queue(sockets)
      queue.items == 0
    },
    1000,
    5,
  )
  process.send(existing_release, Nil)
  helper.recv(frames)
  |> string.contains("\"status\":\"ok\"")
  |> should.be_true
  test_helper.wait_until(
    fn() {
      let assert Ok(queue) = snapshot.queue(sockets)
      queue.items == 0
    },
    1000,
    5,
  )
  helper.join(sockets, "rejected", "room:reject", "j", "r")
  let assert Ok(release) = process.receive(entered, 1000)
  test_helper.wait_until(
    fn() {
      let assert Ok(queue) = snapshot.queue(sockets)
      queue.items == 0
    },
    1000,
    5,
  )
  case disconnect_first {
    False -> Nil
    True -> {
      transport.socket_disconnected(sockets, "rejected")
      snapshot.get(sockets) |> should.be_ok
      socket.notify(sender, Nil) |> should.equal(Error(overload.Closed))
    }
  }
  // The stats reply can arrive before its router reservation is released.
  test_helper.wait_until(
    fn() {
      let assert Ok(queue) = snapshot.queue(sockets)
      queue.items == 0
    },
    1000,
    5,
  )
  with_suspended(owner, fn() {
    beryl.broadcast(sockets, "room:a", "queued", json.null())
    |> should.equal(Ok(Nil))
    process.send(release, Nil)
    process.receive(closed, 1000) |> should.equal(Ok(Nil))
  })
  helper.recv(healthy) |> string.contains("queued") |> should.be_true
  test_helper.wait_until(
    fn() {
      case snapshot.get(sockets) {
        Ok(current) -> snapshot.connected_sockets(current) == 1
        Error(_) -> False
      }
    },
    1000,
    5,
  )
  helper.recv(frames) |> string.contains("phx_error") |> should.be_true
  app_test_helper.recv_none(frames)
  app_test_helper.recv_none(healthy)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

@external(erlang, "beryl_test_process_ffi", "mailbox_length")
fn mailbox_length(pid: process.Pid) -> Int

@external(erlang, "beryl_test_process_ffi", "stale_lifecycle_signals")
fn stale_lifecycle_signals(
  router: process.Pid,
  id: String,
  old_actor: process.Pid,
) -> Nil

pub fn abandoned_admission_stops_blocked_initializer_test() -> Nil {
  list.each([True, False], fn(kill_caller) {
    let entered = process.new_subject()
    let assert Ok(sockets) =
      app_test_helper.start_app(
        config(),
        init: fn(_) {
          process.send(entered, process.self())
          let _ = process.receive_forever(process.new_subject())
          #(Nil, [])
        },
        update: app_test_helper.accepting_update,
      )
    let assert Ok(owner) = transport.runtime_pid(sockets)
    let result = process.new_subject()
    let caller =
      process.spawn_unlinked(fn() {
        let admitted =
          transport.admit_socket(
            sockets:,
            owner:,
            socket_id: "abandoned",
            send: fn(_) { Ok(Nil) },
            send_binary: fn(_) { Ok(Nil) },
            codec: option.None,
            seed: socket.empty_seed(),
            close: fn() { Nil },
          )
        process.send(result, admitted)
      })
    let assert Ok(child) = process.receive(entered, 1000)
    let monitor = process.monitor(child)
    case kill_caller {
      True -> process.kill(caller)
      False -> process.receive(result, 2000) |> should.equal(Ok(Error(Nil)))
    }
    let assert Ok(_) =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(down) { down })
      |> process.selector_receive(1000)
    test_helper.wait_until(
      fn() {
        let assert Ok(current) = snapshot.get(sockets)
        snapshot.connected_sockets(current) == 0
      },
      1000,
      5,
    )
    test_helper.wait_until(
      fn() {
        let assert Ok(queue) = snapshot.queue(sockets)
        queue.items == 0
      },
      1000,
      5,
    )
    beryl.stop(sockets) |> should.equal(Ok(Nil))
  })
}

pub fn stale_index_and_close_signals_do_not_change_replacement_test() -> Nil {
  let actors = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config(),
      init: fn(_) {
        process.send(actors, process.self())
        #(Nil, [])
      },
      update: app_test_helper.accepting_update,
    )
  let old_frames = helper.connect(sockets, "reused")
  let assert Ok(old_actor) = process.receive(actors, 1000)
  helper.join(sockets, "reused", "room:a", "j", "r")
  let _ = helper.recv(old_frames)
  transport.socket_disconnected(sockets, "reused")
  let _ = helper.recv(old_frames)
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = snapshot.get(sockets)
      snapshot.connected_sockets(current) == 0
    },
    1000,
    5,
  )
  let frames = helper.connect(sockets, "reused")
  let assert Ok(_) = process.receive(actors, 1000)
  helper.join(sockets, "reused", "room:a", "new", "r")
  let _ = helper.recv(frames)
  let assert Ok(router) = transport.runtime_pid(sockets)
  stale_lifecycle_signals(router, "reused", old_actor)
  beryl.broadcast(sockets, "room:a", "still_joined", json.null())
  |> should.equal(Ok(Nil))
  helper.recv(frames) |> string.contains("still_joined") |> should.be_true
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn shutdown_sends_one_terminal_request_per_socket_test() -> Nil {
  let entered = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config(),
      init: fn(info) { #(info.socket_id, []) },
      update: fn(id, input) {
        case input {
          socket.Join(_, _, ref) ->
            socket.Next(id, [socket.AcceptJoin(ref, option.None)])
          socket.Closed(..) if id == "blocked" -> {
            let release = process.new_subject()
            process.send(entered, #(process.self(), release))
            process.receive_forever(release)
            socket.Next(id, [])
          }
          socket.Message(..)
          | socket.Binary(..)
          | socket.Closed(..)
          | socket.Info(..) -> socket.Next(id, [])
        }
      },
    )
  let connections =
    list.map(["blocked", "one", "two", "three", "four", "five"], fn(id) {
      let frames = helper.connect(sockets, id)
      helper.join(sockets, id, "room:a", "j", "r")
      let _ = helper.recv(frames)
      frames
    })
  let stopped = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() { process.send(stopped, beryl.stop(sockets)) })
  let assert Ok(#(owner, release)) = process.receive(entered, 1000)
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = snapshot.get(sockets)
      snapshot.connected_sockets(current) == 1
    },
    1000,
    5,
  )
  list.each(list.repeat(Nil, 1000), fn(_) {
    beryl.stop(sockets) |> should.equal(Error(beryl.NotRunning))
  })
  mailbox_length(owner) |> fn(count) { count <= 3 } |> should.be_true
  process.send(release, Nil)
  process.receive(stopped, 3000) |> should.equal(Ok(Ok(Nil)))
  list.each(connections, fn(frames) {
    helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  })
}

pub fn unanswered_refs_remain_charged_and_close_reclaims_them_test() -> Nil {
  let senders = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config() |> beryl.with_socket_queue_limits(limits(4, 4096)),
      init: fn(info) {
        process.send(senders, info.self)
        #(Nil, [])
      },
      update: app_test_helper.accepting_update,
    )
  let frames = helper.connect(sockets, "refs")
  let assert Ok(sender) = process.receive(senders, 1000)
  helper.join(sockets, "refs", "room:a", "j", "r")
  let _ = helper.recv(frames)
  list.each([1, 2], fn(count) {
    helper.push(sockets, "refs", "room:a", "unanswered", string.inspect(count))
    test_helper.wait_until(
      fn() {
        let assert Ok(current) = socket.queue_snapshot(sender)
        current.items == count
      },
      1000,
      5,
    )
  })
  helper.push(sockets, "refs", "room:a", "unanswered", "third")
  helper.recv(frames) |> string.contains("phx_error") |> should.be_true
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = snapshot.get(sockets)
      snapshot.connected_sockets(current) == 0
    },
    1000,
    5,
  )
  socket.queue_snapshot(sender) |> should.equal(Error(overload.Unavailable))
  let _ = helper.connect(sockets, "refs")
  let assert Ok(replacement) = process.receive(senders, 1000)
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = socket.queue_snapshot(replacement)
      current.items == 0
    },
    1000,
    5,
  )
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn discarded_ignored_and_broadcast_refs_reclaim_socket_capacity_test() -> Nil {
  let senders = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config() |> beryl.with_socket_queue_limits(limits(4, 4096)),
      init: fn(info) {
        process.send(senders, info.self)
        #(Nil, [])
      },
      update: fn(model, input) {
        case input {
          socket.Join(_, _, ref) ->
            socket.Next(model, [socket.AcceptJoin(ref, option.None)])
          socket.Message(topic, "broadcast", _, option.Some(ref)) ->
            socket.Next(model, [
              socket.Broadcast(topic, "observed", json.null()),
              socket.DiscardReply(ref),
            ])
          socket.Message(_, _, _, option.Some(ref)) ->
            socket.Next(model, [socket.DiscardReply(ref)])
          socket.Message(_, _, _, option.None)
          | socket.Binary(..)
          | socket.Closed(..)
          | socket.Info(..) -> socket.Next(model, [])
        }
      },
    )
  let frames = helper.connect(sockets, "discarded")
  let assert Ok(sender) = process.receive(senders, 1000)
  helper.join(sockets, "discarded", "room:a", "j", "r")
  let _ = helper.recv(frames)

  list.repeat(Nil, 100)
  |> list.index_map(fn(_, count) { count + 1 })
  |> list.each(fn(count) {
    let event = case count % 2 {
      0 -> "broadcast"
      _ -> "ignored"
    }
    helper.push(sockets, "discarded", "room:a", event, string.inspect(count))
    case event {
      "broadcast" ->
        helper.recv(frames) |> string.contains("observed") |> should.be_true
      _ -> Nil
    }
    test_helper.wait_until(
      fn() {
        let assert Ok(current) = socket.queue_snapshot(sender)
        current.items == 0
      },
      1000,
      5,
    )
  })

  let assert Ok(current) = socket.queue_snapshot(sender)
  current.items |> should.equal(0)
  current.high_items |> fn(items) { items <= 4 } |> should.be_true
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn repeated_disconnects_coalesce_while_callback_is_blocked_test() -> Nil {
  use <- unitest.tag("serial")
  let senders = process.new_subject()
  let entered = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config(),
      init: fn(info) {
        process.send(senders, info.self)
        #(Nil, [])
      },
      update: fn(model, input) {
        case input {
          socket.Info(Nil) -> {
            let release = process.new_subject()
            process.send(entered, #(process.self(), release))
            process.receive_forever(release)
            socket.Next(model, [])
          }
          socket.Join(..)
          | socket.Message(..)
          | socket.Binary(..)
          | socket.Closed(..) -> app_test_helper.accepting_update(model, input)
        }
      },
    )
  let _ = helper.connect(sockets, "closing")
  let assert Ok(sender) = process.receive(senders, 1000)
  socket.notify(sender, Nil) |> should.equal(Ok(Nil))
  let assert Ok(#(owner, release)) = process.receive(entered, 1000)
  list.each(list.repeat(Nil, 10_000), fn(_) {
    transport.socket_disconnected(sockets, "closing")
  })
  snapshot.get(sockets) |> should.be_ok
  mailbox_length(owner) |> fn(count) { count <= 3 } |> should.be_true
  let assert Ok(blocked) = socket.queue_snapshot(sender)
  blocked.items |> should.equal(1)
  socket.notify(sender, Nil) |> should.equal(Error(overload.Closed))
  process.send(release, Nil)
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = snapshot.get(sockets)
      snapshot.connected_sockets(current) == 0
    },
    1000,
    5,
  )
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn disconnect_drains_socket_and_router_input_before_closed_test() -> Nil {
  use <- unitest.tag("serial")
  let senders = process.new_subject()
  let entered = process.new_subject()
  let events = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config()
        |> beryl.with_router_queue_limits(limits(2, 4096))
        |> beryl.with_socket_queue_limits(limits(16, 4096)),
      init: fn(info) {
        process.send(senders, info.self)
        #(Nil, [])
      },
      update: fn(model, input) {
        case input {
          socket.Info("block") -> {
            let release = process.new_subject()
            process.send(entered, release)
            process.receive_forever(release)
            socket.Next(model, [])
          }
          socket.Join(topic, _, ref) -> {
            process.send(events, "join:" <> topic)
            socket.Next(model, [socket.AcceptJoin(ref, option.None)])
          }
          socket.Message(_, event, _, option.Some(ref)) -> {
            process.send(events, event)
            socket.Next(model, [socket.ReplyOk(ref, json.null())])
          }
          socket.Closed(topic, reason) -> {
            reason |> should.equal(socket.Normal)
            process.send(events, "closed:" <> topic)
            socket.Next(model, [])
          }
          socket.Message(_, _, _, option.None)
          | socket.Binary(..)
          | socket.Info(..) -> socket.Next(model, [])
        }
      },
    )
  let frames = helper.connect(sockets, "draining")
  let assert Ok(sender) = process.receive(senders, 1000)
  helper.join(sockets, "draining", "room:a", "j", "r")
  let _ = helper.recv(frames)
  process.receive(events, 1000) |> should.equal(Ok("join:room:a"))
  socket.notify(sender, "block") |> should.equal(Ok(Nil))
  let assert Ok(release) = process.receive(entered, 1000)
  helper.push(sockets, "draining", "room:a", "socket_queued", "one")
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = socket.queue_snapshot(sender)
      current.items == 2
    },
    1000,
    5,
  )
  let assert Ok(router) = transport.runtime_pid(sockets)
  with_suspended(router, fn() {
    helper.push(sockets, "draining", "room:a", "router_queued", "two")
    helper.join(sockets, "draining", "room:b", "other", "three")
    list.each(list.repeat(Nil, 10_000), fn(_) {
      transport.socket_disconnected(sockets, "draining")
    })
    let assert Ok(current) = snapshot.queue(sockets)
    current.items |> should.equal(2)
    current.high_items |> fn(count) { count <= 2 } |> should.be_true
    mailbox_length(router) |> fn(count) { count <= 3 } |> should.be_true
  })
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = socket.queue_snapshot(sender)
      current.items == 4
    },
    1000,
    5,
  )
  snapshot.get(sockets) |> should.be_ok
  socket.notify(sender, "late") |> should.equal(Error(overload.Closed))
  process.send(release, Nil)
  list.each(
    [
      "socket_queued",
      "router_queued",
      "join:room:b",
      "closed:room:a",
      "closed:room:b",
    ],
    fn(event) { process.receive(events, 1000) |> should.equal(Ok(event)) },
  )
  list.each(list.repeat(Nil, 3), fn(_) {
    helper.recv(frames) |> string.contains("phx_reply") |> should.be_true
  })
  list.each(list.repeat(Nil, 2), fn(_) {
    helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  })
  test_helper.wait_until(
    fn() {
      case snapshot.get(sockets) {
        Ok(current) -> snapshot.connected_sockets(current) == 0
        Error(_) -> False
      }
    },
    1000,
    5,
  )
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn shutdown_bounds_a_stuck_disconnect_drain_test() -> Nil {
  use <- unitest.tag("serial")
  let senders = process.new_subject()
  let entered = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config(),
      init: fn(info) {
        process.send(senders, info.self)
        #(Nil, [])
      },
      update: fn(model, input) {
        case input {
          socket.Info(Nil) -> {
            let release = process.new_subject()
            process.send(entered, process.self())
            process.receive_forever(release)
            socket.Next(model, [])
          }
          _ -> socket.Next(model, [])
        }
      },
    )
  let _ = helper.connect(sockets, "stuck")
  let assert Ok(sender) = process.receive(senders, 1000)
  socket.notify(sender, Nil) |> should.equal(Ok(Nil))
  let assert Ok(owner) = process.receive(entered, 1000)
  let monitor = process.monitor(owner)
  transport.socket_disconnected(sockets, "stuck")
  snapshot.get(sockets) |> should.be_ok
  socket.notify(sender, Nil) |> should.equal(Error(overload.Closed))
  beryl.stop(sockets) |> should.equal(Error(beryl.StopTimeout))
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> should.equal(Ok(Nil))
  socket.queue_snapshot(sender) |> should.equal(Error(overload.Unavailable))
}

pub fn saturated_router_rejects_admission_and_both_transport_frame_kinds_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config() |> beryl.with_router_queue_limits(limits(1, 4096)),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let connections =
    list.map([transport.Mist, transport.Ewe], fn(kind) {
      let assert Ok(permit) =
        transport.acquire_connection_slot(sockets, "127.0.0.1")
      let #(state, _) =
        server.init_connection(
          sockets:,
          seed: socket.empty_seed(),
          connection_permit: permit,
          base_selector: process.new_selector(),
          config: server.default_config("/socket"),
          force_close: fn() { Ok(Nil) },
          logger_name: "overload.test",
          telemetry: transport.telemetry(sockets, kind),
          codec: option.None,
        )
      state
    })
  let assert Ok(owner) = transport.runtime_pid(sockets)
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = snapshot.queue(sockets)
      current.items == 0
    },
    1000,
    5,
  )
  with_suspended(owner, fn() {
    beryl.broadcast(sockets, "room:a", "held", json.null())
    |> should.equal(Ok(Nil))
    beryl.broadcast(sockets, "room:a", "rejected", json.null())
    |> should.equal(Error(overload.Overloaded(overload.RouterQueue)))
    transport.admit_socket(
      sockets:,
      owner:,
      socket_id: "rejected",
      send: fn(_) { Ok(Nil) },
      send_binary: fn(_) { Ok(Nil) },
      codec: option.None,
      seed: socket.empty_seed(),
      close: fn() { Nil },
    )
    |> should.equal(Error(Nil))
    list.each(connections, fn(state) {
      server.handle_text_frame(
        state,
        "[null,\"r\",\"phoenix\",\"heartbeat\",{}]",
      )
      |> should.equal(server.Stop)
      server.handle_binary_frame(state, <<0, 0, 0, 1, 1, "t":utf8, "e":utf8>>)
      |> should.equal(server.Stop)
    })
    let assert Ok(current) = snapshot.queue(sockets)
    current.items |> should.equal(1)
    current.high_items |> should.equal(1)
    current.rejected |> should.equal(6)
  })
  list.each(connections, server.close_connection)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn group_reports_partial_router_admission_test() -> Nil {
  use <- unitest.tag("serial")
  list.each([0, 1, 3], fn(admitted_count) {
    use <- test_helper.with_isolated_caller(5000)
    group_retries_original_remainder(admitted_count)
  })
}

fn group_retries_original_remainder(admitted_count: Int) -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config()
        |> beryl.with_router_queue_limits(limits(3, 4096))
        |> beryl.with_effect_limits(limits(8, 4096)),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let assert Ok(groups) = group.start()
  let assert Ok(Nil) = group.create(groups, "rooms")
  group.broadcast(groups, sockets, "rooms", "event", json.null())
  |> should.equal(Ok(Nil))
  let topics = ["room:a", "room:b", "room:c", "room:d"]
  let frames = helper.connect(sockets, "group-retry")
  list.each(topics, fn(topic) {
    group.add(groups, "rooms", topic) |> should.equal(Ok(Nil))
    helper.join(sockets, "group-retry", topic, topic, topic)
    helper.recv(frames)
    |> string.contains("\"status\":\"ok\"")
    |> should.be_true
  })
  let assert Ok(original_topics) = group.topics(groups, "rooms")
  let original_order = set.to_list(original_topics)
  let assert Ok(owner) = transport.runtime_pid(sockets)
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = snapshot.queue(sockets)
      current.items == 0
    },
    1000,
    5,
  )
  let remainder =
    with_suspended(owner, fn() {
      list.each(list.repeat(Nil, 3 - admitted_count), fn(_) {
        beryl.broadcast(sockets, "unjoined", "filler", json.null())
        |> should.equal(Ok(Nil))
      })
      let assert Error(group.BroadcastRejected(
        admitted_topics: admitted,
        rejected_topic: rejected,
        remaining_topics: remaining,
        reason: overload.Overloaded(overload.RouterQueue),
      )) = group.broadcast(groups, sockets, "rooms", "event", json.null())
      admitted |> should.equal(admitted_count)
      let remainder = [rejected, ..remaining]
      remainder |> should.equal(list.drop(original_order, admitted_count))
      let assert Ok(current) = snapshot.queue(sockets)
      current.items |> should.equal(3)
      remainder
    })
  // Retry the captured traversal even after the group no longer exists.
  group.delete(groups, "rooms") |> should.equal(Ok(Nil))
  list.each(remainder, fn(topic) {
    test_helper.wait_until(
      fn() {
        let assert Ok(current) = snapshot.queue(sockets)
        current.items == 0
      },
      1000,
      5,
    )
    beryl.broadcast(sockets, topic, "event", json.null())
    |> should.equal(Ok(Nil))
  })
  let received = list.map(topics, fn(_) { helper.recv(frames) })
  list.each(topics, fn(topic) {
    received
    |> list.filter(fn(frame) {
      frame == "[null,null,\"" <> topic <> "\",\"event\",null]"
    })
    |> list.length
    |> should.equal(1)
  })
  app_test_helper.recv_none(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

fn limits(items: Int, bytes: Int) -> overload.Limits {
  let assert Ok(limits) = overload.limits(items:, bytes:)
  limits
}

fn config() -> beryl.Config {
  beryl.config(wire.phoenix_codec())
  |> beryl.with_effect_limits(limits(2, 4096))
}

pub fn oversized_init_is_not_registered_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config(),
      init: fn(_) {
        #(Nil, list.repeat(socket.Push("room:a", "rejected", json.null()), 3))
      },
      update: app_test_helper.accepting_update,
    )
  let assert Ok(owner) = transport.runtime_pid(sockets)
  transport.admit_socket(
    sockets:,
    owner:,
    socket_id: "init",
    send: fn(_) { Ok(Nil) },
    send_binary: fn(_) { Ok(Nil) },
    codec: option.None,
    seed: socket.empty_seed(),
    close: fn() { Nil },
  )
  |> should.equal(Error(Nil))
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn downstream_init_rejection_aborts_later_broadcast_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let started = process.new_subject()
  let released = process.new_subject()
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config()
        |> beryl.with_max_connections_per_ip(1)
        |> beryl.with_effect_limits(limits(2, 32_768))
        |> beryl.with_router_queue_limits(limits(64, 4096)),
      init: fn(info) {
        case info.socket_id {
          "init-rejected" -> {
            process.send(started, process.self())
            #(Nil, [
              socket.Broadcast(
                "room:a",
                "oversized",
                json.string(string.repeat("x", 8192)),
              ),
              socket.Broadcast("room:a", "unexpected", json.null()),
            ])
          }
          _ -> #(Nil, [])
        }
      },
      update: app_test_helper.accepting_update,
    )
  let peer = app_test_helper.connect(sockets, "healthy")
  app_test_helper.join_ok(sockets, peer, "healthy", "room:a", "healthy", "join")
  let assert Ok(owner) = transport.runtime_pid(sockets)
  let assert Ok(permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.88")
  transport.bind_connection_slot(permit) |> should.equal(Ok(Nil))
  transport.admit_socket(
    sockets:,
    owner:,
    socket_id: "init-rejected",
    send: fn(_) { Ok(Nil) },
    send_binary: fn(_) { Ok(Nil) },
    codec: option.None,
    seed: socket.empty_seed(),
    close: fn() {
      transport.release_connection_slot(permit)
      process.send(released, Nil)
    },
  )
  |> should.equal(Error(Nil))
  let assert Ok(initializer) = process.receive(started, 1000)
  test_helper.wait_until(fn() { !process.is_alive(initializer) }, 1000, 5)
  app_test_helper.route(
    sockets,
    "healthy",
    "[null,\"after-init\",\"phoenix\",\"heartbeat\",{}]",
  )
  app_test_helper.recv(peer)
  |> should.equal(
    "[null,\"after-init\",\"phoenix\",\"phx_reply\",{\"status\":\"ok\",\"response\":{}}]",
  )
  app_test_helper.recv_none(peer)
  let assert Ok(current) = snapshot.get(sockets)
  snapshot.connected_sockets(current) |> should.equal(1)
  process.receive(released, 1000) |> should.equal(Ok(Nil))
  let assert Ok(replacement_permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.88")
  transport.bind_connection_slot(replacement_permit) |> should.equal(Ok(Nil))
  transport.acquire_connection_slot(sockets, "192.0.2.88") |> should.be_error
  transport.release_connection_slot(replacement_permit)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn oversized_raw_join_applies_no_prefix_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config(),
      init: app_test_helper.accepting_init,
      update: fn(model, input) {
        case input {
          socket.Join(topic, _, ref) ->
            socket.Next(model, [
              socket.AcceptJoin(ref, option.None),
              socket.Push(topic, "rejected", json.null()),
              socket.Push(topic, "rejected", json.null()),
            ])
          _ -> socket.Next(model, [])
        }
      },
    )
  let frames = helper.connect(sockets, "s1")
  helper.join(sockets, "s1", "room:a", "j", "r")
  helper.recv(frames)
  |> string.contains("\"status\":\"error\"")
  |> should.be_true
  app_test_helper.recv_none(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn oversized_raw_update_applies_no_prefix_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config(),
      init: app_test_helper.accepting_init,
      update: fn(model, input) {
        case input {
          socket.Message(topic, _, _, _) ->
            socket.Next(
              model,
              list.repeat(socket.Push(topic, "rejected", json.null()), 3),
            )
          _ -> app_test_helper.accepting_update(model, input)
        }
      },
    )
  let frames = helper.connect(sockets, "s1")
  helper.join(sockets, "s1", "room:a", "j", "r")
  let _ = helper.recv(frames)
  helper.push(sockets, "s1", "room:a", "oversized", "m")
  helper.recv(frames) |> string.contains("phx_error") |> should.be_true
  app_test_helper.recv_none(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn oversized_worker_join_applies_no_prefix_test() -> Nil {
  let sockets =
    helper.start(config(), [
      channel.handler("room:*", fn(_) {
        channel.accept(Nil)
        |> channel.with_actions(list.repeat(
          channel.push("rejected", json.null()),
          3,
        ))
      }),
    ])
  let frames = helper.connect(sockets, "s1")
  helper.join(sockets, "s1", "room:a", "j", "r")
  helper.recv(frames)
  |> string.contains("\"status\":\"error\"")
  |> should.be_true
  app_test_helper.recv_none(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn worker_join_reuses_its_reserved_report_capacity_test() -> Nil {
  let sockets =
    helper.start(config() |> beryl.with_socket_queue_limits(limits(2, 4096)), [
      channel.handler("room:*", fn(_) {
        channel.accept(Nil)
        |> channel.with_actions([channel.push("ready", json.null())])
      }),
    ])
  let frames = helper.connect(sockets, "s1")
  helper.join(sockets, "s1", "room:a", "j", "r")
  helper.recv(frames) |> string.contains("\"status\":\"ok\"") |> should.be_true
  helper.recv(frames) |> string.contains("\"ready\"") |> should.be_true
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn oversized_worker_result_closes_without_applying_prefix_test() -> Nil {
  let sockets =
    helper.start(config(), [
      channel.handler("room:*", fn(_) {
        channel.accept(Nil)
        |> channel.on_message(fn(_, _) {
          channel.next(Nil, [
            channel.push("rejected", json.null()),
            channel.push("too_large", json.string(string.repeat("x", 8192))),
          ])
        })
      }),
    ])
  let frames = helper.connect(sockets, "s1")
  helper.join(sockets, "s1", "room:a", "j", "r")
  let _ = helper.recv(frames)
  helper.push(sockets, "s1", "room:a", "oversized", "m")
  helper.recv(frames) |> string.contains("phx_error") |> should.be_true
  app_test_helper.recv_none(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn oversized_termination_applies_no_prefix_test() -> Nil {
  let sockets =
    helper.start(config(), [
      channel.handler("room:*", fn(_) {
        channel.accept(Nil)
        |> channel.on_terminate(fn(_, _) {
          list.repeat(channel.broadcast("rejected", json.null()), 3)
        })
      }),
    ])
  let frames = helper.connect(sockets, "s1")
  helper.join(sockets, "s1", "room:a", "j", "r")
  let _ = helper.recv(frames)
  helper.leave(sockets, "s1", "room:a", "j", "leave")
  helper.recv(frames) |> string.contains("\"leave\"") |> should.be_true
  helper.recv(frames) |> string.contains("phx_close") |> should.be_true
  app_test_helper.recv_none(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

type Signal {
  Block
  Ping
}

pub fn saturated_worker_rejects_notify_while_sibling_progresses_test() -> Nil {
  let senders = process.new_subject()
  let entered = process.new_subject()
  let finished = process.new_subject()
  let sockets =
    helper.start(config() |> beryl.with_worker_queue_limits(limits(2, 4096)), [
      channel.handler("room:*", fn(context) {
        process.send(senders, context.self)
        channel.accept(Nil)
        |> channel.on_info(fn(_, signal) {
          case signal {
            Block -> {
              let release = process.new_subject()
              process.send(entered, release)
              process.receive_forever(release)
            }
            Ping -> Nil
          }
          process.send(finished, context.topic)
          channel.stay(Nil)
        })
      }),
    ])
  let frames = helper.connect(sockets, "s1")
  helper.join(sockets, "s1", "room:hot", "j1", "r1")
  let _ = helper.recv(frames)
  let assert Ok(hot) = process.receive(senders, 1000)
  channel.notify(hot, Block) |> should.equal(Ok(Nil))
  let assert Ok(release) = process.receive(entered, 1000)
  channel.notify(hot, Ping) |> should.equal(Ok(Nil))
  list.repeat(Nil, 20)
  |> list.each(fn(_) {
    channel.notify(hot, Ping)
    |> should.equal(Error(overload.Overloaded(overload.WorkerQueue)))
  })
  let assert Ok(full) = channel.queue_snapshot(hot)
  full.items |> should.equal(2)
  full.max_items |> should.equal(2)
  full.high_items |> should.equal(2)
  full.rejected |> should.equal(20)
  full.boundary |> should.equal(overload.WorkerQueue)
  test_helper.wait_until(
    fn() {
      let assert Ok(snapshot) = channel.queue_snapshot(hot)
      snapshot.oldest_age_milliseconds > 0
    },
    1000,
    1,
  )
  helper.join(sockets, "s1", "room:healthy", "j2", "r2")
  let _ = helper.recv(frames)
  let assert Ok(healthy) = process.receive(senders, 1000)
  channel.notify(healthy, Ping) |> should.equal(Ok(Nil))
  process.receive(finished, 1000) |> should.equal(Ok("room:healthy"))
  process.send(release, Nil)
  process.receive(finished, 1000) |> should.equal(Ok("room:hot"))
  process.receive(finished, 1000) |> should.equal(Ok("room:hot"))
  test_helper.wait_until(
    fn() {
      let assert Ok(snapshot) = channel.queue_snapshot(hot)
      snapshot.items == 0
    },
    1000,
    1,
  )
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  channel.queue_snapshot(hot) |> should.equal(Error(overload.Unavailable))
  channel.notify(hot, Ping) |> should.equal(Error(overload.Unavailable))
}
