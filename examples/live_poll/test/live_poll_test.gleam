import gleam/dynamic
import gleam/erlang/process
import gleeunit/should
import live_poll/poll
import live_poll/store
import live_poll/timer
import unitest

pub fn main() -> Nil {
  unitest.main()
}

pub fn votes_are_counted_and_closed_polls_reject_votes_test() -> Nil {
  let assert Ok(state) = poll.vote(poll.new(), poll.Gleam)
  let assert poll.Poll(
    revision: 1,
    gleam_votes: 1,
    erlang_votes: 0,
    status: poll.Open,
    ..,
  ) = state
  let assert poll.ClosedNow(closed) = poll.close(state)
  poll.vote(closed, poll.Erlang) |> should.equal(Error(poll.PollClosed))
}

pub fn closing_is_idempotent_test() -> Nil {
  let assert poll.ClosedNow(closed) = poll.close(poll.new())
  let assert poll.AlreadyClosed(same) = poll.close(closed)
  same |> should.equal(closed)
}

pub fn protocol_commands_are_explicit_test() -> Nil {
  let vote_payload =
    dynamic.properties([
      #(dynamic.string("option"), dynamic.string("erlang")),
    ])
  poll.command("get_state", dynamic.properties([]))
  |> should.equal(poll.GetState)
  poll.command("vote", vote_payload) |> should.equal(poll.Vote(poll.Erlang))
  poll.command("vote", dynamic.properties([])) |> should.equal(poll.Unsupported)
}

pub fn typed_commands_report_unknown_events_and_invalid_choices_test() -> Nil {
  poll.decode_command("get_state", dynamic.nil())
  |> should.equal(Ok(poll.GetState))
  poll.decode_command("close_poll", dynamic.nil())
  |> should.equal(Ok(poll.Close))
  let payload =
    dynamic.properties([
      #(dynamic.string("option"), dynamic.string("gleam")),
    ])
  poll.decode_command("vote", payload)
  |> should.equal(Ok(poll.Vote(poll.Gleam)))
  poll.decode_command("vote", dynamic.nil())
  |> should.equal(Error(poll.InvalidChoice))
  poll.decode_command(
    "vote",
    dynamic.properties([
      #(dynamic.string("option"), dynamic.string("unknown")),
    ]),
  )
  |> should.equal(Error(poll.InvalidChoice))
  poll.decode_command("unknown", dynamic.nil())
  |> should.equal(Error(poll.UnknownEvent("unknown")))
}

pub fn empty_rooms_are_removed_test() -> Nil {
  let assert Ok(polls) = store.start()
  let original = store.join(polls, "demo")
  let assert Ok(_) = store.vote(polls, "demo", poll.Gleam)
  store.leave(original)
  let replacement = store.join(polls, "demo")
  should.be_false(
    store.expiry_token(original) == store.expiry_token(replacement),
  )
  let fresh = store.get(polls, "demo")
  fresh |> should.equal(poll.Poll(..poll.new(), generation: fresh.generation))
}

pub fn expiry_is_bound_to_the_shared_poll_generation_test() -> Nil {
  let assert Ok(polls) = store.start()
  let original = store.join(polls, "demo")
  let original_token = store.expiry_token(original)
  let duplicate = store.join(polls, "demo")
  store.expiry_token(duplicate) |> should.equal(original_token)
  let assert Ok(voted) = store.vote(polls, "demo", poll.Gleam)
  let assert poll.ClosedNow(closed) = poll.close(voted)
  store.expire(polls, "demo", original_token) |> should.equal(Ok(closed))
  store.expire(polls, "demo", original_token) |> should.equal(Error(Nil))

  store.leave(original)
  store.expire(polls, "demo", original_token) |> should.equal(Error(Nil))
  let replacement = store.join(polls, "demo")
  let replacement_token = store.expiry_token(replacement)
  should.be_false(replacement_token == original_token)
  store.expire(polls, "demo", original_token) |> should.equal(Error(Nil))
  let fresh = store.get(polls, "demo")
  fresh |> should.equal(poll.Poll(..poll.new(), generation: fresh.generation))
  should.be_true(fresh.generation > voted.generation)
  let assert poll.ClosedNow(closed) = poll.close(fresh)
  store.expire(polls, "demo", replacement_token) |> should.equal(Ok(closed))
}

pub fn memberships_are_per_owner_and_room_test() -> Nil {
  let assert Ok(polls) = store.start()
  let first = store.join(polls, "first")
  let second = store.join(polls, "second")
  let _ = store.join(polls, "second")
  let assert Ok(voted) = store.vote(polls, "second", poll.Erlang)
  store.leave(first)
  store.leave(first)
  store.get(polls, "second") |> should.equal(voted)
  store.leave(second)
  store.close(polls, "second") |> should.equal(store.RoomNotFound)
}

pub fn snapshots_keep_the_store_mutation_order_test() -> Nil {
  let assert Ok(polls) = store.start()
  let membership = store.join(polls, "demo")
  let initial = store.get(polls, "demo")
  let assert Ok(first) = store.vote(polls, "demo", poll.Gleam)
  let assert Ok(second) = store.vote(polls, "demo", poll.Erlang)
  let assert store.ClosedNow(closed) = store.close(polls, "demo")
  #(initial.revision, first.revision, second.revision, closed.revision)
  |> should.equal(#(0, 1, 2, 3))
  #(first.generation, second.generation, closed.generation)
  |> should.equal(#(initial.generation, initial.generation, initial.generation))
  closed.gleam_votes |> should.equal(1)
  closed.erlang_votes |> should.equal(1)
  store.close(polls, "demo") |> should.equal(store.AlreadyClosed(closed))
  store.vote(polls, "demo", poll.Gleam)
  |> should.equal(Error(poll.PollClosed))
  store.get(polls, "demo") |> should.equal(closed)

  store.leave(membership)
  let _ = store.join(polls, "demo")
  let fresh = store.get(polls, "demo")
  should.be_true(fresh.generation > closed.generation)
  fresh |> should.equal(poll.Poll(..poll.new(), generation: fresh.generation))
}

pub fn get_and_vote_on_unjoined_room_do_not_create_zombie_rooms_test() -> Nil {
  let assert Ok(polls) = store.start()
  store.get(polls, "ghost") |> should.equal(poll.new())
  store.close(polls, "ghost") |> should.equal(store.RoomNotFound)
  store.vote(polls, "ghost", poll.Gleam)
  |> should.equal(Error(poll.PollClosed))
  store.close(polls, "ghost") |> should.equal(store.RoomNotFound)
}

pub fn leave_after_store_exits_does_not_panic_test() -> Nil {
  let assert Ok(polls) = store.start()
  let assert Ok(pid) = store.owner_pid(polls)
  let membership = store.join(polls, "demo")
  let monitor = process.monitor(pid)
  process.unlink(pid)
  process.kill(pid)
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
  let assert Ok(_) = process.selector_receive(selector, 1000)
  store.leave(membership) |> should.equal(Nil)
}

pub fn timer_cancel_prevents_scheduled_action_test() -> Nil {
  let assert Ok(clock) = timer.start()
  let fired = process.new_subject()
  let ref = timer.after(clock, 30, fn() { process.send(fired, Nil) })
  timer.cancel(ref)
  process.receive(fired, 100) |> should.be_error
}
