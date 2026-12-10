
import gleam/erlang/process
import gleam/result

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

@external(erlang, "beryl_endpoint_ffi", "lookup")
pub fn lookup(
  name: process.Name(message),
) -> Result(#(process.Subject(message), process.Pid), Nil)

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
