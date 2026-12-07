//// Example-local, ETS-backed session snapshots.
////
//// A small tracker process serializes mutations and monitors each session's
//// owner. Counts read ETS directly. Roster publication uses normal beryl
//// broadcasts and can be deferred until a join has committed.
////
//// Counts and snapshots scan keys across all topics. Snapshots filter and
//// project inside ETS, so only the requested topic's payloads are copied.

import beryl
import beryl/overload
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Selector, type Subject}
import gleam/io
import gleam/json
import gleam/option.{type Option, None, Some}

const start_timeout_ms = 5000

const call_timeout_ms = 1000

pub opaque type Tracker {
  Tracker(pid: Pid, subject: Subject(Command), table: Store)
}

pub type TrackError {
  AtCapacity
  OwnerExited
}

pub type StartError {
  StartTimedOut
  StartExited(reason: process.ExitReason)
}

pub type StopError {
  StopTimedOut
  StopExited(reason: process.ExitReason)
}

type Store

type Command {
  Configure(sockets: beryl.Sockets, reply: Subject(Nil))
  Track(
    owner: Pid,
    topic: String,
    session_id: String,
    meta: json.Json,
    reply: Subject(Nil),
  )
  TrackIfBelow(
    owner: Pid,
    topic: String,
    session_id: String,
    meta: json.Json,
    maximum: Int,
    reply: Subject(Result(Nil, TrackError)),
  )
  Untrack(topic: String, session_id: String, reply: Subject(Nil))
  Publish(topic: String)
  Stop
}

type StartEvent {
  Ready(Tracker)
  Exited(process.ExitReason)
}

type Event {
  Message(Command)
  OwnerDown
  SessionOwnerDown(monitor: Monitor)
}

type State {
  State(
    sockets: Option(beryl.Sockets),
    owners: Dict(#(String, String), Monitor),
    sessions: Dict(Monitor, #(String, String)),
  )
}

@external(erlang, "example_session_presence_ffi", "new_store")
fn new_store() -> Store

@external(erlang, "example_session_presence_ffi", "track")
fn store_track(
  table: Store,
  topic: String,
  session_id: String,
  meta: json.Json,
) -> Nil

@external(erlang, "example_session_presence_ffi", "untrack")
fn store_untrack(table: Store, topic: String, session_id: String) -> Nil

@external(erlang, "example_session_presence_ffi", "count")
fn store_count(table: Store, topic: String) -> Int

@external(erlang, "example_session_presence_ffi", "snapshot")
fn store_snapshot(table: Store, topic: String) -> List(#(String, json.Json))

@external(erlang, "example_session_presence_ffi", "exists")
fn store_exists(table: Store) -> Bool

/// Start a snapshot publisher whose lifetime belongs to the calling process.
///
/// Return an error if the publisher exits or does not become ready within
/// five seconds. On timeout, terminate it and wait for its ETS store to be
/// released before returning.
pub fn start() -> Result(Tracker, StartError) {
  start_with_initialiser(start_timeout_ms, fn(_) { Nil })
}

/// Start with a pre-readiness callback and a time-limited wait for lifecycle tests.
@internal
pub fn start_with_initialiser(
  timeout_ms: Int,
  initialise: fn(Tracker) -> Nil,
) -> Result(Tracker, StartError) {
  let ready = process.new_subject()
  let owner = process.self()
  let pid =
    process.spawn_unlinked(fn() {
      let table = new_store()
      let subject = process.new_subject()
      let owner_monitor = process.monitor(owner)
      let selector =
        process.new_selector()
        |> process.select_map(subject, Message)
        |> process.select_monitors(fn(down) { SessionOwnerDown(down.monitor) })
        // Specific monitor handlers take priority over the generic DOWN handler.
        |> process.select_specific_monitor(owner_monitor, fn(_) { OwnerDown })
      let tracker = Tracker(process.self(), subject, table)
      initialise(tracker)
      process.send(ready, tracker)
      loop(
        selector,
        table,
        State(sockets: None, owners: dict.new(), sessions: dict.new()),
      )
    })
  let monitor = process.monitor(pid)
  let selector =
    process.new_selector()
    |> process.select_map(ready, Ready)
    |> process.select_specific_monitor(monitor, fn(down) { Exited(down.reason) })
  case process.selector_receive(selector, timeout_ms) {
    Ok(Ready(tracker)) -> {
      process.demonitor_process(monitor)
      Ok(tracker)
    }
    Ok(Exited(reason)) -> Error(StartExited(reason))
    Error(Nil) -> {
      process.kill(pid)
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(_) { Nil })
      |> process.selector_receive_forever
      // A readiness message can race with the timeout; remove only that reply.
      case process.receive(ready, 0) {
        Ok(_) | Error(Nil) -> Error(StartTimedOut)
      }
    }
  }
}

pub fn configure(tracker: Tracker, sockets: beryl.Sockets) -> Nil {
  process.call(tracker.subject, call_timeout_ms, fn(reply) {
    Configure(sockets, reply)
  })
}

/// Stop the snapshot publisher and wait for it to terminate.
///
/// The publisher also monitors the process that called [`start`](#start), so
/// it cannot outlive an owner that exits without an explicit stop.
///
/// On success, the publisher has terminated and its ETS store is released.
/// Do not use the tracker after requesting a stop, including after a timeout:
/// the request remains queued and the publisher can terminate later.
///
/// Return the exit reason if the publisher is unavailable or exits abnormally.
pub fn stop(tracker: Tracker) -> Result(Nil, StopError) {
  stop_with_timeout(tracker, call_timeout_ms)
}

/// Request shutdown with a time-limited wait for lifecycle tests.
@internal
pub fn stop_with_timeout(
  tracker: Tracker,
  timeout_ms: Int,
) -> Result(Nil, StopError) {
  let monitor = process.monitor(tracker.pid)
  process.send(tracker.subject, Stop)
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down.reason })
  case process.selector_receive(selector, timeout_ms) {
    Ok(process.Normal) -> Ok(Nil)
    Ok(process.Killed) -> Error(StopExited(process.Killed))
    Ok(process.Abnormal(_) as reason) -> Error(StopExited(reason))
    Error(Nil) -> {
      process.demonitor_process(monitor)
      Error(StopTimedOut)
    }
  }
}

/// Whether the snapshot publisher is still running.
pub fn is_running(tracker: Tracker) -> Bool {
  process.is_alive(tracker.pid)
}

@internal
pub fn process_id(tracker: Tracker) -> Pid {
  tracker.pid
}

@internal
pub fn store_is_alive(tracker: Tracker) -> Bool {
  store_exists(tracker.table)
}

/// Track a session owned by the calling process and publish its roster.
///
/// The tracker removes the session automatically if its owner exits.
pub fn track(
  tracker: Tracker,
  topic: String,
  session_id: String,
  meta: json.Json,
) -> Nil {
  track_without_publish(tracker, topic, session_id, meta)
  publish(tracker, topic)
}

/// Track a session owned by the calling process without publishing a roster.
///
/// Use [`publish`](#publish) from a later socket turn, after the join has
/// committed, so concurrent joins cannot deliver captured snapshots out of
/// order.
pub fn track_without_publish(
  tracker: Tracker,
  topic: String,
  session_id: String,
  meta: json.Json,
) -> Nil {
  let owner = process.self()
  process.call(tracker.subject, call_timeout_ms, fn(reply) {
    Track(owner, topic, session_id, meta, reply)
  })
}

/// Atomically track a session when the topic is below `maximum`.
///
/// An existing session can be updated or assigned to a new owner even when
/// the topic is at or above `maximum`.
///
/// The tracker actor serializes the count and insert so concurrent socket
/// joins cannot oversubscribe a room with a size limit. It also monitors the calling
/// process and removes the session if that owner exits.
pub fn track_if_below(
  tracker: Tracker,
  topic: String,
  session_id: String,
  meta: json.Json,
  maximum: Int,
) -> Result(Nil, TrackError) {
  let owner = process.self()
  process.call(tracker.subject, call_timeout_ms, fn(reply) {
    TrackIfBelow(owner, topic, session_id, meta, maximum, reply)
  })
}

/// Publish the topic's current roster through the tracker actor.
///
/// The snapshot is read when the actor handles this request, so cross-socket
/// message ordering can produce duplicate current rosters but never a stale
/// captured roster after a newer one.
pub fn publish(tracker: Tracker, topic: String) -> Nil {
  process.send(tracker.subject, Publish(topic))
}

/// Remove a session and its owner monitor, then publish the current roster.
pub fn untrack(tracker: Tracker, topic: String, session_id: String) -> Nil {
  process.call(tracker.subject, call_timeout_ms, fn(reply) {
    Untrack(topic, session_id, reply)
  })
}

pub fn count(tracker: Tracker, topic: String) -> Int {
  store_count(tracker.table, topic)
}

fn loop(selector: Selector(Event), table: Store, state: State) -> Nil {
  case process.selector_receive_forever(selector) {
    Message(Configure(sockets, reply)) -> {
      process.send(reply, Nil)
      loop(selector, table, State(..state, sockets: Some(sockets)))
    }
    Message(Track(owner, topic, session_id, meta, reply)) -> {
      let monitor = process.monitor(owner)
      let state = track_session(table, state, monitor, topic, session_id, meta)
      process.send(reply, Nil)
      loop(selector, table, state)
    }
    Message(TrackIfBelow(owner, topic, session_id, meta, maximum, reply)) -> {
      case
        dict.has_key(state.owners, #(topic, session_id))
        || store_count(table, topic) < maximum
      {
        False -> {
          process.send(reply, Error(AtCapacity))
          loop(selector, table, state)
        }
        True -> {
          let monitor = process.monitor(owner)
          case process.is_alive(owner) {
            False -> {
              process.demonitor_process(monitor)
              process.send(reply, Error(OwnerExited))
              loop(selector, table, state)
            }
            True -> {
              let state =
                track_session(table, state, monitor, topic, session_id, meta)
              process.send(reply, Ok(Nil))
              loop(selector, table, state)
            }
          }
        }
      }
    }
    Message(Untrack(topic, session_id, reply)) -> {
      let state = forget_owner(state, topic, session_id)
      store_untrack(table, topic, session_id)
      broadcast_snapshot(state.sockets, topic, store_snapshot(table, topic))
      process.send(reply, Nil)
      loop(selector, table, state)
    }
    Message(Publish(topic)) -> {
      broadcast_snapshot(state.sockets, topic, store_snapshot(table, topic))
      loop(selector, table, state)
    }
    Message(Stop) -> Nil
    OwnerDown -> {
      Nil
    }
    SessionOwnerDown(monitor) -> {
      case dict.get(state.sessions, monitor) {
        Ok(#(topic, session_id) as key) -> {
          let state =
            State(..state, sessions: dict.delete(state.sessions, monitor))
          case dict.get(state.owners, key) {
            Ok(current_monitor) if current_monitor == monitor -> {
              store_untrack(table, topic, session_id)
              broadcast_snapshot(
                state.sockets,
                topic,
                store_snapshot(table, topic),
              )
              loop(
                selector,
                table,
                State(..state, owners: dict.delete(state.owners, key)),
              )
            }
            Ok(_) | Error(Nil) -> loop(selector, table, state)
          }
        }
        Error(Nil) -> loop(selector, table, state)
      }
    }
  }
}

fn track_session(
  table: Store,
  state: State,
  monitor: Monitor,
  topic: String,
  session_id: String,
  meta: json.Json,
) -> State {
  let state = forget_owner(state, topic, session_id)
  store_track(table, topic, session_id, meta)
  let owners = dict.insert(state.owners, #(topic, session_id), monitor)
  let sessions = dict.insert(state.sessions, monitor, #(topic, session_id))
  State(..state, owners: owners, sessions: sessions)
}

fn forget_owner(state: State, topic: String, session_id: String) -> State {
  case dict.get(state.owners, #(topic, session_id)) {
    Ok(monitor) -> {
      process.demonitor_process(monitor)
      State(
        ..state,
        owners: dict.delete(state.owners, #(topic, session_id)),
        sessions: dict.delete(state.sessions, monitor),
      )
    }
    Error(Nil) -> state
  }
}

fn broadcast_snapshot(
  sockets: Option(beryl.Sockets),
  topic: String,
  sessions: List(#(String, json.Json)),
) -> Nil {
  case sockets {
    Some(sockets) ->
      case
        beryl.broadcast(sockets, topic, "presence_list", json.object(sessions))
      {
        Ok(Nil) -> Nil
        Error(error) ->
          io.println_error(
            "[session_presence] broadcast rejected: "
            <> overload.describe(error),
          )
      }
    None -> Nil
  }
}
