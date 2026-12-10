//// Supervision-owner actor that wraps `beryl`'s internal static supervisor
//// subtree to coordinate graceful shutdown via `beryl.stop`.
////
//// By recording an intentional stop before signaling the runtime to drain,
//// this actor exits normally after both the runtime acknowledgment and
//// subtree supervisor exit complete (preventing a parent `Transient`
//// supervisor from restarting `beryl`), while exiting abnormally if the
//// subtree exhausts its restart intensity without an intentional stop.

import beryl/endpoint
import beryl/overload
import beryl/work_queue
import gleam/erlang/atom
import gleam/erlang/process
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/result

/// Immediate synchronous reply from `request_stop` indicating whether a
/// graceful shutdown sequence was initiated.
pub type StopAcceptance {
  /// This actor transitioned to `Stopping` and signaled the runtime to drain.
  StopAccepted
  /// Shutdown was already in progress or the runtime process was unavailable.
  StopRejected
}

/// Final outcome sent to the caller's `finished` subject once shutdown
/// completes or aborts.
pub type StopCompletion {
  /// The runtime drained and the subtree supervisor exited cleanly.
  StopCompleted
  /// The runtime crashed before acknowledging stop completion.
  StopIncomplete
}

/// Messages handled by the `app_supervisor` owner actor.
pub type Message {
  /// Signals that work is queued in the actor's single-slot work queue.
  WorkAvailable
  /// Periodic 100 ms tick retrying queue drain in case a wakeup was missed.
  RecoverWork
  /// Runtime acknowledged drain completion with `completion`.
  RuntimeStopped(completion: StopCompletion)
  /// Monitor notification for the runtime process being stopped.
  RuntimeDown(process.Down)
  /// Trapped exit signal from the linked subtree supervisor or parent process.
  LinkedExit(process.ExitMessage)
  /// Graceful stop request enqueued by `request_stop`.
  StopRuntime(
    started: fn(StopAcceptance) -> Nil,
    finished: process.Subject(StopCompletion),
  )
}

type StopState {
  Running
  Stopping(
    monitor: process.Monitor,
    finished: process.Subject(StopCompletion),
    progress: StopProgress,
  )
}

type StopProgress {
  AwaitingBoth
  RuntimeStopAcknowledged(StopCompletion)
  SupervisorExited
}

type State {
  State(
    self_subject: process.Subject(Message),
    timer_subject: process.Subject(Message),
    parent: process.Pid,
    supervisor: process.Pid,
    stop_state: StopState,
    inbox: work_queue.Queue(Message),
    stop_credit: Option(work_queue.Reservation),
    runtime_stopped: process.Subject(StopCompletion),
    stop_runtime: fn(process.Subject(StopCompletion)) ->
      Result(process.Monitor, Nil),
  )
}

/// Starts the owner actor under `name`, traps exits, starts the inner
/// `static_supervisor` via `start_supervisor`, and publishes a single-slot
/// work queue (`items: 1, bytes: 256`) for `request_stop`.
///
/// If the parent process exits, sends `shutdown` to the inner supervisor and
/// waits up to 5000 ms before force-killing it.
pub fn start(
  name: process.Name(Message),
  stop_runtime: fn(process.Subject(StopCompletion)) ->
    Result(process.Monitor, Nil),
  start_supervisor: fn() ->
    Result(actor.Started(static_supervisor.Supervisor), actor.StartError),
) -> Result(actor.Started(static_supervisor.Supervisor), actor.StartError) {
  let parent = process.self()

  actor.new_with_initialiser(5000, fn(named_subject) {
    let subject = endpoint.publish(name)
    let timer_subject = subject
    use limits <- result.try(
      overload.limits(items: 1, bytes: 256)
      |> result.map_error(fn(error) {
        case error {
          overload.InvalidItemLimit ->
            "App owner queue item limit must be positive"
          overload.InvalidByteLimit ->
            "App owner queue byte limit must be positive"
        }
      }),
    )
    process.trap_exits(True)
    case start_supervisor() {
      Error(error) -> Error(start_error_message(error))
      Ok(started) -> {
        let inbox =
          work_queue.new(limits, overload.RouterQueue, False, fn() {
            process.send(subject, WorkAvailable)
          })
        work_queue.name(inbox, name)
        let _timer = process.send_after(timer_subject, 100, RecoverWork)
        let runtime_stopped = process.new_subject()
        let selector =
          process.new_selector()
          |> process.select(named_subject)
          |> process.select(subject)
          |> process.select_map(runtime_stopped, RuntimeStopped)
          |> process.select_monitors(RuntimeDown)
          |> process.select_trapped_exits(LinkedExit)

        actor.initialised(State(
          self_subject: subject,
          timer_subject: timer_subject,
          parent: parent,
          supervisor: started.pid,
          stop_state: Running,
          inbox: inbox,
          stop_credit: None,
          runtime_stopped: runtime_stopped,
          stop_runtime: stop_runtime,
        ))
        |> actor.selecting(selector)
        |> actor.returning(started.data)
        |> Ok
      }
    }
  })
  |> actor.on_message(handle_message)
  |> actor.named(name)
  |> actor.start
}

/// Synchronously asks the `app_supervisor` registered at `name` to begin a
/// graceful stop and notify `finished` upon completion.
///
/// Returns `#(StopAcceptance, owner_pid)` within 1000 ms so the caller can
/// monitor `owner_pid` while awaiting `finished`.
pub fn request_stop(
  name: process.Name(Message),
  finished: process.Subject(StopCompletion),
) -> Result(#(StopAcceptance, process.Pid), overload.CallError) {
  use queue <- result.try(
    work_queue.lookup(name) |> result.map_error(overload.AdmissionRejected),
  )
  work_queue.call(queue, 1000, fn(reply) {
    StopRuntime(
      fn(acceptance) { reply(#(acceptance, process.self())) },
      finished,
    )
  })
}

fn clear_stop_credit(state: State) -> State {
  case state.stop_credit {
    Some(credit) -> work_queue.release(state.inbox, credit)
    None -> Nil
  }
  State(..state, stop_credit: None)
}

fn handle_stop_request(
  state: State,
  started: fn(StopAcceptance) -> Nil,
  finished: process.Subject(StopCompletion),
) -> actor.Next(State, Message) {
  case state.stop_runtime(state.runtime_stopped) {
    Error(Nil) -> {
      started(StopRejected)
      actor.continue(clear_stop_credit(state))
    }
    Ok(monitor) -> {
      started(StopAccepted)
      actor.continue(
        State(..state, stop_state: Stopping(monitor, finished, AwaitingBoth)),
      )
    }
  }
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    WorkAvailable ->
      case work_queue.take(state.inbox) {
        Error(work_queue.Empty) -> actor.continue(state)
        Error(work_queue.Yielded) -> {
          process.send(state.self_subject, WorkAvailable)
          actor.continue(state)
        }
        Ok(#(credit, request)) ->
          handle_message(State(..state, stop_credit: Some(credit)), request)
      }
    StopRuntime(started, _) if state.stop_state != Running -> {
      started(StopRejected)
      actor.continue(state)
    }
    StopRuntime(started, finished) ->
      handle_stop_request(state, started, finished)
    RecoverWork -> {
      let _timer = process.send_after(state.timer_subject, 100, RecoverWork)
      handle_message(state, WorkAvailable)
    }
    RuntimeStopped(completion) ->
      case state.stop_state {
        Stopping(_, finished, SupervisorExited) -> {
          process.send(finished, completion)
          actor.stop()
        }
        Stopping(monitor, finished, AwaitingBoth) -> {
          actor.continue(
            State(
              ..state,
              stop_state: Stopping(
                monitor,
                finished,
                RuntimeStopAcknowledged(completion),
              ),
            ),
          )
        }
        Running | Stopping(_, _, RuntimeStopAcknowledged(_)) ->
          actor.continue(state)
      }
    RuntimeDown(down) -> handle_runtime_down(state, down)
    LinkedExit(process.ExitMessage(pid, _)) if pid == state.supervisor ->
      case state.stop_state {
        Stopping(_, finished, RuntimeStopAcknowledged(completion)) -> {
          process.send(finished, completion)
          actor.stop()
        }
        Stopping(monitor, finished, AwaitingBoth) ->
          actor.continue(
            State(
              ..state,
              stop_state: Stopping(monitor, finished, SupervisorExited),
            ),
          )
        Running | Stopping(_, _, SupervisorExited) -> {
          process.trap_exits(False)
          actor.stop_abnormal("app subtree restart intensity exceeded")
        }
      }
    LinkedExit(process.ExitMessage(pid, _)) if pid == state.parent -> {
      stop_supervisor(state.supervisor)
      actor.stop()
    }
    LinkedExit(_) -> actor.continue(state)
  }
}

fn handle_runtime_down(
  state: State,
  down: process.Down,
) -> actor.Next(State, Message) {
  case down, state.stop_state {
    process.ProcessDown(monitor, _, _),
      Stopping(expected, finished, AwaitingBoth)
      if monitor == expected
    -> {
      process.send(finished, StopIncomplete)
      actor.continue(clear_stop_credit(State(..state, stop_state: Running)))
    }
    process.ProcessDown(monitor, _, _),
      Stopping(expected, finished, SupervisorExited)
      if monitor == expected
    -> {
      process.send(finished, StopIncomplete)
      process.trap_exits(False)
      actor.stop_abnormal("app subtree restart intensity exceeded")
    }
    process.ProcessDown(_, _, _), Running
    | process.ProcessDown(_, _, _), Stopping(_, _, RuntimeStopAcknowledged(_))
    | process.ProcessDown(_, _, _), Stopping(_, _, AwaitingBoth)
    | process.ProcessDown(_, _, _), Stopping(_, _, SupervisorExited)
    | process.PortDown(_, _, _), Running
    | process.PortDown(_, _, _), Stopping(_, _, _)
    -> actor.continue(state)
  }
}

fn start_error_message(error: actor.StartError) -> String {
  case error {
    actor.InitTimeout -> "app subtree supervisor start timed out"
    actor.InitFailed(reason) -> reason
    actor.InitExited(_) -> "app subtree supervisor exited during startup"
  }
}

fn stop_supervisor(pid: process.Pid) -> Nil {
  process.unlink(pid)
  let monitor = process.monitor(pid)
  process.send_abnormal_exit(pid, atom.create("shutdown"))
  case
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  {
    Ok(Nil) -> Nil
    Error(Nil) -> {
      process.demonitor_process(monitor)
      process.kill(pid)
    }
  }
}
