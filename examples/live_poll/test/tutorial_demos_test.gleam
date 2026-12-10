import beryl
import beryl/channel
import beryl/overload
import beryl/presence
import beryl/socket
import beryl/transport
import beryl/wire
import gleam/dynamic
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/string
import gleeunit/should
import live_poll/channel_handler
import live_poll/poll
import live_poll/raw
import live_poll/server
import live_poll/step_01
import live_poll/step_02
import live_poll/step_03
import live_poll/store
import live_poll/timer
import tutorial_composition as composition
import tutorial_counter as counter

/// Run each integration test in its own unlinked caller process so linked
/// supervisors, actors, and mailboxes are torn down on return or failure.
fn with_isolated_caller(timeout_ms: Int, action: fn() -> a) -> a {
  let reply = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      let value = action()
      process.send(reply, value)
    })
  let monitor = process.monitor(caller)
  let selector =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, Error)
  let outcome = process.selector_receive(selector, timeout_ms)
  process.demonitor_process(monitor)
  case outcome {
    Ok(Ok(value)) -> {
      process.kill(caller)
      value
    }
    Ok(Error(down)) -> {
      let _ = down
      panic as "isolated caller exited before returning"
    }
    Error(Nil) -> {
      process.kill(caller)
      should.fail()
      panic as "isolated caller timed out"
    }
  }
}

fn start_raw(
  init: fn(socket.ConnectInfo(message)) -> #(model, List(socket.Effect)),
  update: fn(model, socket.Input(message)) -> socket.Next(model),
) -> beryl.Sockets {
  let assert Ok(#(sockets, specification)) =
    beryl.supervised(beryl.config(wire.phoenix_codec()), init:, update:)
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()
  sockets
}

fn start_channels_with_presence(
  handlers: List(channel.Handler),
) -> beryl.Sockets {
  let #(presence_handle, presence_specification) =
    presence.supervised(presence.default_config("test_node"))
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_presence_handle(presence_handle)
  let assert Ok(#(sockets, beryl_specification)) =
    channel.supervised(config, handlers:)
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.add(presence_specification)
    |> static_supervisor.add(beryl_specification)
    |> static_supervisor.start()
  sockets
}

fn connect(sockets: beryl.Sockets, id: String) -> process.Subject(String) {
  let frames = process.new_subject()
  let assert Ok(owner) = transport.runtime_pid(sockets)
  let assert Ok(Nil) =
    transport.admit_socket(
      sockets:,
      owner:,
      socket_id: id,
      send: fn(frame) {
        process.send(frames, frame)
        Ok(Nil)
      },
      send_binary: fn(_) { Ok(Nil) },
      codec: None,
      seed: socket.empty_seed(),
      close: fn() { Nil },
    )
  frames
}

fn send(
  sockets: beryl.Sockets,
  id: String,
  topic: String,
  event: String,
  payload: json.Json,
) -> Nil {
  let encoded =
    json.array(
      [
        json.string(topic),
        json.string(event),
        json.string(topic),
        json.string(event),
        payload,
      ],
      of: fn(value) { value },
    )
    |> json.to_string
  let assert Ok(decoded) = wire.decode_message(encoded)
  transport.route_decoded(sockets, id, decoded)
  |> should.equal(Ok(Nil))
}

fn empty() -> json.Json {
  json.object([])
}

fn receive(frames: process.Subject(String)) -> String {
  let assert Ok(frame) = process.receive(frames, 1000)
  frame
}

fn contains(frame: String, text: String) -> Nil {
  #(string.contains(frame, text), frame, text)
  |> should.equal(#(True, frame, text))
}

fn receive_matching(
  frames: process.Subject(String),
  expected: String,
) -> String {
  receive_matching_loop(frames, expected, 20)
}

fn receive_matching_loop(
  frames: process.Subject(String),
  expected: String,
  remaining: Int,
) -> String {
  should.be_true(remaining > 0)
  let frame = receive(frames)
  case string.contains(frame, expected) {
    True -> frame
    False -> receive_matching_loop(frames, expected, remaining - 1)
  }
}

/// Receive one frame per required pattern (plus any optional transitional
/// patterns) in any order, ensuring no forbidden substrings appear.
fn receive_exact_unordered(
  frames: process.Subject(String),
  expected: List(String),
  forbidden: List(String),
) -> Nil {
  receive_unordered_loop(frames, expected, [], forbidden)
}

fn receive_unordered_with_optional(
  frames: process.Subject(String),
  required: List(String),
  optional: List(String),
  forbidden: List(String),
) -> Nil {
  receive_unordered_loop(frames, required, optional, forbidden)
}

fn receive_unordered_loop(
  frames: process.Subject(String),
  remaining: List(String),
  optional: List(String),
  forbidden: List(String),
) -> Nil {
  case remaining {
    [] -> Nil
    _ -> {
      let frame = receive(frames)
      list.each(forbidden, fn(pattern) {
        #(string.contains(frame, pattern), frame, pattern)
        |> should.equal(#(False, frame, pattern))
      })
      case pop_matching(remaining, frame, []) {
        #(True, rest) ->
          receive_unordered_loop(frames, rest, optional, forbidden)
        #(False, _) -> {
          let #(matched_optional, rest_optional) =
            pop_matching(optional, frame, [])
          #(matched_optional, frame, remaining)
          |> should.equal(#(True, frame, remaining))
          receive_unordered_loop(frames, remaining, rest_optional, forbidden)
        }
      }
    }
  }
}

fn pop_matching(
  patterns: List(String),
  frame: String,
  checked: List(String),
) -> #(Bool, List(String)) {
  case patterns {
    [] -> #(False, list.reverse(checked))
    [pattern, ..rest] ->
      case string.contains(frame, pattern) {
        True -> #(True, list.append(list.reverse(checked), rest))
        False -> pop_matching(rest, frame, [pattern, ..checked])
      }
  }
}

fn no_frame(frames: process.Subject(String)) -> Nil {
  process.receive(frames, 50) |> should.be_error
}

/// The counter example runs against real opaque request and join references.
pub fn tutorial_counter_request_and_state_test() -> Nil {
  use <- with_isolated_caller(5000)
  let senders = process.new_subject()
  let sockets =
    start_raw(
      fn(info) {
        process.send(senders, info.self)
        counter.counter_init(info)
      },
      counter.counter_update,
    )
  let frames = connect(sockets, "counter")
  let assert Ok(sender) = process.receive(senders, 1000)
  send(sockets, "counter", "unknown", "phx_join", empty())
  receive(frames) |> contains("\"status\":\"error\"")
  send(sockets, "counter", "counter:demo", "phx_join", empty())
  receive(frames) |> contains("\"status\":\"ok\"")
  send(sockets, "counter", "counter:demo", "get_count", empty())
  receive(frames) |> contains("\"response\":0")
  socket.notify(sender, counter.Increment) |> should.equal(Ok(Nil))
  socket.notify(sender, counter.Increment) |> should.equal(Ok(Nil))
  socket.notify(sender, counter.Increment) |> should.equal(Ok(Nil))
  no_frame(frames)
  send(sockets, "counter", "counter:demo", "get_count", empty())
  receive(frames) |> contains("\"response\":3")
  socket.notify(sender, counter.Increment) |> should.equal(Ok(Nil))
  no_frame(frames)
  send(sockets, "counter", "counter:demo", "get_count", empty())
  receive(frames) |> contains("\"response\":4")
  beryl.stop(sockets) |> should.equal(Ok(Nil))

  counter.counter_update(
    3,
    socket.Message("counter:demo", "get_count", dynamic.nil(), None),
  )
  |> should.equal(socket.Next(3, []))
  counter.counter_update(3, socket.Binary("counter:demo", <<>>))
  |> should.equal(socket.Next(3, []))
  counter.counter_update(3, socket.Closed("counter:demo", socket.Normal))
  |> should.equal(socket.Next(3, []))
  counter.counter_update(
    3,
    socket.Message("other", "get_count", dynamic.nil(), None),
  )
  |> should.equal(socket.Next(3, []))
}

type Mode {
  Raw
  Channels
}

type GuideAccess {
  RawGuide(socket.Sender(composition.Message))
  ChannelGuide(process.Subject(channel.Sender(composition.GuideInfo)))
}

fn guide_delivery(
  access: GuideAccess,
  generation: Int,
) -> fn(String) -> Result(Nil, overload.AdmissionError) {
  case access {
    RawGuide(sender) -> fn(text) {
      socket.notify(sender, composition.GuideReady(generation, text))
    }
    ChannelGuide(senders) -> {
      let assert Ok(sender) = process.receive(senders, 1000)
      fn(text) { channel.notify(sender, composition.Ready(text)) }
    }
  }
}

fn composition_system(
  mode: Mode,
) -> #(beryl.Sockets, process.Subject(String), GuideAccess) {
  let assert Ok(polls) = store.start()
  case mode {
    Raw -> {
      let senders = process.new_subject()
      let sockets =
        start_raw(
          fn(info) {
            process.send(senders, info.self)
            composition.init(info)
          },
          fn(model, input) { composition.update(polls, model, input) },
        )
      let frames = connect(sockets, "client")
      let assert Ok(sender) = process.receive(senders, 1000)
      #(sockets, frames, RawGuide(sender))
    }
    Channels -> {
      let senders = process.new_subject()
      let assert Ok(#(sockets, specification)) =
        channel.supervised(
          beryl.config(wire.phoenix_codec()),
          handlers: composition.handlers(polls, process.send(senders, _)),
        )
      let assert Ok(_) =
        static_supervisor.new(static_supervisor.OneForOne)
        |> static_supervisor.add(specification)
        |> static_supervisor.start()
      #(sockets, connect(sockets, "client"), ChannelGuide(senders))
    }
  }
}

fn composition_scenario(mode: Mode) -> List(String) {
  let #(sockets, frames, access) = composition_system(mode)
  send(sockets, "client", "poll:demo", "phx_join", empty())
  receive(frames) |> contains("\"status\":\"ok\"")
  send(sockets, "client", "guide", "phx_join", empty())
  receive(frames) |> contains("\"status\":\"ok\"")
  let initial = receive(frames)
  initial |> contains("\"delivery\":1")
  let old_delivery = guide_delivery(access, 1)
  old_delivery("another tip") |> should.equal(Ok(Nil))
  let second_tip = receive(frames)
  second_tip |> contains("\"delivery\":2")

  let vote = json.object([#("option", json.string("gleam"))])
  send(sockets, "client", "poll:demo", "vote", vote)
  let first_vote = receive(frames)
  first_vote |> contains("\"gleam\":1")
  send(sockets, "client", "poll:demo", "vote", vote)
  let second_vote = receive(frames)
  second_vote |> contains("\"gleam\":2")
  no_frame(frames)

  send(sockets, "client", "poll:demo", "phx_leave", empty())
  receive(frames) |> contains("\"status\":\"ok\"")
  receive(frames) |> contains("\"phx_close\"")
  old_delivery("guide remains") |> should.equal(Ok(Nil))
  let after_leave = receive(frames)
  after_leave |> contains("\"delivery\":3")
  send(sockets, "client", "poll:demo", "phx_join", empty())
  receive(frames) |> contains("\"status\":\"ok\"")
  send(sockets, "client", "poll:demo", "get_state", empty())
  let new_poll = receive(frames)
  new_poll |> contains("\"gleam\":0")
  new_poll |> contains("\"erlang\":0")

  send(sockets, "client", "guide", "phx_leave", empty())
  receive(frames) |> contains("\"status\":\"ok\"")
  receive(frames) |> contains("\"phx_close\"")
  // The worker may have closed its queue or exited and removed it.
  let stale_outcomes = case mode {
    Raw -> [Ok(Nil)]
    Channels -> [Error(overload.Closed), Error(overload.Unavailable)]
  }
  stale_outcomes
  |> list.contains(old_delivery("must not arrive after leave"))
  |> should.be_true
  no_frame(frames)
  send(sockets, "client", "guide", "phx_join", empty())
  receive(frames) |> contains("\"status\":\"ok\"")
  let new_guide = receive(frames)
  new_guide |> contains("\"delivery\":1")
  let new_delivery = guide_delivery(access, 2)
  stale_outcomes
  |> list.contains(old_delivery("must not arrive in replacement"))
  |> should.be_true
  new_delivery("fresh tip") |> should.equal(Ok(Nil))
  let fresh_tip = receive(frames)
  fresh_tip |> contains("\"delivery\":2")
  fresh_tip |> contains("fresh tip")
  no_frame(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  [
    initial,
    second_tip,
    first_vote,
    second_vote,
    after_leave,
    new_poll,
    new_guide,
    fresh_tip,
  ]
}

/// Both checked composition adapters produce the same Phoenix frames.
pub fn tutorial_composition_parity_test() -> Nil {
  let raw_frames =
    with_isolated_caller(5000, fn() { composition_scenario(Raw) })
  let channel_frames =
    with_isolated_caller(5000, fn() { composition_scenario(Channels) })
  raw_frames |> should.equal(channel_frames)
}

pub fn live_poll_typed_channel_keeps_replies_and_outbound_recipients_test() -> Nil {
  use <- with_isolated_caller(5000)
  let assert Ok(polls) = store.start()
  let assert Ok(clock) = timer.start()
  let sockets =
    start_channels_with_presence(channel_handler.handlers(polls, clock, 60_000))
  let alice = connect(sockets, "alice")
  let bob = connect(sockets, "bob")
  let forbidden = ["\"presence_state\"", "\"viewers\",{\"count\":0}"]

  send(sockets, "alice", "poll:demo", "phx_join", empty())
  receive_exact_unordered(
    alice,
    ["\"status\":\"ok\"", "\"presence_diff\"", "\"viewers\",{\"count\":1}"],
    forbidden,
  )
  no_frame(alice)

  send(sockets, "bob", "poll:demo", "phx_join", empty())
  receive_unordered_with_optional(
    bob,
    ["\"status\":\"ok\"", "\"presence_diff\"", "\"viewers\",{\"count\":2}"],
    ["\"viewers\",{\"count\":1}"],
    forbidden,
  )
  receive_exact_unordered(
    alice,
    ["\"presence_diff\"", "\"viewers\",{\"count\":2}"],
    forbidden,
  )
  no_frame(alice)
  no_frame(bob)

  send(sockets, "alice", "guide", "phx_join", empty())
  receive_matching(alice, "\"status\":\"ok\"") |> ignore
  receive_matching(alice, "\"tip\",{\"text\":") |> ignore

  // Invalid requests keep the tutorial's discard policy and release their key.
  send(sockets, "alice", "poll:demo", "vote", empty())
  send(sockets, "alice", "poll:demo", "unknown", empty())
  list.each(["vote", "unknown"], fn(event) {
    let assert Ok(decoded) =
      wire.decode_message(
        "[\"poll:demo\",null,\"poll:demo\",\"" <> event <> "\",{}]",
      )
    transport.route_decoded(sockets, "alice", decoded)
    |> should.equal(Ok(Nil))
  })
  no_frame(alice)
  no_frame(bob)
  send(
    sockets,
    "alice",
    "poll:demo",
    "vote",
    json.object([
      #("option", json.string("gleam")),
    ]),
  )
  receive(alice) |> contains("\"status\":\"ok\",\"response\":")
  receive(bob) |> contains("\"poll_state\",")
  no_frame(alice)
  send(sockets, "alice", "poll:demo", "get_state", empty())
  let voted = receive(alice)
  voted |> contains("\"gleam\":1")
  voted |> contains("\"generation\":1,\"revision\":1")
  send(sockets, "alice", "poll:demo", "close_poll", empty())
  receive(alice) |> contains("\"status\":\"ok\",\"response\":")
  receive(alice) |> contains("\"poll_closed\",")
  let closed = receive(bob)
  closed |> contains("\"poll_closed\",")
  closed |> contains("\"generation\":1,\"revision\":2")
  no_frame(alice)
  no_frame(bob)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn live_poll_presence_tracks_and_cleans_up_viewers_test() -> Nil {
  use <- with_isolated_caller(5000)
  let assert Ok(polls) = store.start()
  let sockets = start_channels_with_presence([step_03.poll_channel(polls)])
  let alice = connect(sockets, "alice")
  let bob = connect(sockets, "bob")
  let forbidden = ["\"presence_state\"", "\"viewers\",{\"count\":0}"]

  send(sockets, "alice", "poll:demo", "phx_join", empty())
  receive_exact_unordered(
    alice,
    ["\"status\":\"ok\"", "\"presence_diff\"", "\"viewers\",{\"count\":1}"],
    forbidden,
  )
  no_frame(alice)

  send(sockets, "bob", "poll:demo", "phx_join", empty())
  receive_unordered_with_optional(
    bob,
    ["\"status\":\"ok\"", "\"presence_diff\"", "\"viewers\",{\"count\":2}"],
    ["\"viewers\",{\"count\":1}"],
    forbidden,
  )
  receive_exact_unordered(
    alice,
    ["\"presence_diff\"", "\"viewers\",{\"count\":2}"],
    forbidden,
  )

  // Disconnecting removes alice's presence entry without manual untrack.
  transport.socket_disconnected(sockets, "alice")
  receive_exact_unordered(
    bob,
    ["\"presence_diff\"", "\"viewers\",{\"count\":1}"],
    forbidden,
  )
  no_frame(bob)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn supervised_store_and_timer_work_under_rest_for_one_test() -> Nil {
  use <- with_isolated_caller(10_000)
  let #(presence_handle, presence_specification) =
    presence.supervised(presence.default_config("supervised_test_node"))
  let #(polls, store_specification) = store.supervised()
  let #(clock, timer_specification) = timer.supervised()
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_presence_handle(presence_handle)
  let assert Ok(#(sockets, beryl_specification)) =
    channel.supervised(
      config,
      handlers: channel_handler.handlers(polls, clock, 80),
    )
  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.add(presence_specification)
    |> static_supervisor.add(store_specification)
    |> static_supervisor.add(timer_specification)
    |> static_supervisor.add(beryl_specification)
    |> static_supervisor.start()

  // 1. Short poll timer fires normally and closes the poll.
  let alice = connect(sockets, "alice")
  send(sockets, "alice", "poll:expiring", "phx_join", empty())
  receive_matching(alice, "\"viewers\",{\"count\":1}") |> ignore
  receive_matching(alice, "\"poll_closed\"") |> ignore

  // 2. Killing the store while a socket is joined triggers RestForOne recovery
  // without panicking in `on_terminate` on an unregistered store name.
  let assert Ok(old_store_pid) = store.owner_pid(polls)
  let assert Ok(old_runtime_pid) = transport.runtime_pid(sockets)
  let bob = connect(sockets, "bob")
  send(sockets, "bob", "poll:crash", "phx_join", empty())
  receive_matching(bob, "\"viewers\",{\"count\":1}") |> ignore

  process.kill(old_store_pid)
  let _ = await_new_pid(fn() { store.owner_pid(polls) }, old_store_pid, 200)
  let _ =
    await_new_pid(fn() { transport.runtime_pid(sockets) }, old_runtime_pid, 200)

  let carol = connect(sockets, "carol")
  send(sockets, "carol", "poll:recovered", "phx_join", empty())
  receive_matching(carol, "\"viewers\",{\"count\":1}") |> ignore
  send(
    sockets,
    "carol",
    "poll:recovered",
    "vote",
    json.object([#("option", json.string("gleam"))]),
  )
  receive(carol) |> contains("\"gleam\":1")

  // 3. Killing the timer actor drops pre-crash timers and restarts cleanly.
  let assert Ok(old_timer_pid) = timer.owner_pid(clock)
  let assert Ok(runtime_before_timer_kill) = transport.runtime_pid(sockets)
  let stale_fired = process.new_subject()
  let _ = timer.after(clock, 60, fn() { process.send(stale_fired, Nil) })
  process.kill(old_timer_pid)
  let _ = await_new_pid(fn() { timer.owner_pid(clock) }, old_timer_pid, 200)
  let _ =
    await_new_pid(
      fn() { transport.runtime_pid(sockets) },
      runtime_before_timer_kill,
      200,
    )
  process.receive(stale_fired, 120) |> should.be_error

  let dave = connect(sockets, "dave")
  send(sockets, "dave", "poll:after_timer_restart", "phx_join", empty())
  receive_matching(dave, "\"viewers\",{\"count\":1}") |> ignore
  receive_matching(dave, "\"poll_closed\"") |> ignore
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn health_endpoint_and_auto_shutdown_follow_beryl_lifecycle_test() -> Nil {
  use <- with_isolated_caller(5000)
  let #(presence_handle, presence_specification) =
    presence.supervised(presence.default_config("health_test_node"))
  let #(polls, store_specification) = store.supervised()
  let #(clock, timer_specification) = timer.supervised()
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_presence_handle(presence_handle)
  let assert Ok(#(sockets, beryl_specification)) =
    channel.supervised(
      config,
      handlers: channel_handler.handlers(polls, clock, 60_000),
    )
  let assert Ok(started) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.auto_shutdown(static_supervisor.AnySignificant)
    |> static_supervisor.add(presence_specification)
    |> static_supervisor.add(store_specification)
    |> static_supervisor.add(timer_specification)
    |> static_supervisor.add(
      beryl_specification |> supervision.significant(True),
    )
    |> static_supervisor.start()

  server.health_response(sockets).status |> should.equal(200)

  let supervisor_monitor = process.monitor(started.pid)
  process.unlink(started.pid)
  beryl.stop(sockets) |> should.equal(Ok(Nil))

  let selector =
    process.new_selector()
    |> process.select_specific_monitor(supervisor_monitor, fn(down) { down })
  let assert Ok(_) = process.selector_receive(selector, 1000)
  server.health_response(sockets).status |> should.equal(503)
}

pub fn live_poll_replacement_ignores_stale_timer_test() -> Nil {
  use <- with_isolated_caller(5000)
  let assert Ok(polls) = store.start()
  let assert Ok(first_clock) = timer.start()
  let assert Ok(second_clock) = timer.start()
  let ready = process.new_subject()
  let expired = process.new_subject()
  let sockets =
    start_raw(
      fn(info) {
        let #(model, effects) = raw.init(info)
        #(#(model, 0), effects)
      },
      fn(state, input) {
        let #(model, joins) = state
        let #(clock, duration_ms) = case joins {
          0 -> #(first_clock, 15)
          _ -> #(second_clock, 60_000)
        }
        let assert socket.Next(updated, effects) =
          raw.update(polls, clock, duration_ms)(model, input)
        let joins = case input {
          socket.Join(_, _, _) -> joins + 1
          socket.Info(_) -> {
            process.send(expired, Nil)
            joins
          }
          socket.Message(..) | socket.Binary(..) | socket.Closed(..) -> joins
        }
        socket.Next(#(updated, joins), effects)
      },
    )
  let frames = connect(sockets, "client")
  send(sockets, "client", "poll:demo", "phx_join", empty())
  receive(frames) |> contains("\"status\":\"ok\"")

  // Block first_clock until join #1's timer has already queued in its mailbox,
  // modelling the race where a timer fires just before `phx_leave` cancels it.
  let _ =
    timer.after(first_clock, 0, fn() {
      let resume = process.new_subject()
      process.send(ready, resume)
      let assert Ok(Nil) = process.receive(resume, 5000)
      Nil
    })
  let assert Ok(resume) = process.receive(ready, 1000)
  process.sleep(40)

  send(sockets, "client", "poll:demo", "phx_leave", empty())
  receive(frames) |> contains("\"status\":\"ok\"")
  receive(frames) |> contains("\"phx_close\"")
  store.close(polls, "demo") |> should.equal(store.RoomNotFound)
  send(sockets, "client", "poll:demo", "phx_join", empty())
  receive(frames) |> contains("\"status\":\"ok\"")

  // Deliver the first poll's real scheduled callback after its replacement joins.
  process.send(resume, Nil)
  let assert Ok(Nil) = process.receive(expired, 1000)
  send(sockets, "client", "poll:demo", "get_state", empty())
  let replacement = receive(frames)
  replacement |> contains("\"phx_reply\"")
  replacement |> contains("\"open\":true")
  no_frame(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn live_poll_current_timer_closes_once_test() -> Nil {
  use <- with_isolated_caller(5000)
  let assert Ok(polls) = store.start()
  let assert Ok(clock) = timer.start()
  let sockets = start_raw(raw.init, raw.update(polls, clock, 0))
  let frames = connect(sockets, "client")
  send(sockets, "client", "poll:demo", "phx_join", empty())
  receive(frames) |> contains("\"status\":\"ok\"")
  let closed = receive(frames)
  closed |> contains("\"poll_closed\"")
  closed |> contains("\"revision\":1")
  send(sockets, "client", "poll:demo", "get_state", empty())
  receive(frames) |> contains("\"open\":false")
  send(sockets, "client", "poll:demo", "close_poll", empty())
  receive(frames) |> contains("\"status\":\"ok\"")
  no_frame(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn live_poll_room_name_rejection_parity_test() -> Nil {
  use <- with_isolated_caller(5000)
  let assert Ok(polls) = store.start()
  let assert Ok(clock) = timer.start()
  let raw_sockets = start_raw(raw.init, raw.update(polls, clock, 0))
  assert_invalid_poll_room(raw_sockets, polls)

  let assert Ok(#(step_01_sockets, step_01_specification)) =
    channel.supervised(beryl.config(wire.phoenix_codec()), handlers: [
      step_01.poll_channel(),
    ])
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(step_01_specification)
    |> static_supervisor.start()
  let assert Ok(step_01_polls) = store.start()
  assert_invalid_poll_room(step_01_sockets, step_01_polls)

  let assert Ok(step_02_polls) = store.start()
  let assert Ok(#(step_02_sockets, step_02_specification)) =
    channel.supervised(beryl.config(wire.phoenix_codec()), handlers: [
      step_02.poll_channel(step_02_polls),
    ])
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(step_02_specification)
    |> static_supervisor.start()
  assert_invalid_poll_room(step_02_sockets, step_02_polls)

  let assert Ok(step_03_polls) = store.start()
  let step_03_sockets =
    start_channels_with_presence([step_03.poll_channel(step_03_polls)])
  assert_invalid_poll_room(step_03_sockets, step_03_polls)

  let assert Ok(channel_polls) = store.start()
  let assert Ok(channel_clock) = timer.start()
  let channel_sockets =
    start_channels_with_presence(channel_handler.handlers(
      channel_polls,
      channel_clock,
      0,
    ))
  assert_invalid_poll_room(channel_sockets, channel_polls)
}

fn assert_invalid_poll_room(sockets: beryl.Sockets, polls: store.Store) -> Nil {
  let frames = connect(sockets, "client")
  list.each(
    [
      #("poll:", "", "invalid_topic"),
      #("poll:team:west", "team:west", "unknown_topic"),
    ],
    fn(invalid) {
      let #(topic, room, reason) = invalid
      send(sockets, "client", topic, "phx_join", empty())
      let rejection = receive(frames)
      rejection |> contains("\"status\":\"error\"")
      rejection |> contains("\"reason\":\"" <> reason <> "\"")
      store.close(polls, room) |> should.equal(store.RoomNotFound)
    },
  )
  no_frame(frames)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

/// The browser simulation follows the real step_02 channel checkpoint's recipients.
pub fn tutorial_shared_poll_recipients_and_cleanup_test() -> Nil {
  use <- with_isolated_caller(5000)
  let assert Ok(polls) = store.start()
  let assert Ok(#(sockets, specification)) =
    channel.supervised(beryl.config(wire.phoenix_codec()), handlers: [
      step_02.poll_channel(polls),
    ])
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()
  let alice = connect(sockets, "alice")
  let bob = connect(sockets, "bob")
  send(sockets, "alice", "poll:demo", "phx_join", empty())
  receive(alice) |> contains("\"status\":\"ok\"")
  send(sockets, "bob", "poll:demo", "phx_join", empty())
  receive(bob) |> contains("\"status\":\"ok\"")
  send(sockets, "alice", "poll:demo", "get_state", empty())
  receive(alice) |> contains("\"gleam\":0")
  send(sockets, "bob", "poll:demo", "get_state", empty())
  receive(bob) |> contains("\"erlang\":0")
  send(
    sockets,
    "alice",
    "poll:demo",
    "vote",
    json.object([#("option", json.string("gleam"))]),
  )
  let reply = receive(alice)
  reply |> contains("\"phx_reply\"")
  reply |> contains("\"gleam\":1")
  reply |> contains("\"generation\":1,\"revision\":1")
  let broadcast = receive(bob)
  broadcast |> contains("\"poll_state\"")
  broadcast |> contains("\"gleam\":1")
  broadcast |> contains("\"generation\":1,\"revision\":1")
  no_frame(alice)
  send(
    sockets,
    "bob",
    "poll:demo",
    "vote",
    json.object([#("option", json.string("erlang"))]),
  )
  receive(bob) |> contains("\"phx_reply\"")
  receive(alice) |> contains("\"poll_state\"")

  transport.socket_disconnected(sockets, "alice")
  receive(alice) |> contains("\"phx_close\"")
  send(
    sockets,
    "bob",
    "poll:demo",
    "vote",
    json.object([#("option", json.string("erlang"))]),
  )
  receive(bob) |> contains("\"erlang\":2")
  no_frame(alice)
  let alice_again = connect(sockets, "alice-again")
  send(sockets, "alice-again", "poll:demo", "phx_join", empty())
  receive(alice_again) |> contains("\"status\":\"ok\"")
  send(sockets, "alice-again", "poll:demo", "get_state", empty())
  let retained = receive(alice_again)
  retained |> contains("\"gleam\":1")
  retained |> contains("\"erlang\":2")
  no_frame(alice)

  // Synchronous `store.leave` ensures the room is already gone before `phx_close`
  // completes, so an immediate rejoin always starts a fresh poll generation.
  send(sockets, "alice-again", "poll:demo", "phx_leave", empty())
  receive(alice_again) |> contains("\"status\":\"ok\"")
  receive(alice_again) |> contains("\"phx_close\"")
  send(sockets, "bob", "poll:demo", "phx_leave", empty())
  receive(bob) |> contains("\"status\":\"ok\"")
  receive(bob) |> contains("\"phx_close\"")
  send(sockets, "bob", "poll:demo", "phx_join", empty())
  receive(bob) |> contains("\"status\":\"ok\"")
  send(sockets, "bob", "poll:demo", "get_state", empty())
  let fresh = receive(bob)
  fresh |> contains("\"gleam\":0")
  fresh |> contains("\"erlang\":0")
  fresh |> contains("\"generation\":2,\"revision\":0")
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

fn ignore(_value: a) -> Nil {
  Nil
}

pub fn poll_worker_loss_then_last_member_leave_removes_room_test() -> Nil {
  use <- with_isolated_caller(5000)
  let assert Ok(polls) = store.start()
  let workers = process.new_subject()
  let assert Ok(#(sockets, specification)) =
    channel.supervised(beryl.config(wire.phoenix_codec()), handlers: [
      channel.handler("poll:*", fn(context) {
        let assert [room] = context.parameters
        let membership = store.join(polls, room)
        process.send(workers, process.self())
        channel.accept(room)
        |> channel.on_terminate(fn(_room, _) {
          store.leave(membership)
          []
        })
      }),
    ])
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()
  let first = connect(sockets, "first")
  let last = connect(sockets, "last")
  send(sockets, "first", "poll:demo", "phx_join", empty())
  receive(first) |> contains("\"status\":\"ok\"")
  let assert Ok(worker) = process.receive(workers, 1000)
  send(sockets, "last", "poll:demo", "phx_join", empty())
  receive(last) |> contains("\"status\":\"ok\"")
  let assert Ok(_) = process.receive(workers, 1000)
  let assert Ok(voted) = store.vote(polls, "demo", poll.Gleam)

  process.kill(worker)
  receive(first) |> contains("\"phx_error\"")
  store.get(polls, "demo") |> should.equal(voted)
  send(sockets, "last", "poll:demo", "phx_leave", empty())
  receive(last) |> contains("\"status\":\"ok\"")
  receive(last) |> contains("\"phx_close\"")
  await_room_removed(polls, "demo", 200)

  send(sockets, "last", "poll:demo", "phx_join", empty())
  receive(last) |> contains("\"status\":\"ok\"")
  let assert Ok(_) = process.receive(workers, 1000)
  let fresh = store.get(polls, "demo")
  fresh |> should.equal(poll.Poll(..poll.new(), generation: fresh.generation))
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

fn await_room_removed(polls: store.Store, room: String, attempts: Int) -> Nil {
  case store.close(polls, room) {
    store.RoomNotFound -> Nil
    store.ClosedNow(_) | store.AlreadyClosed(_) -> {
      should.be_true(attempts > 0)
      process.sleep(5)
      await_room_removed(polls, room, attempts - 1)
    }
  }
}

fn await_new_pid(
  lookup: fn() -> Result(process.Pid, Nil),
  old_pid: process.Pid,
  attempts: Int,
) -> process.Pid {
  case lookup() {
    Ok(pid) if pid != old_pid -> pid
    Ok(_) | Error(Nil) -> {
      should.be_true(attempts > 0)
      process.sleep(10)
      await_new_pid(lookup, old_pid, attempts - 1)
    }
  }
}
