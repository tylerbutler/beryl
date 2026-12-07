import beryl/group
import beryl/snapshot
import beryl/transport
import example_helper/session_presence
import gleam/erlang/atom
import gleam/erlang/process
import gleam/json
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/set
import gleam/string
import gleeunit/should
import showcase
import showcase_harness
import unitest

@external(erlang, "showcase_harness_test_ffi", "without_error_logs")
fn without_error_logs(action: fn() -> Nil) -> Bool

@external(erlang, "showcase_harness_test_ffi", "socket_actor")
fn socket_actor(router: process.Pid, socket_id: String) -> process.Pid

pub fn public_rooms_are_ready_on_start_and_restart_test() -> Nil {
  let ready = process.new_subject()
  let #(groups, specification) = showcase.public_rooms()
  let assert Ok(root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(
      supervision.map_data(specification, fn(subject) {
        let assert Ok(pid) = process.subject_owner(subject)
        process.send(ready, pid)
      }),
    )
    |> static_supervisor.start
  let expected = Ok(set.from_list(["room:general", "room:random", "room:help"]))
  let assert Ok(first) = process.receive(ready, 1000)
  group.topics(groups, "public") |> should.equal(expected)
  process.kill(first)
  let assert Ok(second) = process.receive(ready, 1000)
  second |> should.not_equal(first)
  group.topics(groups, "public") |> should.equal(expected)
  let monitor = process.monitor(root.pid)
  process.unlink(root.pid)
  process.send_abnormal_exit(root.pid, atom.create("shutdown"))
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> should.equal(Ok(Nil))
}

pub fn retrack_at_capacity_publishes_updated_roster_test() -> Nil {
  let system = showcase_harness.start("cursor-retrack")
  let observer = showcase_harness.connect(system, "observer")
  showcase_harness.join(
    system,
    "observer",
    "cursor:main",
    "1",
    "{\"username\":\"original\"}",
  )
  let _reply = showcase_harness.expect(observer, ["phx_reply", "\"ok\""])
  let _roster = showcase_harness.expect(observer, ["presence_list", "original"])

  session_presence.track_if_below(
    system.presence,
    "cursor:main",
    "observer",
    json.object([#("username", json.string("updated"))]),
    1,
  )
  |> should.equal(Ok(Nil))
  session_presence.track_if_below(
    system.presence,
    "cursor:main",
    "new-session",
    json.object([]),
    1,
  )
  |> should.equal(Error(session_presence.AtCapacity))
  session_presence.publish(system.presence, "cursor:main")
  let roster = showcase_harness.expect(observer, ["presence_list", "updated"])
  string.contains(roster, "original") |> should.be_false
  string.contains(roster, "new-session") |> should.be_false

  session_presence.untrack(system.presence, "cursor:main", "observer")
  showcase_harness.expect(observer, ["presence_list", "{}"])
  showcase_harness.stop(system)
}

pub fn socket_crash_removes_cursor_presence_and_publishes_roster_test() -> Nil {
  use <- unitest.tag("serial")
  let system = showcase_harness.start("cursor-crash")
  let observer = showcase_harness.connect(system, "observer")
  showcase_harness.join(
    system,
    "observer",
    "cursor:main",
    "1",
    "{\"username\":\"observer\"}",
  )
  let _reply = showcase_harness.expect(observer, ["phx_reply", "\"ok\""])
  let _roster = showcase_harness.expect(observer, ["presence_list", "observer"])

  let departed = showcase_harness.connect(system, "departed")
  showcase_harness.join(
    system,
    "departed",
    "cursor:main",
    "1",
    "{\"username\":\"ada\"}",
  )
  let _reply = showcase_harness.expect(departed, ["phx_reply", "\"ok\""])
  let _roster = showcase_harness.expect(departed, ["presence_list", "departed"])
  let _observer_roster =
    showcase_harness.expect(observer, ["presence_list", "departed"])
  session_presence.count(system.presence, "cursor:main") |> should.equal(2)

  let assert Ok(router) = transport.runtime_pid(system.sockets)
  let actor = socket_actor(router, "departed")
  let monitor = process.monitor(actor)
  process.kill(actor)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> should.equal(Ok(Nil))

  wait_until(
    fn() {
      snapshot.get(system.sockets)
      |> result.map(snapshot.connected_sockets)
      == Ok(1)
      && session_presence.count(system.presence, "cursor:main") == 1
    },
    1000,
  )
  let roster = showcase_harness.expect(observer, ["presence_list", "observer"])
  string.contains(roster, "departed") |> should.be_false
  showcase_harness.stop(system)
}

fn wait_until(check: fn() -> Bool, timeout_ms: Int) -> Nil {
  case check() {
    True -> Nil
    False ->
      case timeout_ms <= 0 {
        True -> should.be_true(False)
        False -> {
          process.sleep(10)
          wait_until(check, timeout_ms - 10)
        }
      }
  }
}

pub fn stop_closes_joined_channels_before_presence_publisher_test() -> Nil {
  use <- unitest.tag("serial")
  let system = showcase_harness.start("presence-lifecycle")
  let frames = showcase_harness.connect(system, "s1")
  showcase_harness.join(
    system,
    "s1",
    "cursor:main",
    "1",
    "{\"username\":\"ada\"}",
  )
  let _join_reply = showcase_harness.receive(frames)
  let _roster = showcase_harness.receive(frames)
  showcase_harness.presence_is_running(system) |> should.be_true

  without_error_logs(fn() { showcase_harness.stop(system) })
  |> should.be_true
  showcase_harness.presence_is_running(system) |> should.be_false
  showcase_harness.presence_is_running(system) |> should.be_false
}
