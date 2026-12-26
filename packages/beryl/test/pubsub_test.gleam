import beryl/error
import beryl/presence
import beryl/pubsub
import beryl/pubsub_membership
import beryl/pubsub_native
import gleam/erlang/atom
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/otp/static_supervisor
import gleam/string
import gleeunit/should
import test_helper
import unitest

@external(erlang, "beryl_pubsub_test_ffi", "kill_scope")
fn kill_scope(scope: atom.Atom) -> process.Pid

@external(erlang, "beryl_pubsub_test_ffi", "recovered")
fn recovered(
  scope: atom.Atom,
  old_pid: process.Pid,
  topic: String,
  count: Int,
) -> Bool

@external(erlang, "beryl_pubsub_test_ffi", "unmanaged_scope_rejected")
fn unmanaged_scope_rejected(scope: atom.Atom) -> Bool

@external(erlang, "beryl_pubsub_test_ffi", "during_outage")
fn during_outage(scope: atom.Atom, operation: fn() -> Nil) -> process.Pid

@external(erlang, "beryl_pubsub_test_ffi", "kill_registry")
fn kill_registry(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "scope_pid")
fn scope_pid(scope: atom.Atom) -> process.Pid

@external(erlang, "beryl_pubsub_test_ffi", "healthy_ready_reductions")
fn healthy_ready_reductions(scope: atom.Atom, owner_count: Int) -> Int

@external(erlang, "beryl_pubsub_test_ffi", "timeout_call_cleans_up")
fn timeout_call_cleans_up(scope: atom.Atom) -> Bool

@external(erlang, "beryl_pubsub_test_ffi", "is_scoped_wire_message")
fn is_scoped_wire_message(
  scope: atom.Atom,
  topic: String,
  event: String,
  payload: String,
  timeout: Int,
) -> Bool

@external(erlang, "beryl_pubsub_test_ffi", "drain_messages")
fn drain_messages(
  scope: atom.Atom,
  topic: String,
  event: String,
  payload: String,
  from: pubsub.PubsubFrom,
) -> Int

@external(erlang, "beryl_pubsub_test_ffi", "with_malformed_messages")
fn with_malformed_messages(scope: atom.Atom, receive: fn() -> Nil) -> Bool

@external(erlang, "beryl_pubsub_test_ffi", "nonlocal_leave_preserves_registry")
fn nonlocal_leave_preserves_registry(scope: atom.Atom) -> Bool

@external(erlang, "beryl_pubsub_test_ffi", "call_target")
fn call_target(mode: String) -> process.Subject(process.Subject(Nil))

@external(erlang, "beryl_ffi", "actor_call")
fn membership_call(
  subject: process.Subject(process.Subject(Nil)),
  timeout: Int,
  request: fn(process.Subject(Nil)) -> process.Subject(Nil),
) -> Result(Nil, error.CallError)

@external(erlang, "beryl_pubsub_test_ffi", "operation_failure")
fn operation_failure(shape: String) -> error.OperationFailure

@external(erlang, "beryl_pubsub_test_ffi", "with_unmanaged_scope")
fn with_unmanaged_scope(scope: atom.Atom, action: fn() -> Nil) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "with_suspended_registry")
fn with_suspended_registry(
  scope: atom.Atom,
  action: fn(process.Pid) -> Nil,
) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "with_unreconciled_scope")
fn with_unreconciled_scope(scope: atom.Atom, action: fn() -> Nil) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "owner_down_prunes_pending_leaves")
fn owner_down_prunes_pending_leaves(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "pending_leaves_survive_empty_sync")
fn pending_leaves_survive_empty_sync(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "pending_fixture_caller_exit_cleans_up")
fn pending_fixture_caller_exit_cleans_up(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "steady_intent_operation_counts")
fn steady_intent_operation_counts(
  scope: atom.Atom,
) -> List(#(Int, Int, Int, Int, Int, Int))

@external(erlang, "beryl_pubsub_test_ffi", "coalesced_intent_updates")
fn coalesced_intent_updates(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "intent_snapshot_retention")
fn intent_snapshot_retention(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "intent_update_during_pg_drain")
fn intent_update_during_pg_drain(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "prepublished_intent_update")
fn prepublished_intent_update(full_snapshot: Bool) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "otp28_available")
fn otp28_available() -> Bool

@external(erlang, "beryl_pubsub_test_ffi", "native_intent_race")
fn native_intent_race(full_snapshot: Bool, prepublication: Bool) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "delete_intent_table")
fn delete_intent_table(intent: pubsub_membership.Intent, desired: Bool) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "intent_storage_options")
fn intent_storage_options(intent: pubsub_membership.Intent) -> #(Bool, Bool)

// Use the typed implementation, including its native exact-version ack.
fn take_test_intent(
  intent: pubsub_membership.Intent,
) -> Result(List(String), Nil) {
  pubsub_membership.take_intent(intent)
}

fn drain_test_intent(
  intent: pubsub_membership.Intent,
) -> Result(List(#(String, Bool)), Nil) {
  pubsub_membership.drain_intent(intent)
}

fn write_test_intent(
  intent: pubsub_membership.Intent,
  topic: String,
  joined: Bool,
) -> Bool {
  pubsub_membership.update_intent(intent, topic, joined) |> should.be_ok
}

pub fn pubsub_steady_intent_operation_counts_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let counts =
    steady_intent_operation_counts(atom.create("test_pubsub_steady_counts"))
  list.length(counts) |> should.equal(3)
  list.each(counts, fn(count) {
    let #(desired_scans, delta_scans, differences, full_folds, fold_items, acks) =
      count
    desired_scans |> should.equal(0)
    delta_scans |> should.equal(3)
    differences |> should.equal(0)
    full_folds |> should.equal(0)
    { fold_items <= 9 } |> should.be_true
    acks |> should.equal(3)
  })
}

pub fn pubsub_coalesced_join_leave_rejoin_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  coalesced_intent_updates(atom.create("test_pubsub_coalesced_delta"))
}

pub fn pubsub_first_sync_and_replacements_retain_desired_topics_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  intent_snapshot_retention(atom.create("test_pubsub_snapshot_retention"))
}

pub fn pubsub_updates_during_drain_queue_next_sync_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  intent_update_during_pg_drain(atom.create("test_pubsub_drain_next_sync"))
}

pub fn pubsub_prepublication_drain_preserves_uncommitted_delta_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  prepublished_intent_update(False)
}

pub fn pubsub_prepublication_snapshot_preserves_uncommitted_delta_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  prepublished_intent_update(True)
}

pub fn pubsub_native_drain_ack_preserves_same_topic_aba_test() -> Nil {
  use <- unitest.guard(otp28_available())
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  native_intent_race(False, False)
}

pub fn pubsub_native_snapshot_captures_versions_before_desired_test() -> Nil {
  use <- unitest.guard(otp28_available())
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  native_intent_race(True, False)
}

pub fn pubsub_native_drain_during_prepublication_test() -> Nil {
  use <- unitest.guard(otp28_available())
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  native_intent_race(False, True)
}

pub fn pubsub_native_snapshot_during_prepublication_test() -> Nil {
  use <- unitest.guard(otp28_available())
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  native_intent_race(True, True)
}

pub fn pubsub_native_intent_results_match_gleam_types_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let intent = pubsub_membership.new_intent()
  write_test_intent(intent, "room:typed", True) |> should.be_true
  drain_test_intent(intent) |> should.equal(Ok([#("room:typed", True)]))
  drain_test_intent(intent) |> should.equal(Ok([]))
  take_test_intent(intent) |> should.equal(Ok(["room:typed"]))
  write_test_intent(intent, "room:typed", False) |> should.be_true
  drain_test_intent(intent) |> should.equal(Ok([#("room:typed", False)]))
  take_test_intent(intent) |> should.equal(Ok([]))
}

pub fn pubsub_missing_intent_tables_return_error_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  list.each([True, False], fn(desired) {
    list.each([True, False], fn(nonempty) {
      let intent = pubsub_membership.new_intent()
      case nonempty {
        True ->
          write_test_intent(intent, "room:missing", True) |> should.be_true
        False -> Nil
      }
      delete_intent_table(intent, desired)
      drain_test_intent(intent) |> should.equal(Error(Nil))
      take_test_intent(intent) |> should.equal(Error(Nil))
    })
  })
}

pub fn pubsub_typed_intent_defaults_and_readiness_options_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  intent_storage_options(pubsub_membership.new_intent())
  |> should.equal(#(False, True))
}

@external(erlang, "beryl_pubsub_test_ffi", "membership_burst_coalesces")
fn membership_burst_coalesces(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "membership_reconciliation_wakes_again")
fn membership_reconciliation_wakes_again(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "membership_nonowner_unchanged")
fn membership_nonowner_unchanged(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "membership_dead_table_unavailable")
fn membership_dead_table_unavailable(scope: atom.Atom) -> Nil

@external(erlang, "beryl_pubsub_ffi", "start_pg_scope")
fn start_registry(
  scope: atom.Atom,
) -> Result(pubsub_membership.Registry, error.OperationFailure)

@external(erlang, "beryl_pubsub_test_ffi", "registry_subject")
fn registry_subject(
  registry: pubsub_membership.Registry,
) -> process.Subject(pubsub_membership.Message)

@external(erlang, "beryl_pubsub_test_ffi", "ready_request")
fn ready_request(
  reply: process.Subject(Result(Nil, pubsub_membership.RegistryError)),
) -> pubsub_membership.Message

@external(erlang, "beryl_pubsub_test_ffi", "ready_after_registry_exit")
fn ready_after_registry_exit(
  registry: pubsub_membership.Registry,
  reply: process.Subject(Result(Nil, pubsub_membership.RegistryError)),
) -> pubsub_membership.Message

@external(erlang, "beryl_ffi", "actor_call")
fn registry_call(
  subject: process.Subject(pubsub_membership.Message),
  timeout: Int,
  request: fn(process.Subject(Result(Nil, pubsub_membership.RegistryError))) ->
    pubsub_membership.Message,
) -> Result(Result(Nil, pubsub_membership.RegistryError), error.CallError)

@external(erlang, "beryl_pubsub_test_ffi", "with_exact_call_state")
fn with_exact_call_state(action: fn() -> Nil) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "with_unpublished_endpoint")
fn with_unpublished_endpoint(
  scope: atom.Atom,
  mode: String,
  action: fn() -> Nil,
) -> Nil

@external(erlang, "beryl_pubsub_test_ffi", "expired_registry")
fn expired_registry(scope: atom.Atom) -> pubsub_membership.Registry

pub fn registry_publication_tracks_actor_incarnation_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let scope = atom.create("test_pubsub_endpoint_incarnation")
  let registry = start_registry(scope) |> should.be_ok
  pubsub_membership.ready(registry) |> should.equal(Ok(Nil))
  let subject = registry_subject(registry)
  process.subject_owner(subject)
  |> should.equal(Ok(pubsub_membership.pid(registry)))
  pubsub_membership.join(registry, "room:endpoint", process.self())
  |> should.equal(Ok(Nil))
  let old_pg = kill_scope(scope)
  test_helper.wait_until(
    fn() {
      recovered(scope, old_pg, "room:endpoint", 1)
      && pubsub_membership.ready(registry) == Ok(Nil)
    },
    5000,
    10,
  )
  start_registry(scope) |> should.equal(Ok(registry))
  registry_call(subject, 1000, ready_request) |> should.equal(Ok(Ok(Nil)))
  let old_pg = scope_pid(scope)
  kill_registry(scope)
  test_helper.wait_until(
    fn() { recovered(scope, old_pg, "room:endpoint", 0) },
    5000,
    10,
  )
  let replacement = start_registry(scope) |> should.be_ok
  { pubsub_membership.pid(replacement) != pubsub_membership.pid(registry) }
  |> should.be_true
  { registry_subject(replacement) != subject } |> should.be_true
  pubsub_membership.ready(replacement) |> should.equal(Ok(Nil))
  pubsub_membership.ready(registry)
  |> should.equal(Error(pubsub_membership.CallFailed(error.CallUnavailable)))
}

pub fn registry_discovery_requires_current_publication_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let scope = atom.create("test_pubsub_endpoint_publication")
  let registry = start_registry(scope) |> should.be_ok
  list.each(["absent", "stale"], fn(mode) {
    with_unpublished_endpoint(scope, mode, fn() {
      let assert Error(reason) = start_registry(scope)
      error.describe_operation_failure(reason)
      |> should.equal("scope_restarting")
      let assert Error(pubsub.StartupFailed(_)) =
        pubsub.start(pubsub.config_with_scope(atom.to_string(scope)))
      Nil
    })
    start_registry(scope) |> should.equal(Ok(registry))
  })
}

pub fn registry_publication_dies_with_scope_supervisor_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let scope = atom.create("test_pubsub_endpoint_lifetime")
  let expired = expired_registry(scope)
  pubsub_membership.ready(expired)
  |> should.equal(Error(pubsub_membership.CallFailed(error.CallUnavailable)))
  let replacement = start_registry(scope) |> should.be_ok
  { replacement != expired } |> should.be_true
  pubsub_membership.ready(replacement) |> should.equal(Ok(Nil))
}

pub fn registry_endpoint_calls_clean_only_their_own_state_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let scope = atom.create("test_pubsub_endpoint_call_cleanup")
  let registry = start_registry(scope) |> should.be_ok
  pubsub_membership.ready(registry) |> should.equal(Ok(Nil))
  let subject = registry_subject(registry)
  use <- with_exact_call_state
  registry_call(subject, 1000, ready_request) |> should.equal(Ok(Ok(Nil)))
  with_suspended_registry(scope, fn(_) {
    registry_call(subject, 1, ready_request)
    |> should.equal(Error(error.CallTimedOut))
  })
  // This same-actor barrier ensures the timed-out request's late reply was sent.
  pubsub_membership.ready(registry) |> should.equal(Ok(Nil))
  let assert Error(error.CallDown(_)) =
    registry_call(subject, 1000, fn(reply) {
      // The request factory runs after actor_call monitors the captured owner,
      // but before it sends. No replacement endpoint may be adopted here.
      ready_after_registry_exit(registry, reply)
    })
  registry_call(subject, 1000, ready_request)
  |> should.equal(Error(error.CallUnavailable))
}

fn with_membership_registry(
  scope: atom.Atom,
  action: fn(pubsub_membership.Registry) -> Nil,
) -> Nil {
  let started = pubsub_membership.start(scope) |> should.be_ok
  action(started.data)
  let monitor = process.monitor(started.pid)
  process.unlink(started.pid)
  process.kill(started.pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down })
  |> process.selector_receive(1000)
  |> should.be_ok
  Nil
}

pub fn pubsub_direct_membership_invalidates_intent_snapshot_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let scope = atom.create("test_pubsub_mixed_intent")
  use <- with_unmanaged_scope(scope)
  use registry <- with_membership_registry(scope)
  let intent = pubsub_membership.new_intent()
  let owner = process.self()
  pubsub_membership.set_membership(registry, intent, "room:keep", True)
  |> should.be_ok
  pubsub_membership.ready(registry) |> should.be_ok

  pubsub_membership.join(registry, "room:outside", owner) |> should.be_ok
  pubsub_membership.set_membership(registry, intent, "room:trigger", True)
  |> should.be_ok
  pubsub_membership.ready(registry) |> should.be_ok
  pubsub_native.try_local_members(scope, "room:outside")
  |> should.equal(Ok([]))

  pubsub_membership.leave(registry, "room:keep", owner) |> should.be_ok
  pubsub_membership.set_membership(registry, intent, "room:trigger", False)
  |> should.be_ok
  pubsub_membership.ready(registry) |> should.be_ok
  pubsub_native.try_local_members(scope, "room:keep")
  |> should.equal(Ok([owner]))
  pubsub_native.try_local_members(scope, "room:trigger")
  |> should.equal(Ok([]))
}

pub fn membership_join_leave_burst_coalesces_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  membership_burst_coalesces(atom.create("test_membership_intent_burst"))
}

pub fn membership_mutation_during_reconciliation_wakes_again_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  membership_reconciliation_wakes_again(atom.create(
    "test_membership_intent_reconciliation",
  ))
}

pub fn membership_nonowner_cannot_mutate_intent_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  membership_nonowner_unchanged(atom.create("test_membership_intent_nonowner"))
}

pub fn membership_dead_storage_is_not_empty_intent_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  membership_dead_table_unavailable(atom.create("test_membership_intent_death"))
}

pub fn pubsub_empty_sync_releases_owner_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let scope = atom.create("test_pubsub_empty_sync")
  use <- with_unmanaged_scope(scope)
  use registry <- with_membership_registry(scope)
  pubsub_membership.ready(registry) |> should.be_ok
  let baseline = test_helper.monitor_count(pubsub_membership.pid(registry))
  let intent = pubsub_membership.new_intent()
  pubsub_membership.set_membership(registry, intent, "room:empty", False)
  |> should.be_ok
  pubsub_membership.ready(registry) |> should.be_ok
  test_helper.monitor_count(pubsub_membership.pid(registry))
  |> should.equal(baseline)
  pubsub_membership.set_membership(registry, intent, "room:empty", True)
  |> should.be_ok
  pubsub_membership.ready(registry) |> should.be_ok
  test_helper.monitor_count(pubsub_membership.pid(registry))
  |> should.equal(baseline + 1)
  pubsub_membership.set_membership(registry, intent, "room:empty", False)
  |> should.be_ok
  pubsub_membership.ready(registry) |> should.be_ok
  test_helper.monitor_count(pubsub_membership.pid(registry))
  |> should.equal(baseline)
  pubsub_native.try_local_members(scope, "room:empty") |> should.equal(Ok([]))
}

pub fn membership_notification_accepts_before_reconciliation_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let scope = atom.create("test_membership_notification_acceptance")
  use <- with_unmanaged_scope(scope)
  process.link(scope_pid(scope))
  use registry <- with_membership_registry(scope)
  pubsub_membership.ready(registry) |> should.be_ok
  let intent = pubsub_membership.new_intent()
  let owner = pubsub_membership.pid(registry)
  test_helper.suspend_process(owner)
  pubsub_membership.set_membership(registry, intent, "room:accepted", True)
  |> should.equal(Ok(Nil))
  pubsub_native.try_local_members(scope, "room:accepted")
  |> should.equal(Ok([]))
  pubsub_membership.set_membership(registry, intent, "room:discarded", True)
  |> should.equal(Ok(Nil))
  pubsub_membership.set_membership(registry, intent, "room:discarded", False)
  |> should.equal(Ok(Nil))
  test_helper.resume_process(owner)
  pubsub_membership.ready(registry) |> should.be_ok
  pubsub_native.try_local_members(scope, "room:accepted")
  |> should.equal(Ok([process.self()]))
  pubsub_native.try_local_members(scope, "room:discarded")
  |> should.equal(Ok([]))
  pubsub_membership.set_membership(registry, intent, "room:accepted", False)
  |> should.equal(Ok(Nil))
  pubsub_membership.ready(registry) |> should.be_ok
  pubsub_native.try_local_members(scope, "room:accepted")
  |> should.equal(Ok([]))
}

pub fn membership_notification_rejects_dead_and_stale_registry_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  let scope = atom.create("test_membership_notification_stale")
  use <- with_unmanaged_scope(scope)
  process.link(scope_pid(scope))
  let old = pubsub_membership.start(scope) |> should.be_ok
  pubsub_membership.ready(old.data) |> should.be_ok
  let monitor = process.monitor(old.pid)
  process.unlink(old.pid)
  process.kill(old.pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down })
  |> process.selector_receive(1000)
  |> should.be_ok
  let intent = pubsub_membership.new_intent()
  let messages = test_helper.mailbox_length(process.self())
  let monitors = test_helper.monitor_count(process.self())
  pubsub_membership.set_membership(old.data, intent, "room:stale", True)
  |> should.equal(Error(Nil))
  use replacement <- with_membership_registry(scope)
  { pubsub_membership.pid(replacement) == old.pid } |> should.be_false
  pubsub_membership.ready(replacement) |> should.be_ok
  pubsub_membership.set_membership(old.data, intent, "room:stale", True)
  |> should.equal(Error(Nil))
  pubsub_membership.set_membership(replacement, intent, "room:fresh", True)
  |> should.equal(Ok(Nil))
  pubsub_membership.ready(replacement) |> should.be_ok
  pubsub_native.try_local_members(scope, "room:stale")
  |> should.equal(Ok([]))
  pubsub_native.try_local_members(scope, "room:fresh")
  |> should.equal(Ok([process.self()]))
  pubsub_membership.set_membership(replacement, intent, "room:fresh", False)
  |> should.equal(Ok(Nil))
  pubsub_membership.ready(replacement) |> should.be_ok
  test_helper.mailbox_length(process.self()) |> should.equal(messages)
  test_helper.monitor_count(process.self()) |> should.equal(monitors)
}

pub fn pubsub_empty_sync_survives_scope_recovery_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(10_000)
  let scope = atom.create("test_pubsub_empty_sync_recovery")
  let instance =
    pubsub.start(pubsub.config_with_scope(atom.to_string(scope)))
    |> should.be_ok
  use registry <- with_membership_registry(scope)
  pubsub_membership.ready(registry) |> should.be_ok
  let intent = pubsub_membership.new_intent()
  pubsub_membership.set_membership(registry, intent, "room:empty", True)
  |> should.be_ok
  pubsub_membership.ready(registry) |> should.be_ok
  let old_pid =
    during_outage(scope, fn() {
      pubsub_membership.set_membership(registry, intent, "room:empty", False)
      |> should.be_ok
      pubsub_membership.ready(registry)
      |> should.equal(Error(pubsub_membership.ScopeRecovering))
      test_helper.monitor_count(pubsub_membership.pid(registry))
      |> should.equal(0)
      pubsub_membership.set_membership(registry, intent, "room:empty", False)
      |> should.be_ok
      pubsub_membership.ready(registry)
      |> should.equal(Error(pubsub_membership.ScopeRecovering))
      test_helper.monitor_count(pubsub_membership.pid(registry))
      |> should.equal(0)
    })
  test_helper.wait_until(
    fn() {
      recovered(scope, old_pid, "room:empty", 0)
      && pubsub_membership.ready(registry) == Ok(Nil)
      && pubsub.subscriber_count(instance, "room:empty") == Ok(0)
    },
    5000,
    10,
  )
  test_helper.monitor_count(pubsub_membership.pid(registry)) |> should.equal(1)
}

pub fn pubsub_owner_down_prunes_pending_leaves_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  owner_down_prunes_pending_leaves(atom.create(
    "test_pubsub_owner_down_pending_leaves",
  ))
}

pub fn pubsub_pending_leaves_survive_empty_sync_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(5000)
  pending_leaves_survive_empty_sync(atom.create(
    "test_pubsub_empty_sync_pending_leaves",
  ))
}

pub fn queries_and_broadcasts_do_not_call_suspended_registry_test() -> Nil {
  use <- unitest.tag("serial")
  let scope = atom.create("test_pubsub_nonblocking_queries")
  let instance =
    pubsub.start(pubsub.config_with_scope(atom.to_string(scope)))
    |> should.be_ok
  let subscriber = pubsub.subscriber(instance)
  let topic = "room:nonblocking"
  pubsub.join(subscriber, topic) |> should.be_ok
  with_suspended_registry(scope, fn(_) {
    pubsub.subscribers(instance, topic)
    |> should.equal(Ok([process.self()]))
    pubsub.subscriber_count(instance, topic) |> should.equal(Ok(1))
    pubsub.broadcast(instance, topic, "global", "payload") |> should.be_ok
    pubsub.local_broadcast(instance, topic, "local", "payload") |> should.be_ok
    drain_messages(scope, topic, "global", "payload", pubsub.System)
    |> should.equal(1)
    drain_messages(scope, topic, "local", "payload", pubsub.System)
    |> should.equal(1)
  })
  pubsub.leave(subscriber, topic) |> should.be_ok
}

pub fn queries_reject_unreconciled_replacement_pg_test() -> Nil {
  use <- unitest.tag("serial")
  let scope = atom.create("test_pubsub_generation_queries")
  let instance =
    pubsub.start(pubsub.config_with_scope(atom.to_string(scope)))
    |> should.be_ok
  let subscriber = pubsub.subscriber(instance)
  let topic = "room:unreconciled"
  pubsub.join(subscriber, topic) |> should.be_ok
  with_unreconciled_scope(scope, fn() {
    pubsub.subscribers(instance, topic)
    |> should.equal(Error(pubsub.ScopeRecovering))
    pubsub.subscriber_count(instance, topic)
    |> should.equal(Error(pubsub.ScopeRecovering))
    pubsub.broadcast(instance, topic, "global", "lost")
    |> should.equal(Error(pubsub.ScopeRecovering))
    pubsub.local_broadcast(instance, topic, "local", "lost")
    |> should.equal(Error(pubsub.ScopeRecovering))
    pubsub.broadcast_from(instance, process.self(), topic, "from", "lost")
    |> should.equal(Error(pubsub.ScopeRecovering))
    pubsub.local_broadcast_from(instance, process.self(), topic, "from", "lost")
    |> should.equal(Error(pubsub.ScopeRecovering))
    pubsub.broadcast_from_socket(
      instance,
      process.self(),
      "socket",
      topic,
      "socket",
      "lost",
    )
    |> should.equal(Error(pubsub.ScopeRecovering))
  })
  test_helper.wait_until(
    fn() { pubsub.subscribers(instance, topic) == Ok([process.self()]) },
    5000,
    10,
  )
  pubsub.broadcast(instance, topic, "replayed", "payload") |> should.be_ok
  drain_messages(scope, topic, "replayed", "payload", pubsub.System)
  |> should.equal(1)
  pubsub.leave(subscriber, topic) |> should.be_ok
}

pub fn startup_conflict_returns_original_failure_test() -> Nil {
  let scope = "test_pubsub_typed_startup_conflict"
  with_unmanaged_scope(atom.create(scope), fn() {
    let assert Error(pubsub.StartupFailed(reason)) =
      pubsub.start(pubsub.config_with_scope(scope))
    error.describe_operation_failure(reason)
    |> string.contains("already_started")
    |> should.be_true
  })
  let _: pubsub.Pubsub(String) =
    pubsub.start(pubsub.config_with_scope(scope)) |> should.be_ok
  Nil
}

pub fn native_operation_failure_diagnostics_are_bounded_test() -> Nil {
  let failure = operation_failure("large")
  { string.length(error.describe_operation_failure(failure)) <= 512 }
  |> should.be_true
  error.describe_operation_failure(operation_failure("unicode"))
  |> string.contains("café")
  |> should.be_true
  pubsub.describe_error(pubsub.PgUnavailable(failure))
  |> string.contains("native_failure")
  |> should.be_true
}

pub fn membership_call_preserves_down_reason_and_cleans_up_test() -> Nil {
  let monitors = test_helper.monitor_count(process.self())
  let messages = test_helper.mailbox_length(process.self())
  let assert Error(error.CallDown(reason)) =
    membership_call(call_target("down"), 1000, fn(reply) { reply })
  pubsub.describe_error(pubsub.MembershipCallFailed(error.CallDown(reason)))
  |> should.equal(
    "PubSub membership call failed: actor exited: abnormal: {test_call_failure,42,<<\"original\">>}",
  )
  test_helper.monitor_count(process.self()) |> should.equal(monitors)
  test_helper.mailbox_length(process.self()) |> should.equal(messages)
  membership_call(call_target("success"), 1000, fn(reply) { reply })
  |> should.equal(Ok(Nil))
  test_helper.monitor_count(process.self()) |> should.equal(monitors)
  test_helper.mailbox_length(process.self()) |> should.equal(messages)
}

pub fn nonlocal_leave_does_not_restart_registry_test() -> Nil {
  use <- unitest.tag("serial")
  nonlocal_leave_preserves_registry(atom.create("test_pubsub_nonlocal_leave"))
  |> should.be_true
}

pub fn pubsub_membership_ready_cost_is_bounded_test() -> Nil {
  let reductions =
    healthy_ready_reductions(
      atom.create("test_pubsub_membership_ready_cost"),
      4096,
    )
  { reductions < 2000 } |> should.be_true
}

pub fn pubsub_membership_timeout_cleans_up_call_state_test() -> Nil {
  timeout_call_cleans_up(atom.create("test_pubsub_membership_timeout"))
  |> should.be_true
}

pub fn pubsub_scope_recovery_restores_live_memberships_test() -> Nil {
  use <- unitest.tag("serial")
  let scope = atom.create("test_pubsub_scope_recovery")
  let config = pubsub.config_with_scope(atom.to_string(scope))
  let started = process.new_subject()
  let starter =
    process.spawn(fn() {
      process.send(started, pubsub.start(config) |> should.be_ok)
    })
  let monitor = process.monitor(starter)
  let assert Ok(instance) = process.receive(started, 5000)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  let other_handle = pubsub.start(config) |> should.be_ok
  let first = pubsub.subscriber(instance)
  let second = pubsub.subscriber(other_handle)
  let isolated_scope = atom.create("test_pubsub_scope_recovery_isolated")
  let isolated =
    pubsub.start(pubsub.config_with_scope(atom.to_string(isolated_scope)))
    |> should.be_ok
  let isolated_subscriber = pubsub.subscriber(isolated)
  let isolated_pid = scope_pid(isolated_scope)
  let topic = "room:recovery"
  pubsub.join(first, topic) |> should.be_ok
  pubsub.join(second, topic) |> should.be_ok
  pubsub.join(first, "room:other") |> should.be_ok
  pubsub.join(isolated_subscriber, topic) |> should.be_ok

  list.each(list.repeat(Nil, 2), fn(_) {
    let old_pid = kill_scope(scope)
    test_helper.wait_until(
      fn() {
        recovered(scope, old_pid, topic, 1)
        && pubsub.subscribers(other_handle, topic) == Ok([process.self()])
        && pubsub.subscriber_count(instance, "room:other") == Ok(1)
      },
      5000,
      10,
    )
    pubsub.join(second, topic) |> should.be_ok
    pubsub.broadcast(other_handle, topic, "recovered", "payload")
    |> should.be_ok
    pubsub.local_broadcast(instance, "room:other", "recovered", "payload")
    |> should.be_ok
    pubsub.broadcast(isolated, topic, "isolated", "payload") |> should.be_ok
    drain_messages(scope, topic, "recovered", "payload", pubsub.System)
    |> should.equal(1)
    drain_messages(scope, "room:other", "recovered", "payload", pubsub.System)
    |> should.equal(1)
    drain_messages(isolated_scope, topic, "isolated", "payload", pubsub.System)
    |> should.equal(1)
    scope_pid(isolated_scope) |> should.equal(isolated_pid)
  })

  let delivered = process.new_subject()
  let new_owner =
    process.spawn(fn() {
      let subscriber = pubsub.subscriber(pubsub.start(config) |> should.be_ok)
      pubsub.join(subscriber, topic) |> should.be_ok
      pubsub.broadcast(instance, topic, "new_owner", "payload") |> should.be_ok
      let received =
        drain_messages(scope, topic, "new_owner", "payload", pubsub.System)
      process.send(delivered, received)
    })
  let monitor = process.monitor(new_owner)
  process.receive(delivered, 5000) |> should.equal(Ok(1))
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  drain_messages(scope, topic, "new_owner", "payload", pubsub.System)
  |> should.equal(1)
  let old_pid = kill_scope(scope)
  test_helper.wait_until(fn() { recovered(scope, old_pid, topic, 1) }, 5000, 10)
  pubsub.leave(second, topic) |> should.be_ok
  pubsub.leave(first, topic) |> should.be_ok
  let old_pid = kill_scope(scope)
  test_helper.wait_until(
    fn() {
      recovered(scope, old_pid, "room:other", 1)
      && pubsub.subscriber_count(instance, "room:other") == Ok(1)
      && pubsub.subscriber_count(instance, topic) == Ok(0)
    },
    5000,
    10,
  )
  pubsub.leave(first, "room:other") |> should.be_ok
  pubsub.leave(isolated_subscriber, topic) |> should.be_ok
}

pub fn pubsub_scope_recovery_rejects_unmanaged_scope_test() -> Nil {
  unmanaged_scope_rejected(atom.create("test_pubsub_unmanaged_scope"))
  |> should.be_true
}

pub fn pubsub_scope_recovery_serialises_outage_joins_and_leaves_test() -> Nil {
  use <- unitest.tag("serial")
  let scope = atom.create("test_pubsub_gated_recovery")
  let config = pubsub.config_with_scope(atom.to_string(scope))
  let instance = pubsub.start(config) |> should.be_ok
  let subscriber = pubsub.subscriber(instance)
  let other = pubsub.subscriber(pubsub.start(config) |> should.be_ok)
  pubsub.join(subscriber, "room:leave") |> should.be_ok
  pubsub.join(subscriber, "room:keep") |> should.be_ok
  let old_pid =
    during_outage(scope, fn() {
      pubsub.leave(subscriber, "room:leave")
      |> should.equal(Error(pubsub.ScopeRecovering))
      pubsub.join(other, "room:new")
      |> should.equal(Error(pubsub.ScopeRecovering))
      pubsub.join(other, "room:new")
      |> should.equal(Error(pubsub.ScopeRecovering))
      pubsub.broadcast(instance, "room:keep", "lost", "payload")
      |> should.equal(Error(pubsub.ScopeRecovering))
      pubsub.subscribers(instance, "room:keep")
      |> should.equal(Error(pubsub.ScopeRecovering))
      drain_messages(scope, "room:keep", "lost", "payload", pubsub.System)
      |> should.equal(0)
    })
  test_helper.wait_until(
    fn() {
      recovered(scope, old_pid, "room:new", 1)
      && pubsub.subscriber_count(instance, "room:new") == Ok(1)
      && pubsub.subscriber_count(instance, "room:keep") == Ok(1)
      && pubsub.subscriber_count(instance, "room:leave") == Ok(0)
    },
    5000,
    10,
  )
  pubsub.broadcast(instance, "room:new", "after_outage", "payload")
  |> should.be_ok
  drain_messages(scope, "room:new", "after_outage", "payload", pubsub.System)
  |> should.equal(1)
  drain_messages(scope, "room:keep", "lost", "payload", pubsub.System)
  |> should.equal(0)
  pubsub.leave(subscriber, "room:keep") |> should.be_ok
  pubsub.leave(other, "room:new") |> should.be_ok
}

pub fn pubsub_scope_recovery_invalidates_handles_after_registry_loss_test() -> Nil {
  use <- unitest.tag("serial")
  let scope = atom.create("test_pubsub_registry_loss")
  let config = pubsub.config_with_scope(atom.to_string(scope))
  let instance = pubsub.start(config) |> should.be_ok
  let subscriber = pubsub.subscriber(instance)
  pubsub.join(subscriber, "room:old") |> should.be_ok
  let old_pid = scope_pid(scope)
  kill_registry(scope)
  let unavailable = pubsub.MembershipCallFailed(error.CallUnavailable)
  pubsub.broadcast(instance, "room:old", "event", "payload")
  |> should.equal(Error(unavailable))
  test_helper.wait_until(
    fn() { recovered(scope, old_pid, "room:old", 0) },
    5000,
    10,
  )
  let replacement = pubsub.start(config) |> should.be_ok
  let new_subscriber = pubsub.subscriber(replacement)
  pubsub.join(new_subscriber, "room:new") |> should.be_ok
  pubsub.broadcast(replacement, "room:new", "fresh_handle", "payload")
  |> should.be_ok
  drain_messages(scope, "room:new", "fresh_handle", "payload", pubsub.System)
  |> should.equal(1)
  pubsub.leave(new_subscriber, "room:new") |> should.be_ok
  pubsub.join(subscriber, "room:new") |> should.equal(Error(unavailable))
  pubsub.leave(subscriber, "room:old") |> should.equal(Error(unavailable))
  pubsub.subscribers(instance, "room:old") |> should.equal(Error(unavailable))
  pubsub.subscriber_count(instance, "room:old")
  |> should.equal(Error(unavailable))
  pubsub.local_broadcast(instance, "room:old", "event", "payload")
  |> should.equal(Error(unavailable))
}

pub fn presence_recovers_after_pubsub_registry_loss_test() -> Nil {
  use <- unitest.tag("serial")
  use <- test_helper.with_isolated_caller(15_000)
  let scope = atom.create("test_presence_pubsub_registry_loss")
  let config = pubsub.config_with_scope(atom.to_string(scope))
  let old_pubsub: pubsub.Pubsub(presence.SyncPayload) =
    pubsub.start(config) |> should.be_ok
  let #(tracker, spec) =
    presence.default_config("registry-recovery-local")
    |> presence.with_pubsub(config)
    |> presence.with_broadcast_interval(30)
    |> presence.supervised
  let #(peer, peer_spec) =
    presence.default_config("registry-recovery-peer")
    |> presence.with_pubsub(config)
    |> presence.with_broadcast_interval(30)
    |> presence.supervised
  let root =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(spec)
    |> static_supervisor.add(peer_spec)
    |> static_supervisor.start
    |> should.be_ok
  let old_pid = process.subject_owner(presence.subject(tracker)) |> should.be_ok
  let old_peer = process.subject_owner(presence.subject(peer)) |> should.be_ok
  let old_ref =
    presence.track(tracker, "room:recovery", "before", "before", json.null())
    |> should.be_ok
  await_presence_keys(peer, ["before"])

  kill_registry(scope)
  test_helper.wait_until(
    fn() {
      case
        process.subject_owner(presence.subject(tracker)),
        process.subject_owner(presence.subject(peer))
      {
        Ok(pid), Ok(peer_pid) ->
          pid != old_pid
          && peer_pid != old_peer
          && process.is_alive(pid)
          && process.is_alive(peer_pid)
        _, _ -> False
      }
    },
    5000,
    10,
  )
  process.is_alive(root.pid) |> should.be_true
  process.is_alive(old_pid) |> should.be_false
  process.is_alive(old_peer) |> should.be_false
  let unavailable = pubsub.MembershipCallFailed(error.CallUnavailable)
  pubsub.subscribers(old_pubsub, "beryl:presence:sync")
  |> should.equal(Error(unavailable))
  pubsub.join(pubsub.subscriber(old_pubsub), "beryl:presence:sync")
  |> should.equal(Error(unavailable))
  await_presence_keys(tracker, [])
  await_presence_keys(peer, [])
  // Restart discards refs; removing one remains an idempotent success.
  presence.untrack(tracker, old_ref) |> should.equal(Ok(Nil))

  let local_ref =
    presence.track(tracker, "room:recovery", "local", "local", json.null())
    |> should.be_ok
  let peer_ref =
    presence.track(peer, "room:recovery", "peer", "peer", json.null())
    |> should.be_ok
  list.each([tracker, peer], fn(tracker) {
    await_presence_keys(tracker, ["local", "peer"])
  })
  presence.untrack(tracker, local_ref) |> should.equal(Ok(Nil))
  presence.untrack(peer, peer_ref) |> should.equal(Ok(Nil))
  list.each([tracker, peer], fn(tracker) { await_presence_keys(tracker, []) })
  pubsub.subscriber_count(old_pubsub, "beryl:presence:sync")
  |> should.equal(Error(unavailable))
  process.is_alive(root.pid) |> should.be_true

  // Stop the linked fixture before returning and consume only its monitor.
  let monitor = process.monitor(root.pid)
  process.unlink(root.pid)
  process.send_abnormal_exit(root.pid, atom.create("shutdown"))
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down })
  |> process.selector_receive(1000)
  |> should.be_ok
  process.demonitor_process(monitor)
  test_helper.wait_until(
    fn() {
      process.subject_owner(presence.subject(tracker)) == Error(Nil)
      && process.subject_owner(presence.subject(peer)) == Error(Nil)
    },
    1000,
    10,
  )
  test_helper.mailbox_length(process.self()) |> should.equal(0)
}

fn await_presence_keys(tracker: presence.Presence, keys: List(String)) -> Nil {
  test_helper.wait_until(
    fn() {
      case presence.list(tracker, "room:recovery") {
        Ok(entries) -> {
          let actual =
            entries
            |> list.map(fn(entry) { entry.key })
            |> list.sort(string.compare)
          actual == keys
        }
        Error(_) -> False
      }
    },
    5000,
    10,
  )
}

pub fn pubsub_pending_fixture_cleans_up_caller_exit_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  pending_fixture_caller_exit_cleans_up(atom.create(
    "test_pubsub_pending_fixture_caller_exit",
  ))
}

pub fn pubsub_scope_recovery_concurrent_starts_share_membership_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_concurrent_start")
  let handles = process.new_subject()
  run_concurrently(list.repeat(
    fn() { process.send(handles, pubsub.start(config) |> should.be_ok) },
    16,
  ))
  let instances =
    list.map(list.repeat(Nil, 16), fn(_) {
      let assert Ok(instance) = process.receive(handles, 5000)
      instance
    })
  let assert [instance, ..] = instances
  list.each(instances, fn(handle) {
    pubsub.join(pubsub.subscriber(handle), "room:shared") |> should.be_ok
  })
  pubsub.subscribers(instance, "room:shared")
  |> should.equal(Ok([process.self()]))
  pubsub.leave(pubsub.subscriber(instance), "room:shared") |> should.be_ok
}

pub fn pubsub_repeated_joins_are_idempotent_test() -> Nil {
  let scope = atom.create("test_pubsub_repeated_joins")
  let config = pubsub.config_with_scope(atom.to_string(scope))
  let instance = pubsub.start(config) |> should.be_ok
  let first = pubsub.subscriber(instance)
  let second = pubsub.subscriber(pubsub.start(config) |> should.be_ok)
  let topic = "room:repeated"
  pubsub.join(first, topic) |> should.be_ok
  pubsub.join(first, topic) |> should.be_ok
  pubsub.join(second, topic) |> should.be_ok
  pubsub.join(second, topic) |> should.be_ok
  let count = pubsub.subscriber_count(instance, topic) |> should.be_ok
  let members = pubsub.subscribers(instance, topic) |> should.be_ok

  let sender = process.spawn(fn() { Nil })
  pubsub.broadcast(instance, topic, "broadcast", "payload") |> should.be_ok
  pubsub.local_broadcast(instance, topic, "local", "payload") |> should.be_ok
  pubsub.broadcast_from(instance, sender, topic, "from", "payload")
  |> should.be_ok
  pubsub.broadcast_from_socket(
    instance,
    sender,
    "socket",
    topic,
    "from_socket",
    "payload",
  )
  |> should.be_ok
  let deliveries = [
    drain_messages(scope, topic, "broadcast", "payload", pubsub.System),
    drain_messages(scope, topic, "local", "payload", pubsub.System),
    drain_messages(scope, topic, "from", "payload", pubsub.FromPid(sender)),
    drain_messages(
      scope,
      topic,
      "from_socket",
      "payload",
      pubsub.FromSocket(sender, "socket"),
    ),
  ]

  pubsub.leave(second, topic) |> should.be_ok
  let after_leave = pubsub.subscriber_count(instance, topic) |> should.be_ok
  pubsub.broadcast(instance, topic, "after_leave", "payload") |> should.be_ok
  let after_leave_deliveries =
    drain_messages(scope, topic, "after_leave", "payload", pubsub.System)
  pubsub.leave(first, topic) |> should.be_ok
  pubsub.leave(second, topic) |> should.be_ok
  pubsub.leave(first, topic) |> should.be_ok

  count |> should.equal(1)
  members |> should.equal([process.self()])
  deliveries |> should.equal([1, 1, 1, 1])
  after_leave |> should.equal(0)
  after_leave_deliveries |> should.equal(0)
  pubsub.subscriber_count(instance, topic) |> should.equal(Ok(0))
}

fn run_concurrently(operations: List(fn() -> Nil)) -> Nil {
  let ready = process.new_subject()
  let done = process.new_subject()
  list.each(operations, fn(operation) {
    let _worker =
      process.spawn(fn() {
        let start = process.new_subject()
        process.send(ready, start)
        let assert Ok(Nil) = process.receive(start, 5000)
        operation()
        process.send(done, Nil)
      })
  })
  let starts =
    list.map(operations, fn(_) {
      let assert Ok(start) = process.receive(ready, 5000)
      start
    })
  list.each(starts, process.send(_, Nil))
  list.each(operations, fn(_) {
    let assert Ok(Nil) = process.receive(done, 5000)
    Nil
  })
}

pub fn pubsub_concurrent_joins_are_idempotent_test() -> Nil {
  let scope = atom.create("test_pubsub_concurrent_joins")
  let config = pubsub.config_with_scope(atom.to_string(scope))
  let instance = pubsub.start(config) |> should.be_ok
  let first = pubsub.subscriber(instance)
  let second = pubsub.subscriber(pubsub.start(config) |> should.be_ok)
  let topic = "room:concurrent"
  let joins =
    [first, second]
    |> list.flat_map(fn(subscriber) {
      list.repeat(fn() { pubsub.join(subscriber, topic) |> should.be_ok }, 8)
    })

  list.each(list.repeat(Nil, 4), fn(_) {
    run_concurrently(joins)
    let count = pubsub.subscriber_count(instance, topic) |> should.be_ok
    pubsub.broadcast(instance, topic, "broadcast", "payload") |> should.be_ok
    let deliveries =
      drain_messages(scope, topic, "broadcast", "payload", pubsub.System)
    pubsub.leave(second, topic) |> should.be_ok
    let after_leave = pubsub.subscriber_count(instance, topic) |> should.be_ok
    pubsub.broadcast(instance, topic, "after_leave", "payload") |> should.be_ok
    let after_leave_deliveries =
      drain_messages(scope, topic, "after_leave", "payload", pubsub.System)
    run_concurrently(list.repeat(
      fn() { pubsub.leave(first, topic) |> should.be_ok },
      16,
    ))

    count |> should.equal(1)
    deliveries |> should.equal(1)
    after_leave |> should.equal(0)
    after_leave_deliveries |> should.equal(0)
    pubsub.subscriber_count(instance, topic) |> should.equal(Ok(0))
  })
}

pub fn pubsub_repeated_leave_preserves_other_memberships_test() -> Nil {
  let scope = atom.create("test_pubsub_leave_isolation")
  let instance =
    pubsub.start(pubsub.config_with_scope(atom.to_string(scope)))
    |> should.be_ok
  let other_scope = atom.create("test_pubsub_leave_other_scope")
  let other_instance =
    pubsub.start(pubsub.config_with_scope(atom.to_string(other_scope)))
    |> should.be_ok
  let subscriber = pubsub.subscriber(instance)
  let other_subscriber = pubsub.subscriber(other_instance)
  let topic = "room:shared"
  let other_topic = "room:other"
  let ready = process.new_subject()
  let deliveries = process.new_subject()
  let _owner =
    process.spawn(fn() {
      let finish = process.new_subject()
      let subscriber = pubsub.subscriber(instance)
      pubsub.join(subscriber, topic) |> should.be_ok
      process.send(ready, finish)
      let assert Ok(Nil) = process.receive(finish, 5000)
      let received =
        drain_messages(scope, topic, "broadcast", "payload", pubsub.System)
      pubsub.leave(subscriber, topic) |> should.be_ok
      process.send(deliveries, received)
    })
  let assert Ok(finish) = process.receive(ready, 5000)
  pubsub.join(subscriber, topic) |> should.be_ok
  pubsub.join(subscriber, topic) |> should.be_ok
  pubsub.join(subscriber, other_topic) |> should.be_ok
  pubsub.join(other_subscriber, topic) |> should.be_ok
  pubsub.leave(subscriber, topic) |> should.be_ok
  let after_leave = pubsub.subscriber_count(instance, topic) |> should.be_ok
  pubsub.broadcast(instance, topic, "broadcast", "payload") |> should.be_ok
  let after_leave_deliveries =
    drain_messages(scope, topic, "broadcast", "payload", pubsub.System)
  pubsub.leave(subscriber, topic) |> should.be_ok
  pubsub.leave(subscriber, topic) |> should.be_ok
  let after_repeated_leave =
    pubsub.subscriber_count(instance, topic) |> should.be_ok
  let other_topic_count =
    pubsub.subscriber_count(instance, other_topic) |> should.be_ok
  let other_scope_count =
    pubsub.subscriber_count(other_instance, topic) |> should.be_ok
  pubsub.broadcast(instance, other_topic, "broadcast", "payload")
  |> should.be_ok
  pubsub.broadcast(other_instance, topic, "broadcast", "payload")
  |> should.be_ok
  let other_topic_deliveries =
    drain_messages(scope, other_topic, "broadcast", "payload", pubsub.System)
  let other_scope_deliveries =
    drain_messages(other_scope, topic, "broadcast", "payload", pubsub.System)
  process.send(finish, Nil)
  let assert Ok(owner_deliveries) = process.receive(deliveries, 5000)
  pubsub.leave(subscriber, other_topic) |> should.be_ok
  pubsub.leave(other_subscriber, topic) |> should.be_ok

  after_leave |> should.equal(1)
  after_leave_deliveries |> should.equal(0)
  after_repeated_leave |> should.equal(1)
  other_topic_count |> should.equal(1)
  other_scope_count |> should.equal(1)
  other_topic_deliveries |> should.equal(1)
  other_scope_deliveries |> should.equal(1)
  owner_deliveries |> should.equal(1)
  pubsub.subscriber_count(instance, topic) |> should.equal(Ok(0))
}

pub fn pubsub_reserved_scope_is_rejected_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let config = pubsub.config_with_scope("DOWN")
  pubsub.start(config) |> should.equal(Error(pubsub.ReservedScope("DOWN")))
  pubsub.start(config) |> should.equal(Error(pubsub.ReservedScope("DOWN")))
  pubsub.describe_error(pubsub.ReservedScope("DOWN"))
  |> should.equal("PubSub scope is reserved: DOWN")
  test_helper.mailbox_length(process.self()) |> should.equal(0)
}

pub fn pubsub_selecting_preserves_monitor_handlers_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let instance =
    pubsub.start(pubsub.config_with_scope("test_pubsub_monitor_handlers"))
    |> should.be_ok
  let subscriber = pubsub.subscriber(instance)
  let topic = "scope:monitor"
  pubsub.join(subscriber, topic) |> should.be_ok

  list.each([True, False], fn(monitor_first) {
    let worker = process.spawn(fn() { process.sleep_forever() })
    let monitor = process.monitor(worker)
    let selector = case monitor_first {
      True ->
        process.new_selector()
        |> process.select_monitors(Error)
        |> pubsub.selecting(subscriber, Ok)
      False ->
        process.new_selector()
        |> pubsub.selecting(subscriber, Ok)
        |> process.select_monitors(Error)
    }

    pubsub.broadcast(instance, topic, "event", "payload") |> should.be_ok
    process.selector_receive(selector, 1000)
    |> should.equal(
      Ok(Ok(pubsub.Message(topic, "event", "payload", pubsub.System))),
    )
    process.unlink(worker)
    process.kill(worker)
    let assert Ok(Error(process.ProcessDown(received_monitor, received_pid, _))) =
      process.selector_receive(selector, 1000)
    received_monitor |> should.equal(monitor)
    received_pid |> should.equal(worker)
    process.demonitor_process(monitor)
    process.selector_receive(selector, 0) |> should.equal(Error(Nil))
  })

  pubsub.leave(subscriber, topic) |> should.be_ok
  test_helper.mailbox_length(process.self()) |> should.equal(0)
}

pub fn pubsub_start_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_start")
  let _pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(config) |> should.be_ok
  should.be_true(True)
}

pub fn pubsub_start_default_config_test() -> Nil {
  let _pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(pubsub.default_config()) |> should.be_ok
  should.be_true(True)
}

pub fn pubsub_subscribe_and_count_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_sub")
  let pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(config) |> should.be_ok

  let subscriber = pubsub.subscriber(pubsub_instance)
  pubsub.join(subscriber, "room:lobby") |> should.be_ok
  pubsub.subscriber_count(pubsub_instance, "room:lobby") |> should.equal(Ok(1))

  // Cleanup
  pubsub.leave(subscriber, "room:lobby") |> should.be_ok
}

pub fn pubsub_unsubscribe_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_unsub")
  let pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(config) |> should.be_ok

  let subscriber = pubsub.subscriber(pubsub_instance)
  pubsub.join(subscriber, "room:lobby") |> should.be_ok
  pubsub.subscriber_count(pubsub_instance, "room:lobby") |> should.equal(Ok(1))

  pubsub.leave(subscriber, "room:lobby") |> should.be_ok
  pubsub.subscriber_count(pubsub_instance, "room:lobby") |> should.equal(Ok(0))
}

pub fn pubsub_subscribers_returns_pids_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_pids")
  let pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(config) |> should.be_ok

  let subscriber = pubsub.subscriber(pubsub_instance)
  pubsub.join(subscriber, "room:lobby") |> should.be_ok
  let subscribers =
    pubsub.subscribers(pubsub_instance, "room:lobby") |> should.be_ok
  should.equal(subscribers, [process.self()])

  // Cleanup
  pubsub.leave(subscriber, "room:lobby") |> should.be_ok
}

pub fn pubsub_broadcast_delivers_message_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_bcast")
  let pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(config) |> should.be_ok

  let subscriber = pubsub.subscriber(pubsub_instance)
  pubsub.join(subscriber, "room:lobby") |> should.be_ok

  pubsub.broadcast(pubsub_instance, "room:lobby", "new_msg", "hello")
  |> should.be_ok

  let selector =
    process.new_selector()
    |> pubsub.selecting(subscriber, fn(message) { message })

  let assert Ok(message) = process.selector_receive(from: selector, within: 100)
  let pubsub.Message(topic, event, payload, from) = message
  topic |> should.equal("room:lobby")
  event |> should.equal("new_msg")
  payload |> should.equal("hello")
  from |> should.equal(pubsub.System)

  // Cleanup
  pubsub.leave(subscriber, "room:lobby") |> should.be_ok
}

pub fn pubsub_broadcast_uses_scope_tagged_wire_shape_test() -> Nil {
  let scope = "test_pubsub_scoped_wire_shape"
  let config = pubsub.config_with_scope(scope)
  let pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(config) |> should.be_ok
  let topic = "wire:raw"
  let event = "shape"
  let payload = "four-fields"

  let subscriber = pubsub.subscriber(pubsub_instance)
  pubsub.join(subscriber, topic) |> should.be_ok
  pubsub.broadcast(pubsub_instance, topic, event, payload) |> should.be_ok

  is_scoped_wire_message(atom.create(scope), topic, event, payload, 100)
  |> should.be_true

  pubsub.leave(subscriber, topic) |> should.be_ok
}

pub fn pubsub_same_scope_handles_share_typed_delivery_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_same_scope_contract")
  let first: pubsub.Pubsub(String) = pubsub.start(config) |> should.be_ok
  let second: pubsub.Pubsub(String) = pubsub.start(config) |> should.be_ok
  let first_subscriber = pubsub.subscriber(first)
  let second_subscriber = pubsub.subscriber(second)
  let topic = "scope:shared-handles"
  pubsub.join(first_subscriber, topic) |> should.be_ok
  pubsub.join(second_subscriber, topic) |> should.be_ok

  let first_selector =
    process.new_selector()
    |> pubsub.selecting(first_subscriber, fn(message) { message })
  let second_selector =
    process.new_selector()
    |> pubsub.selecting(second_subscriber, fn(message) { message })

  pubsub.broadcast(first, topic, "first", "from first") |> should.be_ok
  process.selector_receive(second_selector, 100)
  |> should.equal(
    Ok(pubsub.Message(topic, "first", "from first", pubsub.System)),
  )
  pubsub.broadcast(second, topic, "second", "from second") |> should.be_ok
  process.selector_receive(first_selector, 100)
  |> should.equal(
    Ok(pubsub.Message(topic, "second", "from second", pubsub.System)),
  )
  process.selector_receive(first_selector, 0) |> should.equal(Error(Nil))
  pubsub.leave(second_subscriber, topic) |> should.be_ok
  pubsub.subscriber_count(first, topic) |> should.equal(Ok(0))
}

pub fn pubsub_selecting_ignores_malformed_outer_tuples_test() -> Nil {
  let scope = atom.create("test_pubsub_malformed_outer_tuples")
  let instance: pubsub.Pubsub(String) =
    pubsub.start(pubsub.config_with_scope(atom.to_string(scope)))
    |> should.be_ok
  let subscriber = pubsub.subscriber(instance)
  let topic = "scope:malformed"
  pubsub.join(subscriber, topic) |> should.be_ok
  let selector =
    process.new_selector()
    |> pubsub.selecting(subscriber, fn(message) { message })

  with_malformed_messages(scope, fn() {
    pubsub.broadcast(instance, topic, "valid", "still delivered")
    |> should.be_ok
    process.selector_receive(selector, 100)
    |> should.equal(
      Ok(pubsub.Message(topic, "valid", "still delivered", pubsub.System)),
    )
    process.selector_receive(selector, 0) |> should.equal(Error(Nil))
  })
  |> should.be_true
  pubsub.leave(subscriber, topic) |> should.be_ok
}

pub fn pubsub_selecting_discriminates_scopes_test() -> Nil {
  let text_pubsub: pubsub.Pubsub(String) =
    pubsub.start(pubsub.config_with_scope("test_pubsub_scope_text"))
    |> should.be_ok
  let number_pubsub: pubsub.Pubsub(Int) =
    pubsub.start(pubsub.config_with_scope("test_pubsub_scope_number"))
    |> should.be_ok
  let topic = "scope:shared-mailbox"
  let text_subscriber = pubsub.subscriber(text_pubsub)
  let number_subscriber = pubsub.subscriber(number_pubsub)
  pubsub.join(text_subscriber, topic) |> should.be_ok
  pubsub.join(number_subscriber, topic) |> should.be_ok

  pubsub.broadcast(number_pubsub, topic, "number", 42) |> should.be_ok
  pubsub.broadcast(text_pubsub, topic, "text", "correct scope") |> should.be_ok

  let text_selector =
    process.new_selector()
    |> pubsub.selecting(text_subscriber, fn(message) { message.payload })
  let assert Ok(text) =
    process.selector_receive(from: text_selector, within: 100)
  text |> should.equal("correct scope")

  let number_selector =
    process.new_selector()
    |> pubsub.selecting(number_subscriber, fn(message) { message.payload })
  let assert Ok(number) =
    process.selector_receive(from: number_selector, within: 100)
  number |> should.equal(42)

  pubsub.leave(text_subscriber, topic) |> should.be_ok
  pubsub.leave(number_subscriber, topic) |> should.be_ok
}

pub fn pubsub_broadcast_from_excludes_sender_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_bcast_from")
  let pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(config) |> should.be_ok

  let subscriber = pubsub.subscriber(pubsub_instance)
  pubsub.join(subscriber, "room:lobby") |> should.be_ok

  // Broadcast from self - should NOT receive it
  pubsub.broadcast_from(
    pubsub_instance,
    process.self(),
    "room:lobby",
    "typing",
    "",
  )
  |> should.be_ok

  let selector =
    process.new_selector()
    |> pubsub.selecting(subscriber, fn(message) { message })

  // Should time out since we excluded ourselves
  let result = process.selector_receive(from: selector, within: 50)
  should.be_error(result)

  // Cleanup
  pubsub.leave(subscriber, "room:lobby") |> should.be_ok
}

pub fn pubsub_no_subscribers_is_noop_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_nosubs")
  let pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(config) |> should.be_ok

  // Broadcast to topic with no subscribers - should not crash
  pubsub.broadcast(pubsub_instance, "room:empty", "event", "") |> should.be_ok
  pubsub.subscriber_count(pubsub_instance, "room:empty") |> should.equal(Ok(0))
}

pub fn pubsub_multiple_topics_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_multi")
  let pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(config) |> should.be_ok

  let subscriber = pubsub.subscriber(pubsub_instance)
  pubsub.join(subscriber, "room:lobby") |> should.be_ok
  pubsub.join(subscriber, "room:private") |> should.be_ok

  pubsub.subscriber_count(pubsub_instance, "room:lobby") |> should.equal(Ok(1))
  pubsub.subscriber_count(pubsub_instance, "room:private")
  |> should.equal(Ok(1))

  // Cleanup
  pubsub.leave(subscriber, "room:lobby") |> should.be_ok
  pubsub.leave(subscriber, "room:private") |> should.be_ok
}

pub fn pubsub_one_subscriber_receives_from_multiple_topics_test() -> Nil {
  let config = pubsub.config_with_scope("test_pubsub_multi_recv")
  let pubsub_instance: pubsub.Pubsub(String) =
    pubsub.start(config) |> should.be_ok

  // A single subscriber joined to two topics receives both topics' messages
  // through its one typed subject — no per-topic subject bookkeeping.
  let subscriber = pubsub.subscriber(pubsub_instance)
  pubsub.join(subscriber, "room:lobby") |> should.be_ok
  pubsub.join(subscriber, "room:private") |> should.be_ok

  let selector =
    process.new_selector()
    |> pubsub.selecting(subscriber, fn(message) { message })

  pubsub.broadcast(pubsub_instance, "room:lobby", "a", "one") |> should.be_ok
  pubsub.broadcast(pubsub_instance, "room:private", "b", "two") |> should.be_ok

  let assert Ok(first) = process.selector_receive(from: selector, within: 100)
  let assert Ok(second) = process.selector_receive(from: selector, within: 100)

  [first.topic, second.topic]
  |> should.equal(["room:lobby", "room:private"])
  [first.payload, second.payload]
  |> should.equal(["one", "two"])

  // Cleanup
  pubsub.leave(subscriber, "room:lobby") |> should.be_ok
  pubsub.leave(subscriber, "room:private") |> should.be_ok
}
