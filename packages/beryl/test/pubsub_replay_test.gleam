import beryl/pubsub_membership as membership
import beryl/pubsub_native as native
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/set
import gleeunit/should
import test_helper
import unitest

// Query records contain the returned copy size and no owners.
// Join records contain -1 for a list argument, or -2 for a scalar argument.
type Call =
  #(String, Int, List(Pid))

@external(erlang, "beryl_pubsub_replay_test_ffi", "with_fixture")
fn with_fixture(
  scope: atom.Atom,
  count: Int,
  action: fn(membership.Registry, List(Pid)) -> Nil,
) -> Nil

@external(erlang, "beryl_pubsub_replay_test_ffi", "with_replay")
fn with_replay(
  registry: membership.Registry,
  scope: atom.Atom,
  partial: List(#(String, List(Pid))),
  action: fn() -> Nil,
) -> List(Call)

@external(erlang, "beryl_pubsub_replay_test_ffi", "with_failed_replay")
fn with_failed_replay(
  registry: membership.Registry,
  scope: atom.Atom,
  dying_owner: Pid,
  partial: List(#(String, List(Pid))),
  action: fn() -> Nil,
) -> List(Call)

pub fn join_many_boundary_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let scope = atom.create("test_pubsub_join_many_boundary")
  use _registry, owners <- with_fixture(scope, 3)
  native.try_join_many(scope, "room:batch", owners) |> should.equal(Ok(Nil))
  native.try_join_many(scope, "room:batch", []) |> should.equal(Ok(Nil))
  let assert Ok(actual) = native.try_local_members(scope, "room:batch")
  assert_members(actual, owners)
  native.try_join_many(
    atom.create("test_pubsub_join_many_absent"),
    "room:batch",
    owners,
  )
  |> should.be_error
  Nil
}

pub fn replay_32_owners_one_topic_test() -> Nil {
  use <- unitest.tag("serial")
  check_replay(atom.create("test_pubsub_replay_32"), 32, ["room:one"])
}

pub fn replay_256_owners_one_topic_test() -> Nil {
  use <- unitest.tag("serial")
  check_replay(atom.create("test_pubsub_replay_256"), 256, ["room:one"])
}

pub fn replay_many_owners_multiple_topics_test() -> Nil {
  use <- unitest.tag("serial")
  check_replay(atom.create("test_pubsub_replay_topics"), 32, [
    "room:one",
    "room:two",
    "room:three",
  ])
}

pub fn replay_existing_members_does_not_join_again_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let scope = atom.create("test_pubsub_replay_existing")
  use registry, owners <- with_fixture(scope, 8)
  let topic = "room:existing"
  list.each(owners, fn(owner) {
    membership.join(registry, topic, owner) |> should.equal(Ok(Nil))
  })
  let calls =
    with_replay(registry, scope, [#(topic, owners)], fn() {
      membership.ready(registry) |> should.equal(Ok(Nil))
      let assert Ok(actual) = membership.members(registry, scope, topic, True)
      assert_members(actual, owners)
    })
  calls |> should.equal([#(topic, 8, [])])
}

fn check_replay(scope: atom.Atom, count: Int, topics: List(String)) -> Nil {
  use <- test_helper.with_isolated_caller(20_000)
  use registry, owners <- with_fixture(scope, count)
  let original_registry = membership.pid(registry)
  list.each(topics, fn(topic) {
    list.each(owners, fn(owner) {
      membership.join(registry, topic, owner) |> should.equal(Ok(Nil))
    })
  })
  let partial_owners = list.take(owners, count / 2)
  let partial = list.map(topics, fn(topic) { #(topic, partial_owners) })
  let calls =
    with_replay(registry, scope, partial, fn() {
      membership.ready(registry) |> should.equal(Ok(Nil))
      list.each(topics, fn(topic) {
        let assert Ok(actual) = membership.members(registry, scope, topic, True)
        assert_members(actual, owners)
      })
      membership.pid(registry) |> should.equal(original_registry)
      process.is_alive(original_registry) |> should.be_true
    })
  let missing =
    set.difference(set.from_list(owners), set.from_list(partial_owners))
  // These exact counts fail the old per-owner replay: it copies a growing
  // membership list once per owner, and joins each missing owner separately.
  list.length(calls) |> should.equal(2 * list.length(topics))
  list.each(topics, fn(topic) {
    let queries =
      list.filter(calls, fn(call) { call.0 == topic && call.1 >= 0 })
    list.map(queries, fn(call) { call.1 }) |> should.equal([count / 2])
    let joins = list.filter(calls, fn(call) { call.0 == topic && call.1 < 0 })
    let assert [#(_, -1, joined)] = joins
    assert_members(joined, set.to_list(missing))
  })
}

pub fn replay_pg_failure_retry_and_owner_death_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(20_000)
  let scope = atom.create("test_pubsub_replay_failure")
  use registry, owners <- with_fixture(scope, 32)
  let assert [dying_owner, ..survivors] = owners
  let topics = ["room:one", "room:two"]
  list.each(topics, fn(topic) {
    list.each(owners, fn(owner) {
      membership.join(registry, topic, owner) |> should.equal(Ok(Nil))
    })
  })
  let partial =
    list.map(topics, fn(topic) { #(topic, list.take(survivors, 8)) })
  let calls =
    with_failed_replay(registry, scope, dying_owner, partial, fn() {
      test_helper.wait_until(
        fn() { membership.ready(registry) == Ok(Nil) },
        5000,
        1,
      )
      list.each(topics, fn(topic) {
        let assert Ok(actual) = membership.members(registry, scope, topic, True)
        assert_members(actual, survivors)
      })
      process.is_alive(membership.pid(registry)) |> should.be_true
    })
  // The first join is held in a real suspended pg process and fails on its
  // death. The next generation must replay all surviving authoritative intent.
  let joins = list.filter(calls, fn(call) { call.1 < 0 })
  let assert [#(_, -1, _failed_batch), ..retry_joins] = joins
  list.length(retry_joins) |> should.equal(2)
  list.each(retry_joins, fn(call) {
    call.1 |> should.equal(-1)
    assert_members(call.2, list.drop(survivors, 8))
  })
  let queries = list.filter(calls, fn(call) { call.1 >= 0 })
  list.length(queries) |> should.equal(3)
  list.sort(list.map(queries, fn(call) { call.1 }), int.compare)
  |> should.equal([0, 8, 8])
}

fn assert_members(actual: List(Pid), expected: List(Pid)) -> Nil {
  list.length(actual) |> should.equal(list.length(expected))
  set.from_list(actual) |> should.equal(set.from_list(expected))
}
