import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import live_poll/poll

// #region store-type
pub opaque type Store {
  Store(subject: Subject(Message))
}

pub opaque type Membership {
  // Targets the exact store incarnation's PID-backed subject so `leave` never
  // panics if the store exits during a supervisor restart.
  Membership(room: String, expiry_token: Reference, subject: Subject(Message))
}

pub fn expiry_token(membership: Membership) -> Reference {
  membership.expiry_token
}

// #endregion store-type

pub type CloseResult {
  ClosedNow(poll.Poll)
  AlreadyClosed(poll.Poll)
  RoomNotFound
}

// #region message
pub opaque type Message {
  Join(room: String, owner: Pid, reply: Subject(Membership))
  Leave(room: String, owner: Pid, reply: Subject(Nil))
  // Sent by the monitor that `Join` sets up, when a member process exits.
  OwnerDown(process.Down)
  Get(room: String, reply: Subject(poll.Poll))
  Vote(
    room: String,
    choice: poll.Choice,
    reply: Subject(Result(poll.Poll, poll.VoteError)),
  )
  Close(room: String, reply: Subject(CloseResult))
  Expire(
    room: String,
    expiry_token: Reference,
    reply: Subject(Result(poll.Poll, Nil)),
  )
}

// #endregion message

// #region stored-poll
type StoredPoll {
  // Each newly created room gets a unique token so a timer from an earlier
  // poll cannot close a replacement poll in the same room.
  StoredPoll(expiry_token: Reference, poll: poll.Poll)
}

// #endregion stored-poll

type State {
  State(
    direct: Subject(Message),
    polls: Dict(String, StoredPoll),
    members: Dict(String, Dict(Pid, Monitor)),
    monitors: Dict(Monitor, #(String, Pid)),
    next_generation: Int,
  )
}

/// Start an unnamed poll store actor (useful in tests and single-actor steps).
pub fn start() -> Result(Store, actor.StartError) {
  build_store()
  |> actor.start
  |> result.map(fn(started) { Store(started.data) })
}

@internal
pub fn owner_pid(store: Store) -> Result(Pid, Nil) {
  process.subject_owner(store.subject)
}

// #region supervised
/// Build a supervised poll store handle and child specification.
///
/// The handle targets a registered process name, so existing callers keep
/// reaching the replacement actor after a supervisor restart. Construct once
/// per long-lived system because `process.new_name` allocates a permanent atom.
pub fn supervised() -> #(
  Store,
  supervision.ChildSpecification(Subject(Message)),
) {
  let name = process.new_name("live_poll_store")
  let store = Store(process.named_subject(name))
  let specification =
    supervision.worker(fn() {
      build_store()
      |> actor.named(name)
      |> actor.start
    })
  #(store, specification)
}

// #endregion supervised

fn build_store() -> actor.Builder(State, Message, Subject(Message)) {
  actor.new_with_initialiser(1000, fn(subject) {
    let direct = process.new_subject()
    actor.initialised(State(
      direct: direct,
      polls: dict.new(),
      members: dict.new(),
      monitors: dict.new(),
      next_generation: 1,
    ))
    |> actor.selecting(
      process.new_selector()
      |> process.select(subject)
      |> process.select(direct)
      |> process.select_monitors(OwnerDown),
    )
    |> actor.returning(subject)
    |> Ok
  })
  |> actor.on_message(handle)
}

/// Register the caller once per room and return its room membership.
pub fn join(store: Store, room: String) -> Membership {
  let owner = process.self()
  process.call(store.subject, 1000, fn(reply) { Join(room, owner, reply) })
}

/// Synchronously remove the calling process's membership, if still registered.
///
/// Targets the joining store incarnation's PID-backed subject and monitors it,
/// so leaving during a supervisor restart never panics on an unregistered name.
pub fn leave(membership: Membership) -> Nil {
  let Membership(room:, subject:, ..) = membership
  case process.subject_owner(subject) {
    Error(Nil) -> Nil
    Ok(owner) -> {
      let reply = process.new_subject()
      let monitor = process.monitor(owner)
      process.send(subject, Leave(room, process.self(), reply))
      let selector =
        process.new_selector()
        |> process.select_map(reply, fn(_) { Nil })
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
      let _ = process.selector_receive(selector, 500)
      process.demonitor_process(monitor)
    }
  }
}

pub fn get(store: Store, room: String) -> poll.Poll {
  process.call(store.subject, 1000, fn(reply) { Get(room, reply) })
}

pub fn vote(
  store: Store,
  room: String,
  choice: poll.Choice,
) -> Result(poll.Poll, poll.VoteError) {
  process.call(store.subject, 1000, fn(reply) { Vote(room, choice, reply) })
}

pub fn close(store: Store, room: String) -> CloseResult {
  process.call(store.subject, 1000, fn(reply) { Close(room, reply) })
}

/// Close this poll instance only; stale, absent, or closed polls return `Error(Nil)`.
pub fn expire(
  store: Store,
  room: String,
  expiry_token: Reference,
) -> Result(poll.Poll, Nil) {
  process.call(store.subject, 1000, fn(reply) {
    Expire(room, expiry_token, reply)
  })
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Join(room, owner, reply) -> {
      let #(stored, state) = find_or_create(state, room)
      let members = dict.get(state.members, room) |> result.unwrap(dict.new())
      let #(members, monitors) = case dict.has_key(members, owner) {
        True -> #(members, state.monitors)
        False -> {
          let monitor = process.monitor(owner)
          #(
            dict.insert(members, owner, monitor),
            dict.insert(state.monitors, monitor, #(room, owner)),
          )
        }
      }
      process.send(
        reply,
        Membership(
          room: room,
          expiry_token: stored.expiry_token,
          subject: state.direct,
        ),
      )
      actor.continue(
        State(
          ..state,
          members: dict.insert(state.members, room, members),
          monitors: monitors,
        ),
      )
    }
    Leave(room, owner, reply) -> {
      let updated = remove_member(state, room, owner)
      process.send(reply, Nil)
      actor.continue(updated)
    }
    OwnerDown(process.ProcessDown(monitor, _, _)) ->
      case dict.get(state.monitors, monitor) {
        Ok(#(room, owner)) -> actor.continue(remove_member(state, room, owner))
        Error(_) -> actor.continue(state)
      }
    OwnerDown(process.PortDown(..)) -> actor.continue(state)
    Get(room, reply) -> {
      let current = case dict.get(state.polls, room) {
        Ok(stored) -> stored.poll
        Error(_) -> poll.new()
      }
      process.send(reply, current)
      actor.continue(state)
    }
    // #region vote
    Vote(room, choice, reply) ->
      case dict.get(state.polls, room) {
        Error(_) -> {
          process.send(reply, Error(poll.PollClosed))
          actor.continue(state)
        }
        Ok(current) ->
          case poll.vote(current.poll, choice) {
            Ok(updated) -> {
              // Answer the caller, then keep the updated poll.
              process.send(reply, Ok(updated))
              actor.continue(
                State(
                  ..state,
                  polls: dict.insert(
                    state.polls,
                    room,
                    StoredPoll(..current, poll: updated),
                  ),
                ),
              )
            }
            Error(error) -> {
              process.send(reply, Error(error))
              actor.continue(state)
            }
          }
      }
    // #endregion vote
    Close(room, reply) -> {
      let #(state, closed) = close_room(state, room)
      process.send(reply, closed)
      actor.continue(state)
    }
    Expire(room, expiry_token, reply) -> {
      case dict.get(state.polls, room) {
        Ok(current) if current.expiry_token == expiry_token -> {
          let #(state, closed) = close_room(state, room)
          let expired = case closed {
            ClosedNow(updated) -> Ok(updated)
            AlreadyClosed(_) | RoomNotFound -> Error(Nil)
          }
          process.send(reply, expired)
          actor.continue(state)
        }
        Ok(_) | Error(_) -> {
          process.send(reply, Error(Nil))
          actor.continue(state)
        }
      }
    }
  }
}

fn close_room(state: State, room: String) -> #(State, CloseResult) {
  case dict.get(state.polls, room) {
    Ok(current) ->
      case poll.close(current.poll) {
        poll.ClosedNow(updated) -> #(
          State(
            ..state,
            polls: dict.insert(
              state.polls,
              room,
              StoredPoll(..current, poll: updated),
            ),
          ),
          ClosedNow(updated),
        )
        poll.AlreadyClosed(unchanged) -> #(state, AlreadyClosed(unchanged))
      }
    Error(_) -> #(state, RoomNotFound)
  }
}

fn remove_member(state: State, room: String, owner: Pid) -> State {
  let members = dict.get(state.members, room) |> result.unwrap(dict.new())
  case dict.get(members, owner) {
    Error(_) -> state
    Ok(monitor) -> {
      process.demonitor_process(monitor)
      let monitors = dict.delete(state.monitors, monitor)
      let remaining = dict.delete(members, owner)
      case dict.size(remaining) {
        0 ->
          State(
            ..state,
            polls: dict.delete(state.polls, room),
            members: dict.delete(state.members, room),
            monitors: monitors,
          )
        _ ->
          State(
            ..state,
            members: dict.insert(state.members, room, remaining),
            monitors: monitors,
          )
      }
    }
  }
}

fn find_or_create(state: State, room: String) -> #(StoredPoll, State) {
  case dict.get(state.polls, room) {
    Ok(current) -> #(current, state)
    Error(_) -> {
      let current =
        StoredPoll(
          reference.new(),
          poll.Poll(..poll.new(), generation: state.next_generation),
        )
      #(
        current,
        State(
          ..state,
          polls: dict.insert(state.polls, room, current),
          next_generation: state.next_generation + 1,
        ),
      )
    }
  }
}
