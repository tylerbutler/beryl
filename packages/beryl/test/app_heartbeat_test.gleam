//// Heartbeat eviction for app-side dispatch: a socket that stops sending
//// heartbeats is evicted after the configured timeout — every joined topic
//// receives `Closed(HeartbeatTimeout)`, a terminal frame is sent, and the
//// transport connection is force-closed via its registered closer. Sockets
//// that keep heartbeating survive while stale peers are evicted.

import app_test_helper
import beryl
import beryl/channel
import beryl/internal
import beryl/snapshot
import beryl/socket.{Closed, Join}
import beryl/transport
import beryl/wire
import channel_dispatch_helper
import gleam/erlang/process
import gleam/list
import gleam/string
import gleeunit/should
import test_helper
import unitest

@external(erlang, "beryl_supervisor_test_ffi", "active_child_count")
fn active_child_count(supervisor: process.Pid) -> Int

@external(erlang, "beryl_supervisor_test_ffi", "only_active_child")
fn only_active_child(supervisor: process.Pid) -> Result(process.Pid, Nil)

fn start_system(events: process.Subject(socket.Input(Nil))) -> beryl.Sockets {
  app_test_helper.start_observed(
    beryl.config(wire.phoenix_codec())
      |> beryl.with_heartbeat(timeout_milliseconds: 40),
    events,
  )
}

fn start_message_limited_system(
  events: process.Subject(socket.Input(Nil)),
) -> beryl.Sockets {
  app_test_helper.start_observed(
    beryl.config(wire.phoenix_codec())
      |> beryl.with_heartbeat(timeout_milliseconds: 40)
      |> beryl.with_message_rate(per_second: 1, burst: 1),
    events,
  )
}

fn connect_with_closer(
  channels: beryl.Sockets,
  socket_id: String,
  closed: process.Subject(Nil),
) -> process.Subject(String) {
  app_test_helper.connect_with_close(channels, socket_id, fn() {
    process.send(closed, Nil)
  })
}

fn socket_factory(channels: beryl.Sockets) -> process.Pid {
  let assert Ok(factory) = beryl.app_socket_factory_pid(channels)
  factory
}

fn socket_actor(factory: process.Pid) -> process.Pid {
  let assert Ok(socket_actor) = only_active_child(factory)
  socket_actor
}

fn connected_socket_count(channels: beryl.Sockets) -> Int {
  let assert Ok(current) = snapshot.get(channels)
  snapshot.connected_sockets(current)
}

fn wait_for_socket_down(monitor: process.Monitor) -> Nil {
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
  let assert Ok(process.ProcessDown(..)) =
    process.selector_receive(selector, 2000)
  Nil
}

fn assert_socket_removed(channels: beryl.Sockets, factory: process.Pid) -> Nil {
  test_helper.wait_until(
    fn() {
      active_child_count(factory) == 0 && connected_socket_count(channels) == 0
    },
    2000,
    10,
  )
  active_child_count(factory) |> should.equal(0)
  connected_socket_count(channels) |> should.equal(0)
}

pub fn heartbeat_timeout_evicts_stale_socket_and_runs_closer_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let events = process.new_subject()
  let channels = start_system(events)
  let closed = process.new_subject()
  let frames = connect_with_closer(channels, "s1", closed)
  let factory = socket_factory(channels)
  let actor_monitor = process.monitor(socket_actor(factory))
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _reply = app_test_helper.recv(frames)
  let assert Ok(Join(_, _, _)) = process.receive(events, 500)

  // No heartbeats arrive: the periodic check evicts the socket. Every joined
  // topic is closed with HeartbeatTimeout and a terminal frame is sent.
  let assert Ok(Closed("room:a", socket.HeartbeatTimeout)) =
    process.receive(events, 2000)
  let close_frame = app_test_helper.recv(frames)
  close_frame |> string.contains("phx_close") |> should.be_true

  // The transport connection is force-closed through its registered closer.
  process.receive(closed, 1000) |> should.equal(Ok(Nil))
  wait_for_socket_down(actor_monitor)
  assert_socket_removed(channels, factory)

  // A transport can report the forced close more than once after eviction.
  transport.socket_disconnected(channels, "s1")
  transport.socket_disconnected(channels, "s1")
  process.receive(closed, 100) |> should.be_error
  assert_socket_removed(channels, factory)
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

pub fn channel_heartbeat_timeout_stops_socket_actor_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let terminated = process.new_subject()
  let handler =
    channel.handler("room:*", fn(_context) {
      channel.accept(Nil)
      |> channel.on_terminate(fn(_state, reason) {
        process.send(terminated, reason)
        []
      })
    })
  let channels =
    channel_dispatch_helper.start(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_heartbeat(timeout_milliseconds: 40),
      handlers: [handler],
    )
  let closed = process.new_subject()
  let frames = connect_with_closer(channels, "channel-s1", closed)
  let factory = socket_factory(channels)
  let actor_monitor = process.monitor(socket_actor(factory))

  channel_dispatch_helper.join(channels, "channel-s1", "room:a", "jr-1", "r-1")
  let _reply = channel_dispatch_helper.recv(frames)

  let assert Ok(socket.HeartbeatTimeout) = process.receive(terminated, 2000)
  let close_frame = channel_dispatch_helper.recv(frames)
  close_frame |> string.contains("phx_close") |> should.be_true
  process.receive(closed, 1000) |> should.equal(Ok(Nil))
  wait_for_socket_down(actor_monitor)
  assert_socket_removed(channels, factory)

  transport.socket_disconnected(channels, "channel-s1")
  transport.socket_disconnected(channels, "channel-s1")
  process.receive(closed, 100) |> should.be_error
  assert_socket_removed(channels, factory)
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

pub fn evicted_socket_is_removed_and_ignores_further_input_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let events = process.new_subject()
  let channels = start_system(events)
  let closed = process.new_subject()
  let frames = connect_with_closer(channels, "s1", closed)
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _reply = app_test_helper.recv(frames)
  let assert Ok(Join(_, _, _)) = process.receive(events, 500)
  let assert Ok(Closed("room:a", socket.HeartbeatTimeout)) =
    process.receive(events, 2000)
  let _close_frame = app_test_helper.recv(frames)

  // The socket is gone: a later join is ignored and no frame is produced.
  app_test_helper.join(channels, "s1", "room:b", "jr-2", "r-2")
  app_test_helper.recv_none(frames)
  process.receive(events, 100) |> should.be_error
  process.receive(closed, 1000) |> should.equal(Ok(Nil))
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

pub fn active_socket_survives_while_stale_peer_is_evicted_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let events = process.new_subject()
  let channels = start_system(events)
  let stale_closed = process.new_subject()
  let active_closed = process.new_subject()

  let stale = connect_with_closer(channels, "stale", stale_closed)
  app_test_helper.join(channels, "stale", "room:a", "jr-1", "r-1")
  let _stale_reply = app_test_helper.recv(stale)
  let assert Ok(Join(_, _, _)) = process.receive(events, 500)

  let active = connect_with_closer(channels, "active", active_closed)
  app_test_helper.join(channels, "active", "room:a", "jr-2", "r-2")
  let _active_reply = app_test_helper.recv(active)
  let assert Ok(Join(_, _, _)) = process.receive(events, 500)

  // Keep the active socket alive across several timeout windows by sending
  // heartbeats faster than the 40ms timeout; the stale socket sends none.
  send_heartbeats(channels, active, "active", 8)

  // The stale peer was evicted (closer ran); the active one was not.
  process.receive(stale_closed, 2000) |> should.equal(Ok(Nil))
  let assert Ok(Closed("room:a", socket.HeartbeatTimeout)) =
    process.receive(events, 1000)
  app_test_helper.recv(stale)
  |> should.equal("[\"jr-1\",\"jr-1\",\"room:a\",\"phx_close\",{}]")
  process.receive(active_closed, 0) |> should.be_error
  process.is_alive(app_test_helper.runtime_pid(channels)) |> should.be_true

  // The active socket still serves: it can join another topic.
  app_test_helper.join(channels, "active", "room:b", "jr-3", "r-3")
  app_test_helper.recv(active)
  |> string.contains("\"status\":\"ok\"")
  |> should.be_true
  let assert Ok(Join("room:b", _, _)) = process.receive(events, 500)

  beryl.stop(channels) |> should.equal(Ok(Nil))
  let assert Ok(Closed(first_topic, socket.Shutdown)) =
    process.receive(events, 1000)
  let assert Ok(Closed(second_topic, socket.Shutdown)) =
    process.receive(events, 1000)
  [first_topic, second_topic]
  |> list.sort(string.compare)
  |> should.equal(["room:a", "room:b"])
  let first_close = app_test_helper.recv(active)
  let second_close = app_test_helper.recv(active)
  [first_close, second_close]
  |> list.sort(string.compare)
  |> should.equal([
    "[\"jr-2\",\"jr-2\",\"room:a\",\"phx_close\",{}]",
    "[\"jr-3\",\"jr-3\",\"room:b\",\"phx_close\",{}]",
  ])
  process.receive(active_closed, 1000) |> should.equal(Ok(Nil))
  process.receive(events, 0) |> should.be_error
  app_test_helper.recv_none(active)
}

pub fn message_rate_limited_heartbeats_lead_to_eviction_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let events = process.new_subject()
  let channels = start_message_limited_system(events)
  let closed = process.new_subject()
  let frames = connect_with_closer(channels, "flooding", closed)

  // Spend the only burst token on a heartbeat, then keep sending heartbeats
  // faster than the bucket can refill. The shed heartbeats must not refresh
  // last_heartbeat, so the normal timeout path closes the connection.
  app_test_helper.route(
    channels,
    "flooding",
    "[null,\"hb\",\"phoenix\",\"heartbeat\",{}]",
  )
  let _heartbeat_reply = app_test_helper.recv(frames)
  flood_heartbeats(channels, "flooding", 20)

  process.receive(closed, 1000) |> should.equal(Ok(Nil))
  beryl.stop(channels) |> should.equal(Ok(Nil))
}

fn flood_heartbeats(
  channels: beryl.Sockets,
  socket_id: String,
  remaining: Int,
) -> Nil {
  case remaining <= 0 {
    True -> Nil
    False -> {
      app_test_helper.route(
        channels,
        socket_id,
        "[null,\"hb\",\"phoenix\",\"heartbeat\",{}]",
      )
      process.sleep(5)
      flood_heartbeats(channels, socket_id, remaining - 1)
    }
  }
}

pub fn failed_heartbeat_fixture_stops_its_linked_app_test() -> Nil {
  let runtime_started = process.new_subject()
  internal.rescue(fn() {
    use <- test_helper.with_isolated_caller(5000)
    let events = process.new_subject()
    let channels = start_system(events)
    process.send(runtime_started, app_test_helper.runtime_pid(channels))
    panic as "intentional fixture assertion failure"
  })
  |> should.be_error
  let assert Ok(runtime) = process.receive(runtime_started, 1000)
  test_helper.wait_until(fn() { !process.is_alive(runtime) }, 2000, 5)
}

fn send_heartbeats(
  channels: beryl.Sockets,
  frames: process.Subject(String),
  socket_id: String,
  remaining: Int,
) -> Nil {
  case remaining <= 0 {
    True -> Nil
    False -> {
      app_test_helper.route(
        channels,
        socket_id,
        "[null,\"hb\",\"phoenix\",\"heartbeat\",{}]",
      )
      let _heartbeat_reply = app_test_helper.recv(frames)
      process.sleep(15)
      send_heartbeats(channels, frames, socket_id, remaining - 1)
    }
  }
}
