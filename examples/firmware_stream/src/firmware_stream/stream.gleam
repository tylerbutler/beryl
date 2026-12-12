import beryl/channel
import beryl/overload
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}

pub const fixture_user = "fixture-user"

pub type Progress {
  Progress(stage: String, percent: Option(Int))
}

pub type Info {
  FirmwareProgress(Progress)
  RecheckAccess
}

pub type Notice {
  Active
  Admitted
  Retrying
  SenderUnavailable(overload.AdmissionError)
  Unconfirmed(overload.AdmissionError)
}

pub type Subscription {
  Subscription(device: String, notice: Notice)
}

pub type JoinError {
  NotAuthorized
  StoreUnavailable
}

pub opaque type Stream {
  Stream(inbox: Subject(Message))
}

type Entry {
  Entry(
    user: String,
    device: String,
    sender: channel.Sender(Info),
    notice: Notice,
  )
}

type State {
  State(
    inbox: Subject(Message),
    grants: Set(#(String, String)),
    subscriptions: Dict(Monitor, Entry),
  )
}

type Message {
  Register(
    user: String,
    device: String,
    sender: channel.Sender(Info),
    worker: Pid,
    reply: Subject(Result(Monitor, JoinError)),
  )
  Authorized(user: String, device: String, reply: Subject(Bool))
  Remove(Monitor)
  WorkerDown(process.Down)
  Publish(
    device: String,
    progress: Progress,
    reply: Subject(List(Result(Nil, overload.AdmissionError))),
  )
  Revoke(device: String, reply: Subject(List(Notice)))
  Retry(subscription: Monitor, retries_left: Int)
  Subscriptions(Subject(List(Subscription)))
}

/// Start the in-memory grant and subscription owner.
pub fn start() -> Result(Stream, actor.StartError) {
  actor.new_with_initialiser(1000, fn(inbox) {
    let grants =
      set.from_list([#(fixture_user, "alpha"), #(fixture_user, "beta")])
    actor.initialised(State(inbox:, grants:, subscriptions: dict.new()))
    |> actor.selecting(
      process.new_selector()
      |> process.select(inbox)
      |> process.select_monitors(WorkerDown),
    )
    |> actor.returning(Stream(inbox))
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

/// Serve device channels for the authenticated fixture user.
pub fn handler(stream: Stream) -> channel.Handler {
  channel.handler("device:*", fn(context) {
    case list.key_find(context.seed.metadata, "user"), context.parameters {
      Ok(user), [device] ->
        case register(stream, user, device, context.self) {
          Ok(subscription) ->
            channel.accept(Nil)
            |> channel.on_info(fn(_, info) {
              handle_info(stream, user, device, info)
            })
            |> channel.on_terminate(fn(_, _) {
              unregister(stream, subscription)
              []
            })
          Error(NotAuthorized) -> reject("unauthorized")
          Error(StoreUnavailable) -> reject("access unavailable")
        }
      Error(_), _ | Ok(_), _ -> reject("unauthorized")
    }
  })
}

fn reject(reason: String) -> channel.JoinResult(Nil, Info) {
  channel.reject(json.object([#("reason", json.string(reason))]))
}

fn handle_info(
  stream: Stream,
  user: String,
  device: String,
  info: Info,
) -> channel.Next(Nil) {
  case ask(stream, fn(reply) { Authorized(user, device, reply) }), info {
    Ok(True), FirmwareProgress(Progress(stage:, percent:)) ->
      channel.next(Nil, [
        channel.push(
          "firmware_update",
          json.object([
            #("stage", json.string(stage)),
            #("percent", json.nullable(percent, json.int)),
          ]),
        ),
      ])
    Ok(True), RecheckAccess -> channel.stay(Nil)
    Ok(False), _ -> channel.close([])
    Error(Nil), _ -> {
      io.println_error(
        "Could not check fixture device access; closing the subscription",
      )
      channel.close([])
    }
  }
}

/// Check current access and register the calling channel worker in one turn.
pub fn register(
  stream: Stream,
  user: String,
  device: String,
  sender: channel.Sender(Info),
) -> Result(Monitor, JoinError) {
  let worker = process.self()
  ask(stream, fn(reply) { Register(user, device, sender, worker, reply) })
  |> result.map_error(fn(_) { StoreUnavailable })
  |> result.flatten
}

/// Remove only the registration made by this join.
pub fn unregister(stream: Stream, subscription: Monitor) -> Nil {
  process.send(stream.inbox, Remove(subscription))
}

/// Submit progress to currently authorized subscriptions, returning admissions.
pub fn publish(
  stream: Stream,
  device: String,
  progress: Progress,
) -> Result(List(Result(Nil, overload.AdmissionError)), Nil) {
  ask(stream, fn(reply) { Publish(device, progress, reply) })
}

/// Remove access before submitting rechecks. The result is not a close receipt.
pub fn revoke(stream: Stream, device: String) -> Result(List(Notice), Nil) {
  ask(stream, fn(reply) { Revoke(device, reply) })
}

/// Read the registrations still tracked by the fixture.
pub fn subscriptions(stream: Stream) -> Result(List(Subscription), Nil) {
  ask(stream, Subscriptions)
}

fn ask(
  stream: Stream,
  message: fn(Subject(reply)) -> Message,
) -> Result(reply, Nil) {
  let reply = process.new_subject()
  process.send(stream.inbox, message(reply))
  process.receive(reply, 1000)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Register(user, device, sender, worker, reply) ->
      case set.contains(state.grants, #(user, device)) {
        True -> {
          let monitor = process.monitor(worker)
          let entry = Entry(user:, device:, sender:, notice: Active)
          process.send(reply, Ok(monitor))
          actor.continue(
            State(
              ..state,
              subscriptions: dict.insert(state.subscriptions, monitor, entry),
            ),
          )
        }
        False -> {
          process.send(reply, Error(NotAuthorized))
          actor.continue(state)
        }
      }
    Authorized(user, device, reply) -> {
      process.send(reply, set.contains(state.grants, #(user, device)))
      actor.continue(state)
    }
    Remove(monitor) | WorkerDown(process.ProcessDown(monitor, _, _)) -> {
      process.demonitor_process(monitor)
      actor.continue(
        State(..state, subscriptions: dict.delete(state.subscriptions, monitor)),
      )
    }
    WorkerDown(process.PortDown(..)) -> actor.continue(state)
    Publish(device, progress, reply) -> {
      let deliveries =
        dict.values(state.subscriptions)
        |> list.filter(fn(entry) {
          entry.device == device
          && set.contains(state.grants, #(entry.user, device))
        })
        |> list.map(fn(entry) {
          channel.notify(entry.sender, FirmwareProgress(progress))
        })
      process.send(reply, deliveries)
      actor.continue(state)
    }
    Revoke(device, reply) -> {
      let grant = #(fixture_user, device)
      let state = State(..state, grants: set.delete(state.grants, grant))
      let #(state, notices) =
        dict.fold(state.subscriptions, #(state, []), fn(acc, monitor, entry) {
          let #(state, notices) = acc
          case #(entry.user, entry.device) == grant, entry.notice {
            True, Active -> {
              let #(state, notice) =
                notify_revocation(state, monitor, entry, 10)
              #(state, [notice, ..notices])
            }
            _, _ -> acc
          }
        })
      process.send(reply, notices)
      actor.continue(state)
    }
    Retry(monitor, retries_left) ->
      case dict.get(state.subscriptions, monitor) {
        Ok(Entry(notice: Retrying, ..) as entry) -> {
          let #(state, _) =
            notify_revocation(state, monitor, entry, retries_left)
          actor.continue(state)
        }
        Ok(_) | Error(_) -> actor.continue(state)
      }
    Subscriptions(reply) -> {
      process.send(
        reply,
        list.map(dict.values(state.subscriptions), fn(entry) {
          Subscription(entry.device, entry.notice)
        }),
      )
      actor.continue(state)
    }
  }
}

fn notify_revocation(
  state: State,
  monitor: Monitor,
  entry: Entry,
  retries_left: Int,
) -> #(State, Notice) {
  let notice = case channel.notify(entry.sender, RecheckAccess) {
    Ok(Nil) -> Admitted
    Error(overload.Overloaded(_)) if retries_left > 0 -> {
      let _ =
        process.send_after(state.inbox, 50, Retry(monitor, retries_left - 1))
      Retrying
    }
    Error(overload.Closed as error) | Error(overload.Unavailable as error) ->
      SenderUnavailable(error)
    Error(overload.Overloaded(_) as error)
    | Error(overload.ItemTooLarge(_) as error) -> {
      io.println_error(
        "Could not queue fixture revocation for "
        <> entry.device
        <> ": "
        <> overload.describe(error),
      )
      Unconfirmed(error)
    }
  }
  #(
    State(
      ..state,
      subscriptions: dict.insert(
        state.subscriptions,
        monitor,
        Entry(..entry, notice:),
      ),
    ),
    notice,
  )
}
