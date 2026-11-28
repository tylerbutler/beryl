import gleam/erlang/process.{type Subject}
import gleam/otp/actor
import gleam/result

// #region timer-type
pub opaque type Timer {
  Timer(subject: Subject(Message))
}

// #endregion timer-type

// #region message
type Message {
  Run(fn() -> Nil)
}

// #endregion message

pub fn start() -> Result(Timer, actor.StartError) {
  actor.new(Nil)
  |> actor.on_message(fn(state, message) {
    let Run(action) = message
    action()
    actor.continue(state)
  })
  |> actor.start
  |> result.map(fn(started) { Timer(started.data) })
}

// #region after
pub fn after(timer: Timer, milliseconds: Int, action: fn() -> Nil) -> Nil {
  // Deliver `Run(action)` to the timer actor after the delay. The actor's
  // handler then calls `action`.
  let _ = process.send_after(timer.subject, milliseconds, Run(action))
  Nil
}
// #endregion after
