import beryl/endpoint
import gleam/erlang/process
import gleam/otp/actor
import gleeunit/should
import test_helper

type Message {
  Ping(process.Subject(Nil))
}

fn start(
  name: process.Name(Message),
) -> Result(actor.Started(process.Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(1000, fn(named) {
    let subject = endpoint.publish(name)
    actor.initialised(Nil)
    |> actor.selecting(
      process.new_selector()
      |> process.select(named)
      |> process.select(subject),
    )
    |> actor.returning(subject)
    |> Ok
  })
  |> actor.on_message(fn(state, message) {
    let Ping(reply) = message
    process.send(reply, Nil)
    actor.continue(state)
  })
  |> actor.named(name)
  |> actor.start
}

fn stop(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.unlink(pid)
  process.kill(pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(1000)
  |> should.equal(Ok(Nil))
  process.demonitor_process(monitor)
}

pub fn lookup_retains_exact_subject_and_owner_after_replacement_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let name = process.new_name("endpoint_fixture")
  endpoint.lookup(name) |> should.equal(Error(Nil))
  let assert Ok(first) = start(name)
  let assert Ok(#(captured, owner)) = endpoint.lookup(name)
  captured |> should.equal(first.data)
  owner |> should.equal(first.pid)
  process.subject_name(captured) |> should.equal(Error(Nil))
  endpoint.capture(captured) |> should.equal(Ok(#(captured, owner)))
  let reply = process.new_subject()
  process.send(captured, Ping(reply))
  process.receive(reply, 1000) |> should.equal(Ok(Nil))
  stop(owner)
  endpoint.lookup(name) |> should.equal(Error(Nil))
  // Sending after lookup and owner death must not resolve the name again.
  process.send(captured, Ping(reply))
  let assert Ok(second) = start(name)
  let assert Ok(#(current, current_owner)) =
    endpoint.capture(process.named_subject(name))
  current |> should.equal(second.data)
  current_owner |> should.equal(second.pid)
  { current == captured } |> should.be_false
  let barrier = process.new_subject()
  process.send(captured, Ping(reply))
  process.send(current, Ping(barrier))
  process.receive(barrier, 1000) |> should.equal(Ok(Nil))
  process.receive(reply, 0) |> should.equal(Error(Nil))
  // Keep the registered compatibility ingress on the actor's selector.
  process.send(process.named_subject(name), Ping(reply))
  process.receive(reply, 1000) |> should.equal(Ok(Nil))
  stop(current_owner)
  endpoint.lookup(name) |> should.equal(Error(Nil))
}
