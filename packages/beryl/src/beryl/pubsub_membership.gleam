//// Authoritative local PubSub membership actor and `:pg` scope recovery
//// controller backing `beryl/pubsub`.
////
//// Monitors each local subscriber PID and the live `:pg` scope process. When
//// the `:pg` scope restarts, clears `pubsub_native.Readiness` (causing queries
//// to fail with `ScopeRecovering`), prunes exited owners, replays pending
//// leaves and missing topic memberships into the new `:pg` generation, and
//// republishes readiness only while that generation remains stable.
////
//// Also provides `Intent`, a single-owner ETS + atomic-flag protocol that
//// lets a high-frequency owner (such as the router runtime) publish desired
//// topic joins/leaves without blocking on synchronous `join`/`leave` calls.

import beryl/error
import beryl/internal
import beryl/log
import beryl/pubsub_native
import gleam/dict.{type Dict}
import gleam/erlang/atom
import gleam/erlang/process
import gleam/erlang/reference
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import rasa/atomic
import rasa/table

const call_timeout_ms = 5000

const recovery_delay_ms = 10

/// Single-owner desired-membership table and coalesced wake handle for
/// asynchronous `set_membership` reconciliation.
///
/// Writes publish a versioned `#(Reference, Bool)` row to `delta` before
/// updating `desired`, and consumers read `delta` before `desired` and
/// conditionally delete only matching version rows so concurrent producer
/// updates are never dropped.
pub opaque type Intent {
  Intent(
    desired: table.Table(String, Nil),
    owner: process.Pid,
    notify: atomic.Atomic,
    delta: table.Table(String, #(reference.Reference, Bool)),
  )
}

/// Allocates a new `Intent` owned by `process.self()`.
pub fn new_intent() -> Intent {
  Intent(
    desired: table.new() |> table.build,
    owner: process.self(),
    notify: atomic.new(),
    delta: table.new() |> table.with_access(table.Public) |> table.build,
  )
}

/// Records desired membership (`joined`) for `topic` in `intent`.
///
/// Must be called from `intent.owner`. Returns `Ok(True)` when the coalescing
/// `notify` flag transitioned `0 -> 1` (caller should send `SyncOwner`),
/// `Ok(False)` when a sync notification is already pending, or `Error(Nil)` on
/// owner mismatch or ETS error.
@internal
pub fn update_intent(
  intent: Intent,
  topic: String,
  joined: Bool,
) -> Result(Bool, Nil) {
  use _ <- result.try(case intent.owner == process.self() {
    True -> Ok(Nil)
    False -> Error(Nil)
  })
  // Publish before the authoritative write. A consumer must retain this
  // version if it reads desired membership before this producer commits.
  use _ <- result.try(
    table.insert(intent.delta, topic, #(reference.new(), joined)),
  )
  use _ <- result.try(case joined {
    True -> table.insert(intent.desired, topic, Nil)
    False -> table.delete(intent.desired, topic)
  })
  Ok(atomic.compare_exchange(intent.notify, 0, 1) == Ok(Nil))
}

/// Full-snapshot reconciliation read of `intent`: resets `notify`, snapshots
/// `delta` versions before reading `desired`, acknowledges matching delta rows,
/// and returns the complete list of desired topics.
@internal
pub fn take_intent(intent: Intent) -> Result(List(String), Nil) {
  // Reset before capture so a concurrent commit can queue another wake.
  atomic.put(intent.notify, 0)
  // Capture versions BEFORE desired membership. Never acknowledge a newer
  // version or an uncommitted edge that this snapshot does not contain.
  use entries <- result.try(table.to_list(intent.delta))
  use desired <- result.try(table.to_list(intent.desired))
  let topics = list.map(desired, fn(entry) { entry.0 })
  let snapshot = set.from_list(topics)
  use _ <- result.try(
    list.try_each(entries, fn(entry) {
      acknowledge_intent(intent, entry, set.contains(snapshot, entry.0))
    }),
  )
  use _ <- result.try(check_intent_storage(intent))
  Ok(topics)
}

/// Incremental reconciliation read of `intent`: resets `notify`, reads pending
/// `delta` entries, checks current `desired` membership for each topic,
/// acknowledges matching delta versions, and returns `#(topic, joined)` edges.
@internal
pub fn drain_intent(intent: Intent) -> Result(List(#(String, Bool)), Nil) {
  atomic.put(intent.notify, 0)
  use entries <- result.try(table.to_list(intent.delta))
  use changes <- result.try(
    list.try_map(entries, fn(entry) {
      use joined <- result.try(table.member(intent.desired, entry.0))
      use _ <- result.try(acknowledge_intent(intent, entry, joined))
      Ok(#(entry.0, joined))
    }),
  )
  use _ <- result.try(check_intent_storage(intent))
  Ok(changes)
}

fn check_intent_storage(intent: Intent) -> Result(Nil, Nil) {
  use _ <- result.try(table.size(intent.desired))
  use _ <- result.try(table.size(intent.delta))
  Ok(Nil)
}

fn acknowledge_intent(
  intent: Intent,
  entry: #(String, #(reference.Reference, Bool)),
  joined: Bool,
) -> Result(Nil, Nil) {
  let #(topic, #(version, published)) = entry
  case joined == published {
    True -> acknowledge_version(intent.delta, topic, version, joined)
    False -> Ok(Nil)
  }
}

// rasa 2.1 has no atomic conditional delete. Its Table is {table, Ref},
// NOT a raw ETS id. Delta rows are {Topic, {Reference, Bool}}.
@external(erlang, "beryl_pubsub_ffi", "acknowledge_membership_intent")
fn acknowledge_version(
  delta: table.Table(String, #(reference.Reference, Bool)),
  topic: String,
  version: reference.Reference,
  joined: Bool,
) -> Result(Nil, Nil)

/// Handle to a running membership registry actor and its shared `Readiness`
/// token for direct `:pg` member queries.
pub opaque type Registry {
  Registry(
    owner: process.Pid,
    subject: process.Subject(Message),
    readiness: pubsub_native.Readiness,
  )
}

/// Failure returned by registry operations (`ready`, `members`, `join`,
/// `leave`).
pub type RegistryError {
  /// Synchronous actor call failed (unavailable, timeout, or exited).
  CallFailed(error.CallError)
  /// The `:pg` scope is unavailable or currently replaying memberships.
  ScopeRecovering
  /// An underlying `:pg` operation failed.
  PgUnavailable(reason: pubsub_native.PgError)
  /// Caller attempted to join or leave a non-local PID.
  OwnerNotLocal
}

/// Internal message protocol handled by the membership registry actor.
pub opaque type Message {
  Ready(reply: process.Subject(Result(Nil, RegistryError)))
  Join(
    topic: String,
    owner: process.Pid,
    reply: Option(process.Subject(Result(Nil, RegistryError))),
  )
  Leave(
    topic: String,
    owner: process.Pid,
    reply: Option(process.Subject(Result(Nil, RegistryError))),
  )
  ProcessDown(process.Down)
  SyncOwner(owner: process.Pid, intent: Intent)
  Recover
}

type Owner {
  Owner(
    pid: process.Pid,
    monitor: process.Monitor,
    topics: Set(String),
    intent: Option(Intent),
  )
}

type PgGeneration {
  PgGeneration(pid: process.Pid, monitor: process.Monitor)
}

type State {
  State(
    scope: atom.Atom,
    registry: Registry,
    owners: Dict(process.Pid, Owner),
    pending_leaves: Set(#(process.Pid, String)),
    pg: Option(PgGeneration),
    retry: Option(process.Timer),
  )
}

@external(erlang, "beryl_ffi", "actor_call")
fn call(
  subject: process.Subject(Message),
  timeout_ms: Int,
  request: fn(process.Subject(reply)) -> Message,
) -> Result(reply, error.CallError)

fn call_operation(
  registry: Registry,
  request: fn(process.Subject(Result(reply, RegistryError))) -> Message,
) -> Result(reply, RegistryError) {
  use _ <- result.try(case pubsub_native.is_local_pid(pid(registry)) {
    True -> Ok(Nil)
    False -> Error(CallFailed(error.CallUnavailable))
  })
  call(registry.subject, call_timeout_ms, request)
  |> result.map_error(CallFailed)
  |> result.flatten
}

fn send(registry: Registry, message: Message) -> Bool {
  let subject = registry.subject
  case process.subject_owner(subject) {
    Ok(owner) ->
      case
        owner == registry.owner
        && pubsub_native.is_local_pid(owner)
        && process.is_alive(owner)
      {
        True -> {
          // The subject is bound to the captured PID, not a registered name.
          // Success means send acceptance, not delivery if the owner exits.
          process.send(subject, message)
          True
        }
        False -> False
      }
    Error(Nil) -> False
  }
}

/// Starts the membership registry actor for `:pg` scope `scope` and schedules
/// an immediate recovery attempt (10 ms retry interval while recovering).
pub fn start(
  scope: atom.Atom,
) -> Result(actor.Started(Registry), actor.StartError) {
  actor.new_with_initialiser(call_timeout_ms, fn(subject) {
    let owner = process.self()
    let registry =
      Registry(
        owner: owner,
        subject: subject,
        readiness: pubsub_native.new_readiness(),
      )
    schedule_recovery(State(
      scope: scope,
      registry: registry,
      owners: dict.new(),
      pending_leaves: set.new(),
      pg: None,
      retry: None,
    ))
    |> actor.initialised
    |> actor.selecting(selector(registry))
    |> actor.returning(registry)
    |> Ok
  })
  |> actor.on_message(handle_message)
  |> actor.start
}

/// Returns the local PID of the membership registry actor.
pub fn pid(registry: Registry) -> process.Pid {
  registry.owner
}

// nolint: unused_exports -- query compatibility adapter invoked from Erlang
/// Returns `True` if `registry` belongs to the local node and its actor PID
/// is alive.
pub fn is_alive(registry: Registry) -> Bool {
  let owner = pid(registry)
  pubsub_native.is_local_pid(owner) && process.is_alive(owner)
}

/// Synchronously ensures the `:pg` scope is attached, recovered, and marked
/// ready for `registry`.
pub fn ready(registry: Registry) -> Result(Nil, RegistryError) {
  call_operation(registry, Ready)
}

/// Reads current subscribers for `topic` in `scope` (`local_only` limits to
/// the local node) without routing through the registry mailbox, gated on
/// `registry.readiness`.
pub fn members(
  registry: Registry,
  scope: atom.Atom,
  topic: String,
  local_only: Bool,
) -> Result(List(process.Pid), RegistryError) {
  case local_only {
    True ->
      pubsub_native.get_local_members(
        scope,
        registry.readiness,
        pid(registry),
        topic,
      )
    False ->
      pubsub_native.get_members(scope, registry.readiness, pid(registry), topic)
  }
  |> result.map_error(fn(failure) {
    case failure {
      pubsub_native.RegistryUnavailable -> CallFailed(error.CallUnavailable)
      pubsub_native.ScopeRecovering -> ScopeRecovering
      pubsub_native.PgUnavailable(reason) -> PgUnavailable(reason)
    }
  })
}

/// Synchronously records `owner` as a member of `topic` and joins it to `:pg`
/// once (idempotent if already joined). Returns `Error(OwnerNotLocal)` for
/// remote PIDs.
pub fn join(
  registry: Registry,
  topic: String,
  owner: process.Pid,
) -> Result(Nil, RegistryError) {
  call_operation(registry, fn(reply) {
    Join(topic:, owner:, reply: Some(reply))
  })
}

/// Synchronously removes `owner` from `topic` in both the registry and `:pg`.
/// If `:pg` is temporarily unavailable, records a pending leave to replay on
/// recovery.
pub fn leave(
  registry: Registry,
  topic: String,
  owner: process.Pid,
) -> Result(Nil, RegistryError) {
  call_operation(registry, fn(reply) {
    Leave(topic:, owner:, reply: Some(reply))
  })
}

/// Asynchronously updates `intent` for `topic` (`joined`) from `intent.owner`
/// and sends a coalesced `SyncOwner` notification to `registry` when needed.
pub fn set_membership(
  registry: Registry,
  intent: Intent,
  topic: String,
  joined: Bool,
) -> Result(Nil, Nil) {
  use _ <- result.try(case is_alive(registry) {
    True -> Ok(Nil)
    False -> Error(Nil)
  })
  use notify <- result.try(update_intent(intent, topic, joined))
  case notify {
    False -> Ok(Nil)
    True ->
      case send(registry, SyncOwner(process.self(), intent)) {
        True -> Ok(Nil)
        False -> Error(Nil)
      }
  }
}

fn selector(registry: Registry) -> process.Selector(Message) {
  process.new_selector()
  |> process.select(registry.subject)
  |> process.select_monitors(ProcessDown)
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    Ready(reply) ->
      reply_with(Some(reply), synchronise(state, fn(_) { Ok(Nil) }))
    Join(topic, owner, reply) -> handle_join(state, topic, owner, reply)
    Leave(topic, owner, reply) -> handle_leave(state, topic, owner, reply)
    SyncOwner(owner, intent) -> sync_owner(state, owner, intent)
    Recover -> {
      let state = State(..state, retry: None)
      let #(_, state) = synchronise(state, fn(_) { Ok(Nil) })
      actor.continue(state)
    }
    ProcessDown(process.ProcessDown(monitor, pid, _)) ->
      handle_process_down(state, monitor, pid)
    ProcessDown(process.PortDown(_, _, _)) -> actor.continue(state)
  }
}

fn handle_leave(
  state: State,
  topic: String,
  owner: process.Pid,
  reply: Option(process.Subject(Result(Nil, RegistryError))),
) -> actor.Next(State, Message) {
  case pubsub_native.is_local_pid(owner) {
    False -> reply_with(reply, #(Error(OwnerNotLocal), state))
    True -> reply_with(reply, leave_local(state, topic, owner))
  }
}

fn leave_local(
  state: State,
  topic: String,
  owner: process.Pid,
) -> #(Result(Nil, RegistryError), State) {
  let state = remove_topic(state, topic, owner)
  let pending = set.insert(state.pending_leaves, #(owner, topic))
  let #(outcome, state) =
    synchronise(State(..state, pending_leaves: pending), fn(state) {
      pubsub_native.try_leave(state.scope, topic, owner)
      |> result.map_error(PgUnavailable)
    })
  let state = case result.is_ok(outcome) {
    True ->
      State(
        ..state,
        pending_leaves: set.delete(state.pending_leaves, #(owner, topic)),
      )
    False -> state
  }
  #(outcome, state)
}

fn sync_owner(
  state: State,
  owner: process.Pid,
  intent: Intent,
) -> actor.Next(State, Message) {
  case dict.get(state.owners, owner) {
    Ok(value) if value.intent == Some(intent) ->
      case drain_intent(intent) {
        Error(Nil) -> actor.continue(state)
        Ok(changes) -> sync_changes(state, owner, intent, value.topics, changes)
      }
    Ok(_) | Error(Nil) ->
      case take_intent(intent) {
        Error(Nil) -> actor.continue(state)
        Ok(topics) -> sync_topics(state, owner, intent, set.from_list(topics))
      }
  }
}

fn sync_changes(
  state: State,
  owner: process.Pid,
  intent: Intent,
  previous: Set(String),
  changes: List(#(String, Bool)),
) -> actor.Next(State, Message) {
  let #(desired, removed, added) =
    list.fold(changes, #(previous, set.new(), set.new()), fn(acc, change) {
      let #(desired, removed, added) = acc
      let #(topic, joined) = change
      case joined, set.contains(desired, topic) {
        True, False -> #(
          set.insert(desired, topic),
          removed,
          set.insert(added, topic),
        )
        False, True -> #(
          set.delete(desired, topic),
          set.insert(removed, topic),
          added,
        )
        _, _ -> acc
      }
    })
  let pending =
    list.fold(changes, state.pending_leaves, fn(pending, change) {
      case change.1 {
        True -> set.delete(pending, #(owner, change.0))
        False -> pending
      }
    })
  apply_topics(
    State(..state, pending_leaves: pending),
    owner,
    intent,
    desired,
    removed,
    added,
  )
}

fn sync_topics(
  state: State,
  owner: process.Pid,
  intent: Intent,
  desired: Set(String),
) -> actor.Next(State, Message) {
  let previous = case dict.get(state.owners, owner) {
    Ok(value) -> value.topics
    Error(Nil) -> set.new()
  }
  let removed = set.difference(previous, desired)
  let added = set.difference(desired, previous)
  let pending = case set.is_empty(state.pending_leaves) {
    True -> state.pending_leaves
    False ->
      set.fold(desired, state.pending_leaves, fn(pending, topic) {
        set.delete(pending, #(owner, topic))
      })
  }
  apply_topics(
    State(..state, pending_leaves: pending),
    owner,
    intent,
    desired,
    removed,
    added,
  )
}

fn apply_topics(
  state: State,
  owner: process.Pid,
  intent: Intent,
  desired: Set(String),
  removed: Set(String),
  added: Set(String),
) -> actor.Next(State, Message) {
  let state = case dict.get(state.owners, owner), set.is_empty(desired) {
    Ok(value), True -> {
      process.demonitor_process(value.monitor)
      State(..state, owners: dict.delete(state.owners, owner))
    }
    Error(Nil), True -> state
    Ok(value), False ->
      State(
        ..state,
        owners: dict.insert(
          state.owners,
          owner,
          Owner(..value, topics: desired, intent: Some(intent)),
        ),
      )
    Error(Nil), False ->
      State(
        ..state,
        owners: dict.insert(
          state.owners,
          owner,
          Owner(owner, process.monitor(owner), desired, Some(intent)),
        ),
      )
  }
  let pending =
    set.fold(removed, state.pending_leaves, fn(pending, topic) {
      set.insert(pending, #(owner, topic))
    })
  let #(outcome, state) =
    synchronise(State(..state, pending_leaves: pending), fn(state) {
      use _ <- result.try(
        removed
        |> set.to_list
        |> list.try_each(fn(topic) {
          pubsub_native.try_leave(state.scope, topic, owner)
          |> result.map_error(PgUnavailable)
        }),
      )
      added
      |> set.to_list
      |> list.try_each(fn(topic) { join_once(state.scope, topic, owner) })
    })
  let state = case result.is_ok(outcome) {
    True ->
      State(
        ..state,
        pending_leaves: set.fold(
          removed,
          state.pending_leaves,
          fn(pending, topic) { set.delete(pending, #(owner, topic)) },
        ),
      )
    False -> state
  }
  reply_with(None, #(outcome, state))
}

fn handle_join(
  state: State,
  topic: String,
  owner: process.Pid,
  reply: Option(process.Subject(Result(Nil, RegistryError))),
) -> actor.Next(State, Message) {
  case pubsub_native.is_local_pid(owner) {
    False -> {
      reply_with(reply, #(Error(OwnerNotLocal), state))
    }
    True -> {
      let state =
        add_owner(
          State(
            ..state,
            pending_leaves: set.delete(state.pending_leaves, #(owner, topic)),
          ),
          topic,
          owner,
        )
      reply_with(
        reply,
        synchronise(state, fn(state) { join_once(state.scope, topic, owner) }),
      )
    }
  }
}

fn reply_with(
  reply: Option(process.Subject(Result(Nil, RegistryError))),
  outcome: #(Result(Nil, RegistryError), State),
) -> actor.Next(State, Message) {
  let #(result, state) = outcome
  case reply, result {
    Some(reply), _ -> process.send(reply, result)
    None, Ok(Nil) -> Nil
    None, Error(error) ->
      internal.logger("beryl.pubsub")
      |> log.warn("PubSub membership reconciliation deferred", [
        #("reason", describe_error(error)),
      ])
  }
  actor.continue(state)
}

fn describe_error(error: RegistryError) -> String {
  case error {
    CallFailed(reason) -> error.describe_call_error(reason)
    ScopeRecovering -> "scope recovering"
    PgUnavailable(_) -> "pg unavailable"
    OwnerNotLocal -> "owner is not local"
  }
}

fn handle_process_down(
  state: State,
  monitor: process.Monitor,
  pid: process.Pid,
) -> actor.Next(State, Message) {
  case state.pg {
    Some(PgGeneration(pid: current_pid, monitor: current_monitor))
      if pid == current_pid && monitor == current_monitor
    ->
      state
      |> forget_pg
      |> schedule_recovery
      |> actor.continue
    Some(_) | None -> remove_down_owner(state, monitor, pid) |> actor.continue
  }
}

fn add_owner(state: State, topic: String, pid: process.Pid) -> State {
  case dict.get(state.owners, pid) {
    Ok(owner) -> {
      // Only changed direct membership requires full intent reconciliation.
      let intent = case set.contains(owner.topics, topic) {
        True -> owner.intent
        False -> None
      }
      let updated =
        Owner(..owner, topics: set.insert(owner.topics, topic), intent: intent)
      State(..state, owners: dict.insert(state.owners, pid, updated))
    }
    Error(Nil) -> {
      let owner =
        Owner(
          pid: pid,
          monitor: process.monitor(pid),
          topics: set.from_list([topic]),
          intent: None,
        )
      State(..state, owners: dict.insert(state.owners, pid, owner))
    }
  }
}

fn remove_topic(state: State, topic: String, pid: process.Pid) -> State {
  case dict.get(state.owners, pid) {
    Error(Nil) -> state
    Ok(owner) -> {
      let intent = case set.contains(owner.topics, topic) {
        True -> None
        False -> owner.intent
      }
      let topics = set.delete(owner.topics, topic)
      case set.is_empty(topics) {
        False ->
          State(
            ..state,
            owners: dict.insert(
              state.owners,
              pid,
              Owner(..owner, topics: topics, intent: intent),
            ),
          )
        True -> {
          process.demonitor_process(owner.monitor)
          State(..state, owners: dict.delete(state.owners, pid))
        }
      }
    }
  }
}

fn remove_down_owner(
  state: State,
  monitor: process.Monitor,
  pid: process.Pid,
) -> State {
  case dict.get(state.owners, pid) {
    Ok(Owner(monitor: current, ..)) if current == monitor ->
      State(
        ..state,
        owners: dict.delete(state.owners, pid),
        pending_leaves: state.pending_leaves
          |> set.filter(fn(entry) { entry.0 != pid }),
      )
    Ok(_) | Error(Nil) -> state
  }
}

fn synchronise(
  state: State,
  operation: fn(State) -> Result(Nil, RegistryError),
) -> #(Result(Nil, RegistryError), State) {
  case pubsub_native.registered_scope(state.scope) {
    Error(Nil) ->
      // No live generation can retain a membership that needs removal.
      unavailable(State(..state, pending_leaves: set.new()), ScopeRecovering)
    Ok(pg_pid) -> synchronise_registered(state, pg_pid, operation)
  }
}

fn synchronise_registered(
  state: State,
  pg_pid: process.Pid,
  operation: fn(State) -> Result(Nil, RegistryError),
) -> #(Result(Nil, RegistryError), State) {
  case recover_generation(state, pg_pid) {
    Error(error) -> unavailable(state, error)
    Ok(state) -> run_synchronised(state, pg_pid, operation)
  }
}

fn recover_generation(
  state: State,
  pg_pid: process.Pid,
) -> Result(State, RegistryError) {
  case state.pg {
    Some(PgGeneration(pid: current_pid, ..)) if current_pid == pg_pid ->
      Ok(state)
    Some(_) | None -> state |> forget_pg |> prune_dead_owners |> replay(pg_pid)
  }
}

fn run_synchronised(
  state: State,
  pg_pid: process.Pid,
  operation: fn(State) -> Result(Nil, RegistryError),
) -> #(Result(Nil, RegistryError), State) {
  case stable_scope(state.scope, pg_pid) {
    False -> unavailable(state, ScopeRecovering)
    True -> {
      let state = watch_pg(state, pg_pid)
      finish_operation(state, pg_pid, operation(state))
    }
  }
}

fn finish_operation(
  state: State,
  pg_pid: process.Pid,
  result: Result(Nil, RegistryError),
) -> #(Result(Nil, RegistryError), State) {
  case result {
    Error(error) -> unavailable(state, error)
    Ok(Nil) ->
      case stable_scope(state.scope, pg_pid) {
        True -> {
          pubsub_native.publish_readiness(state.registry.readiness, pg_pid)
          #(Ok(Nil), state)
        }
        False -> unavailable(state, ScopeRecovering)
      }
  }
}

fn replay(state: State, pg_pid: process.Pid) -> Result(State, RegistryError) {
  use _ <- result.try(
    state.pending_leaves
    |> set.to_list
    |> list.try_each(fn(entry) {
      pubsub_native.try_leave(state.scope, entry.1, entry.0)
      |> result.map_error(PgUnavailable)
    }),
  )
  use _ <- result.try(replay_owners(state.scope, state.owners))
  case stable_scope(state.scope, pg_pid) {
    True -> Ok(State(..state, pending_leaves: set.new()))
    False -> Error(ScopeRecovering)
  }
}

fn replay_owners(
  scope: atom.Atom,
  owners: Dict(process.Pid, Owner),
) -> Result(Nil, RegistryError) {
  let topics =
    dict.fold(owners, dict.new(), fn(topics, _, owner) {
      set.fold(owner.topics, topics, fn(topics, topic) {
        dict.upsert(topics, topic, fn(members) {
          [owner.pid, ..option.unwrap(members, [])]
        })
      })
    })
  dict.fold(topics, Ok(Nil), fn(result, topic, desired) {
    use _ <- result.try(result)
    use members <- result.try(
      pubsub_native.try_local_members(scope, topic)
      |> result.map_error(PgUnavailable),
    )
    let existing = set.from_list(members)
    let missing = list.filter(desired, fn(pid) { !set.contains(existing, pid) })
    case missing {
      [] -> Ok(Nil)
      _ ->
        pubsub_native.try_join_many(scope, topic, missing)
        |> result.map_error(PgUnavailable)
    }
  })
}

fn join_once(
  scope: atom.Atom,
  topic: String,
  owner: process.Pid,
) -> Result(Nil, RegistryError) {
  use members <- result.try(
    pubsub_native.try_local_members(scope, topic)
    |> result.map_error(PgUnavailable),
  )
  case list.contains(members, owner) {
    True -> Ok(Nil)
    False ->
      pubsub_native.try_join(scope, topic, owner)
      |> result.map_error(PgUnavailable)
  }
}

fn stable_scope(scope: atom.Atom, expected: process.Pid) -> Bool {
  case pubsub_native.registered_scope(scope) {
    Ok(current) -> current == expected && process.is_alive(current)
    Error(Nil) -> False
  }
}

fn prune_dead_owners(state: State) -> State {
  let owners =
    dict.fold(state.owners, dict.new(), fn(owners, pid, owner) {
      case process.is_alive(owner.pid) {
        True -> dict.insert(owners, pid, owner)
        False -> {
          process.demonitor_process(owner.monitor)
          owners
        }
      }
    })
  State(
    ..state,
    owners: owners,
    pending_leaves: state.pending_leaves
      |> set.to_list
      |> list.filter(fn(entry) { process.is_alive(entry.0) })
      |> set.from_list,
  )
}

fn watch_pg(state: State, pid: process.Pid) -> State {
  case state.pg {
    Some(PgGeneration(pid: current, ..)) if current == pid -> state
    Some(_) | None -> {
      let state = forget_pg(state)
      State(
        ..state,
        pg: Some(PgGeneration(pid: pid, monitor: process.monitor(pid))),
      )
    }
  }
}

fn unavailable(
  state: State,
  error: RegistryError,
) -> #(Result(Nil, RegistryError), State) {
  #(Error(error), state |> forget_pg |> schedule_recovery)
}

fn forget_pg(state: State) -> State {
  pubsub_native.clear_readiness(state.registry.readiness)
  case state.pg {
    None -> state
    Some(PgGeneration(monitor: monitor, ..)) -> {
      process.demonitor_process(monitor)
      State(..state, pg: None)
    }
  }
}

fn schedule_recovery(state: State) -> State {
  case state.retry {
    Some(_) -> state
    None -> {
      let timer =
        process.send_after(state.registry.subject, recovery_delay_ms, Recover)
      State(..state, retry: Some(timer))
    }
  }
}
