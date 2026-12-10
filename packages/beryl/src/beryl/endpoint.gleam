//// Atomic named-process subject and PID registry backed by a protected,
//// heirless ETS table owned by the publishing actor (`beryl_endpoint_ffi`).
////
//// Because the table is deleted automatically when its owner exits, `lookup`
//// returns a consistent `#(subject, owner_pid)` pair or `Error(Nil)` and
//// cannot pair a stale subject with a restarted actor's PID.

import gleam/erlang/process
import gleam/result

/// Creates a fresh private `Subject` owned by the calling process and
/// publishes `#(subject, process.self())` in the named ETS table `name`.
///
/// The calling process must own `name` (or create it fresh as a `set`,
/// `protected`, `heir = none` table), ensuring automatic cleanup on exit.
pub fn publish(name: process.Name(message)) -> process.Subject(message) {
  let subject = process.new_subject()
  publish_owned(name, subject)
  subject
}

@external(erlang, "beryl_endpoint_ffi", "publish")
fn publish_owned(
  name: process.Name(message),
  subject: process.Subject(message),
) -> Nil

/// Atomically reads `#(subject, owner_pid)` published under `name`, or
/// returns `Error(Nil)` if no actor owns the table or the actor exited.
@external(erlang, "beryl_endpoint_ffi", "lookup")
pub fn lookup(
  name: process.Name(message),
) -> Result(#(process.Subject(message), process.Pid), Nil)

/// Resolves `subject` to `#(concrete_subject, owner_pid)`.
///
/// For a named subject, delegates to `lookup` so the returned subject and PID
/// belong to the same live incarnation; for an unnamed subject, looks up its
/// owner via `process.subject_owner`.
pub fn capture(
  subject: process.Subject(message),
) -> Result(#(process.Subject(message), process.Pid), Nil) {
  case process.subject_name(subject) {
    Ok(name) -> lookup(name)
    Error(Nil) ->
      process.subject_owner(subject)
      |> result.map(fn(owner) { #(subject, owner) })
  }
}
