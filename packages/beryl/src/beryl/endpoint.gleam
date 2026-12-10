//// Named-process subject and PID registry backed by a protected, heirless
//// ETS table owned by the publishing actor (`beryl_endpoint_ffi`).
////
//// Each actor writes `{beryl_endpoint_ffi, Subject, OwnerPid}` into the named
//// ETS table for its `process.Name`. That key does not collide with the
//// `{queue, Queue}` row that `beryl/work_queue` writes to the same table.
//// Because the table has no heir, Erlang deletes it when the owning actor
//// exits, so `lookup` returns either a matched `#(subject, owner_pid)` pair
//// from one live incarnation or `Error(Nil)`.

import gleam/erlang/process
import gleam/result

/// Allocates a private `Subject` owned by `process.self()` and writes
/// `#(subject, process.self())` to the named ETS table for `name`.
///
/// Creates `name` as a `named_table`, `protected`, `set` table with no heir
/// when absent, or reuses it when `process.self()` owns it with those same
/// table options. Raises in Erlang if another process owns `name` or if the
/// existing table options differ.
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

/// Reads `#(subject, owner_pid)` published under `name` in one ETS lookup.
///
/// Returns `Error(Nil)` when no actor owns the table, the endpoint row is
/// absent, or the owner exited and Erlang deleted the table.
@external(erlang, "beryl_endpoint_ffi", "lookup")
pub fn lookup(
  name: process.Name(message),
) -> Result(#(process.Subject(message), process.Pid), Nil)

/// Resolves `subject` to `#(concrete_subject, owner_pid)`.
///
/// For a named subject, delegates to `lookup` so the returned subject and PID
/// match the same live incarnation. For an unnamed subject, resolves its owner
/// through `process.subject_owner`.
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
