//// Actor-owned endpoints that retain the exact subject and owner incarnation.

import gleam/erlang/process
import gleam/result

/// Create, publish, and return a PID subject owned by the calling actor.
///
/// Call inside the actor initializer, after creating the presence read table.
/// The actor must select the returned subject as well as its named compatibility
/// subject.
/// If no index exists, create one under the same name. An existing index must
/// be a protected set owned by this process, without an heir.
///
/// Store the exact subject and caller PID together in one private-key row.
/// The caller owns the index; its exit deletes the index. The returned subject
/// remains tied to that caller and never follows a replacement actor.
/// Invalid index ownership or configuration causes an initializer process failure.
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

/// Read the exact published subject and its owner from one index row.
///
/// Return `Error(Nil)` if the index or publication is unavailable. The owner
/// can exit after the read; the returned subject never follows a replacement
/// actor. Callers must monitor the returned PID when they need exit detection.
@external(erlang, "beryl_endpoint_ffi", "lookup")
pub fn lookup(
  name: process.Name(message),
) -> Result(#(process.Subject(message), process.Pid), Nil)

/// Capture a named subject through its owner's published endpoint.
///
/// Return an existing PID subject unchanged, paired with its owner, even if
/// that owner has exited. No subject is constructed and no monitor is created.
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
