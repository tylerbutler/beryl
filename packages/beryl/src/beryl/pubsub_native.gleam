//// Thin Erlang FFI bindings over OTP `:pg`, scope readiness tracking, and
//// raw five-tuple PubSub wire sends (`beryl_pubsub_ffi`).
////
//// Broadcasts are sent raw between BEAM nodes as
//// `#(scope, topic, event, payload, from)`. That five-element tuple is a
//// frozen cross-node wire contract decoded on receipt via
//// `coerce_scoped_message`.

import beryl/error
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}

/// Failure returned when an OTP `:pg` call fails (such as scope unavailable).
pub type PgError =
  error.OperationFailure

/// Mutable readiness handle recording which `:pg` scope PID has finished
/// membership recovery for a PubSub instance.
pub type Readiness

/// Error returned by `get_members` and `get_local_members` when a scope query
/// cannot complete.
pub type QueryError {
  /// The PubSub membership registry process is not alive.
  RegistryUnavailable
  /// The `:pg` scope restarted and `pubsub_membership` has not yet finished
  /// replaying local subscriptions into it.
  ScopeRecovering
  /// The underlying `:pg` query failed with `PgError`.
  PgUnavailable(PgError)
}

/// Allocates a new cleared `Readiness` handle.
@external(erlang, "beryl_pubsub_ffi", "new_readiness")
pub fn new_readiness() -> Readiness

/// Marks `pg` as the recovered `:pg` scope PID in `readiness`, enabling
/// queries against that incarnation.
@external(erlang, "beryl_pubsub_ffi", "publish_readiness")
pub fn publish_readiness(readiness: Readiness, pg: Pid) -> Nil

/// Clears `readiness` so queries return `ScopeRecovering` until recovery
/// completes for the next `:pg` scope incarnation.
@external(erlang, "beryl_pubsub_ffi", "clear_readiness")
pub fn clear_readiness(readiness: Readiness) -> Nil

/// Returns all cluster-wide member PIDs subscribed to `topic` in `scope`,
/// verifying `registry` is alive and `readiness` matches the live `:pg` PID.
@external(erlang, "beryl_pubsub_ffi", "query_members")
pub fn get_members(
  scope: atom.Atom,
  readiness: Readiness,
  registry: Pid,
  topic: String,
) -> Result(List(Pid), QueryError)

/// Returns only local-node member PIDs subscribed to `topic` in `scope`,
/// verifying `registry` is alive and `readiness` matches the live `:pg` PID.
@external(erlang, "beryl_pubsub_ffi", "query_local_members")
pub fn get_local_members(
  scope: atom.Atom,
  readiness: Readiness,
  registry: Pid,
  topic: String,
) -> Result(List(Pid), QueryError)

/// Looks up the registered PID of `:pg` scope `scope`, or returns `Error(Nil)`.
@external(erlang, "beryl_pubsub_ffi", "registered_scope")
pub fn registered_scope(scope: atom.Atom) -> Result(Pid, Nil)

/// Joins `owner` to `topic` in `:pg` scope `scope`.
@external(erlang, "beryl_pubsub_ffi", "try_pg_join")
pub fn try_join(
  scope: atom.Atom,
  topic: String,
  owner: Pid,
) -> Result(Nil, PgError)

/// Joins multiple `owners` to `topic` in `:pg` scope `scope` in one `:pg`
/// call (used during scope recovery replay).
@external(erlang, "beryl_pubsub_ffi", "try_pg_join")
pub fn try_join_many(
  scope: atom.Atom,
  topic: String,
  owners: List(Pid),
) -> Result(Nil, PgError)

/// Removes one membership entry for `owner` from `topic` in `:pg` scope
/// `scope`.
@external(erlang, "beryl_pubsub_ffi", "try_pg_leave")
pub fn try_leave(
  scope: atom.Atom,
  topic: String,
  owner: Pid,
) -> Result(Nil, PgError)

/// Queries `:pg:get_local_members/2` directly without readiness gating.
@external(erlang, "beryl_pubsub_ffi", "try_pg_local_members")
pub fn try_local_members(
  scope: atom.Atom,
  topic: String,
) -> Result(List(Pid), PgError)

/// Returns `True` if `pid` resides on the local BEAM node.
@external(erlang, "beryl_pubsub_ffi", "is_local_pid")
pub fn is_local_pid(pid: Pid) -> Bool

@external(erlang, "erlang", "send")
fn raw_send(pid: Pid, message: message) -> message

/// Sends a raw five-tuple `#(scope, topic, event, payload, from)` directly to
/// `pid` via `erlang:send/2`, matching the frozen inter-node PubSub wire
/// contract.
pub fn send(
  pid: Pid,
  scope: atom.Atom,
  topic: String,
  event: String,
  payload: payload,
  from: from,
) -> Nil {
  case raw_send(pid, #(scope, topic, event, payload, from)) {
    _ -> Nil
  }
}

/// Converts a raw five-tuple received from a `scope`-tagged `select_record`
/// matcher into a `pubsub.Message(payload)` value.
@external(erlang, "beryl_pubsub_ffi", "scoped_to_message")
pub fn coerce_scoped_message(value: Dynamic) -> message
