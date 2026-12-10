import gleam/erlang/process.{type Subject}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result

// #region timer-type
pub opaque type Timer {
  Timer(subject: Subject(Message))
}

pub opaque type TimerRef {
  TimerRef(handle: process.Timer)
}

// #endregion timer-type

// #region message
pub opaque type Message {
  Schedule(milliseconds: Int, action: fn() -> Nil, reply: Subject(TimerRef))
  Run(fn() -> Nil)
}

// #endregion message

/// Start an unnamed timer actor (useful in tests and single-actor steps).
pub fn start() -> Result(Timer, actor.StartError) {
  build_timer()
  |> actor.start
  |> result.map(fn(started) { Timer(started.data) })
}

@internal
pub fn owner_pid(timer: Timer) -> Result(process.Pid, Nil) {
  process.subject_owner(timer.subject)
}

/// Build a supervised timer handle and child specification.
///
/// The handle targets a registered process name, so existing callers keep
/// reaching the replacement actor after a supervisor restart. Construct once
/// per long-lived system because `process.new_name` allocates a permanent atom.
pub fn supervised() -> #(
  Timer,
  supervision.ChildSpecification(Subject(Message)),
) {
  let name = process.new_name("live_poll_timer")
  let timer = Timer(process.named_subject(name))
  let specification =
    supervision.worker(fn() {
      build_timer()
      |> actor.named(name)
      |> actor.start
    })
  #(timer, specification)
}

fn build_timer() -> actor.Builder(Subject(Message), Message, Subject(Message)) {
  actor.new_with_initialiser(1000, fn(subject) {
    // Schedule timers against a per-incarnation PID-backed subject so stale
    // pre-crash timers cannot fire into a replacement actor after a restart.
    let direct = process.new_subject()
    actor.initialised(direct)
    |> actor.selecting(
      process.new_selector()
      |> process.select(subject)
      |> process.select(direct),
    )
    |> actor.returning(subject)
    |> Ok
  })
  |> actor.on_message(fn(direct, message) {
    case message {
      Schedule(milliseconds, action, reply) -> {
        let handle = process.send_after(direct, milliseconds, Run(action))
        process.send(reply, TimerRef(handle))
        actor.continue(direct)
      }
      Run(action) -> {
        action()
        actor.continue(direct)
      }
    }
  })
}

// #region after
pub fn after(timer: Timer, milliseconds: Int, action: fn() -> Nil) -> TimerRef {
  // Schedule `Run(action)` against the timer actor's current incarnation and
  // return a handle so callers can cancel pending timers on leave or close.
  process.call(timer.subject, 1000, fn(reply) {
    Schedule(milliseconds, action, reply)
  })
}

pub fn cancel(ref: TimerRef) -> Nil {
  let _ = process.cancel_timer(ref.handle)
  Nil
}
// #endregion after
