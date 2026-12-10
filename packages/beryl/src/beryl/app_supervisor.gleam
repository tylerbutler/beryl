//// Supervision-owner actor wrapping `beryl`'s internal `static_supervisor`
//// subtree to coordinate graceful shutdown through `beryl.stop`.
////
//// ## Shutdown barrier
////
//// When `request_stop` succeeds, this actor enters `Stopping` before the
//// runtime drains. Because the runtime acknowledges drain completion
//// (`RuntimeStopped`) and the linked subtree supervisor exits (`LinkedExit`)
//// in arbitrary order, `StopProgress` waits for both events before replying
//// on `finished` and exiting with reason `normal` (so a `Transient` parent
//// supervisor does not restart `beryl`).
////
//// If the inner supervisor exits while `stop_state` is `Running`, this actor
//// disables exit trapping and stops abnormally so the parent supervisor
//// observes the failure. If the parent process exits, this actor sends
//// `shutdown` to the inner supervisor and waits up to 5000 ms before killing
//// it.

import beryl/endpoint
import beryl/overload
import beryl/work_queue
import gleam/erlang/atom
import gleam/erlang/process
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/result

/// Synchronous reply from `request_stop` stating whether a graceful shutdown
/// started.
pub type StopAcceptance {
  /// This actor entered `Stopping` and signaled the runtime to drain.
  StopAccepted
  /// Shutdown was already in progress or the runtime process was unavailable.
  StopRejected
}

/// Terminal outcome sent to the caller's `finished` subject when shutdown ends
/// or aborts.
pub type StopCompletion {
  /// The runtime drained and the subtree supervisor exited cleanly.
  StopCompleted
  /// The runtime exited before acknowledging stop completion.
  StopIncomplete
}

/// Messages handled by the `app_supervisor` owner actor.
pub type Message {
  /// Wakeup emitted by `work_queue` when a stop request enters the inbox.
  WorkAvailable
  /// 100 ms timer retrying inbox drain in case a wakeup signal was missed.
  RecoverWork
  /// Drain acknowledgment sent by the runtime with `completion`.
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

/// Lifecycle phase of the owner actor's graceful stop protocol.
type StopState {
  /// Normal operation; no intentional stop is active.
  Running
  /// Intentional stop is active; tracks the runtime `monitor`, caller
  /// `finished` subject, and two-event barrier `progress`.
  Stopping(
    monitor: process.Monitor,
    finished: process.Subject(StopCompletion),
    progress: StopProgress,
  )
}

/// Two-event rendezvous waiting for both `RuntimeStopped` and inner supervisor
/// exit in either order.
type StopProgress {
  /// Neither the runtime acknowledgment nor the supervisor exit has arrived.
  AwaitingBoth
  /// `RuntimeStopped` arrived first; waiting for the inner supervisor to exit.
  RuntimeStopAcknowledged(StopCompletion)
  /// Inner supervisor exited first; waiting for `RuntimeStopped` or
  /// `RuntimeDown`.
  SupervisorExited
}

/// Internal actor state for the `app_supervisor` owner process.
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
/// work queue (`items: 1`, `bytes: 256`) for `request_stop`.
///
/// The returned `actor.Started` keeps the inner supervisor's `data` while its
/// `pid` is this owner actor so a parent supervisor supervises the wrapper.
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

/// Asks the `app_supervisor` registered at `name` to begin a graceful stop and
/// notify `finished` when shutdown completes.
///
/// Waits up to 1000 ms for `#(StopAcceptance, owner_pid)` so the caller can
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

/// Releases the held single-slot inbox lease after a stop request fails or
/// aborts so a later `request_stop` can be admitted.
fn clear_stop_credit(state: State) -> State {
  case state.stop_credit {
    Some(credit) -> work_queue.release(state.inbox, credit)
    None -> Nil
  }
  State(..state, stop_credit: None)
}

/// Signals the runtime to stop via `state.stop_runtime` and transitions to
/// `Stopping` when a runtime monitor is returned, or rejects and releases the
/// inbox credit when the runtime is unavailable.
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

/// Drives inbox draining, the two-event stop barrier, and linked parent or
/// inner-supervisor exit handling.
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

/// Handles a monitored runtime crash during `Stopping`: notifies `finished`
/// with `StopIncomplete` and returns to `Running` if the supervisor is still
/// up, or stops abnormally if the supervisor already exited.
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

/// Converts an inner `actor.StartError` into an initializer error string.
fn start_error_message(error: actor.StartError) -> String {
  case error {
    actor.InitTimeout -> "app subtree supervisor start timed out"
    actor.InitFailed(reason) -> reason
    actor.InitExited(_) -> "app subtree supervisor exited during startup"
  }
}

/// Unlinks `pid`, sends an OTP `shutdown` exit signal, and waits up to 5000 ms
/// for `DOWN` before force-killing `pid`.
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
