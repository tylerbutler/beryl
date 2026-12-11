//// Erlang FFI bindings over OTP `:pg`, generation-checked readiness tables,
//// and raw five-tuple PubSub wire sends (`beryl_pubsub_ffi`).
////
//// ## Readiness gating
////
//// `new_readiness` allocates an unnamed, `protected`, `read_concurrency` ETS
//// table owned by the `pubsub_membership` actor. `get_members` and
//// `get_local_members` verify the registry owner, the `{ready, PgPid}` row,
//// and `whereis(scope) == PgPid` both before and after calling `:pg`. That
//// double check prevents a `:pg` restart mid-query from turning into a false
//// empty member list.
////
//// ## Cross-node wire contract
////
//// `send` transmits `#(scope, topic, event, payload, from)` as a raw Erlang
//// five-tuple via `erlang:send/2`. This tuple shape is a frozen cross-node
//// wire contract; receivers decode it via `coerce_scoped_message`.

import beryl/error
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}

/// Operational failure returned when an OTP `:pg` call exits or raises
/// `badarg`.
pub type PgError =
  error.OperationFailure

/// Opaque ETS table handle recording the recovered `:pg` scope PID for one
/// `pubsub_membership` actor incarnation.
pub type Readiness

/// Error returned by `get_members` and `get_local_members` when a readiness-
/// gated scope query cannot return a verified member list.
pub type QueryError {
  /// The local membership registry process is dead, remote, or no longer owns
  /// the readiness table.
  RegistryUnavailable
  /// The `:pg` scope restarted or changed generation before
  /// `pubsub_membership` finished replaying local subscriptions into it.
  ScopeRecovering
  /// The underlying `:pg` lookup raised `badarg`.
  PgUnavailable(PgError)
}

/// Allocates a cleared `Readiness` ETS table owned by `process.self()`.
///
/// Erlang deletes the table when its owning `pubsub_membership` actor exits.
@external(erlang, "beryl_pubsub_ffi", "new_readiness")
pub fn new_readiness() -> Readiness

/// Writes `{ready, pg}` into `readiness` so queries succeed while `pg`
/// remains the registered PID of the `:pg` scope.
@external(erlang, "beryl_pubsub_ffi", "publish_readiness")
pub fn publish_readiness(readiness: Readiness, pg: Pid) -> Nil

/// Removes the `{ready, _}` marker from `readiness` so queries return
/// `ScopeRecovering` until membership replay completes for the next `:pg`
/// incarnation.
@external(erlang, "beryl_pubsub_ffi", "clear_readiness")
pub fn clear_readiness(readiness: Readiness) -> Nil

/// Returns all cluster-wide member PIDs subscribed to `topic` in `scope`.
///
/// Verifies that `registry` is local, alive, and owns `readiness`, and that
/// the `{ready, pg}` PID matches `whereis(scope)` both before and after
/// `:pg:get_members/2`.
@external(erlang, "beryl_pubsub_ffi", "query_members")
pub fn get_members(
  scope: atom.Atom,
  readiness: Readiness,
  registry: Pid,
  topic: String,
) -> Result(List(Pid), QueryError)

/// Returns local-node member PIDs subscribed to `topic` in `scope`, using the
/// same double-checked generation guard as `get_members`.
@external(erlang, "beryl_pubsub_ffi", "query_local_members")
pub fn get_local_members(
  scope: atom.Atom,
  readiness: Readiness,
  registry: Pid,
  topic: String,
) -> Result(List(Pid), QueryError)

/// Returns `Ok(pid)` for the process registered under `scope`, or `Error(Nil)`
/// when the `:pg` scope is not registered.
@external(erlang, "beryl_pubsub_ffi", "registered_scope")
pub fn registered_scope(scope: atom.Atom) -> Result(Pid, Nil)

/// Joins `owner` to `topic` in `:pg` scope `scope`, converting `gen_server`
/// call exits and `badarg` errors into `Error(PgError)`.
@external(erlang, "beryl_pubsub_ffi", "try_pg_join")
pub fn try_join(
  scope: atom.Atom,
  topic: String,
  owner: Pid,
) -> Result(Nil, PgError)

/// Joins all `owners` to `topic` in `:pg` scope `scope` in one `:pg:join/3`
/// call during scope recovery replay.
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

/// Calls `:pg:get_local_members/2` without a `Readiness` table, still
/// checking that `whereis(scope)` does not change across the lookup.
///
/// Used by `pubsub_membership` itself while reconciling a restarted `:pg`
/// generation before republishing readiness.
@external(erlang, "beryl_pubsub_ffi", "try_pg_local_members")
pub fn try_local_members(
  scope: atom.Atom,
  topic: String,
) -> Result(List(Pid), PgError)

/// Returns `True` when `pid` is a PID hosted on the local BEAM node.
@external(erlang, "beryl_pubsub_ffi", "is_local_pid")
pub fn is_local_pid(pid: Pid) -> Bool

@external(erlang, "erlang", "send")
fn raw_send(pid: Pid, message: message) -> message

/// Sends `#(scope, topic, event, payload, from)` to `pid` via `erlang:send/2`.
///
/// Preserves the frozen five-tuple cross-node PubSub wire format without
/// wrapping in a Gleam subject tag.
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

/// Converts a raw five-tuple `#(_scope, topic, event, payload, from)` matched
/// by a `scope`-tagged `select_record` selector into `{message, topic, event,
/// payload, from}` (`pubsub.Message(payload)`).
@external(erlang, "beryl_pubsub_ffi", "scoped_to_message")
pub fn coerce_scoped_message(value: Dynamic) -> message
