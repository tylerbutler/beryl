//// Admission-controlled ETS-backed work queue with item-count and structural
//// byte-size limits, lease accounting, cleanup reservations, and target-close
//// control serialization (`beryl_work_queue_ffi`).
////
//// Each `Queue` is owned by the consuming actor process; when that owner exits,
//// Erlang deletes the ETS table and future operations return
//// `Error(overload.Unavailable)`. State transitions use optimistic
//// `ets:select_replace` CAS over a single `{state, Map}` row, while rejection
//// counts live in an independent `ets:update_counter` row to avoid CAS
//// contention on overload.

import beryl/overload.{
  type AdmissionError, type Boundary, type Limits, type Occupancy,
}
import gleam/erlang/process.{type Name, type Timer}
import gleam/option
import gleam/result

/// Opaque ETS-backed work queue handle owned by its creating actor process.
pub type Queue(message)

/// Opaque lease reference accounting for one admitted, retained, or running
/// item in a `Queue` until released via `release`.
pub type Reservation

/// Error returned by `take` when no regular message was dequeued.
pub type TakeError {
  /// The pending FIFO is empty and the coalesced wakeup flag has been cleared.
  Empty
  /// `take` hit its per-turn target-close control limit (16) while controls
  /// remain queued; the owner must schedule another drain turn rather than
  /// treating the queue as idle.
  Yielded
}

@external(erlang, "beryl_work_queue_ffi", "new")
fn new_queue(
  items: Int,
  bytes: Int,
  boundary: Boundary,
  telemetry: Bool,
  wake: fn() -> Nil,
) -> Queue(message)

/// Creates an open `Queue` owned by `process.self()` enforcing `limits` for
/// `boundary`, invoking `wake` on empty-to-non-empty transitions and optionally
/// emitting `[beryl, queue, occupancy]` telemetry.
pub fn new(
  limits: Limits,
  boundary: Boundary,
  telemetry: Bool,
  wake: fn() -> Nil,
) -> Queue(message) {
  new_queue(
    overload.max_items(limits),
    overload.max_bytes(limits),
    boundary,
    telemetry,
    wake,
  )
}

@external(erlang, "beryl_work_queue_ffi", "new_with_recovery")
fn new_queue_with_recovery(
  items: Int,
  bytes: Int,
  boundary: Boundary,
  telemetry: Bool,
  wake: fn() -> Nil,
  recover_after: fn() -> Timer,
) -> Queue(message)

/// Creates a `Queue` that also arms an idle-safe recovery timer via
/// `recover_after` whenever a foreign producer enqueues or retains work, so a
/// crashed producer cannot strand capacity indefinitely.
pub fn new_with_recovery(
  limits: Limits,
  boundary: Boundary,
  telemetry: Bool,
  wake: fn() -> Nil,
  recover_after: fn() -> Timer,
) -> Queue(message) {
  new_queue_with_recovery(
    overload.max_items(limits),
    overload.max_bytes(limits),
    boundary,
    telemetry,
    wake,
    recover_after,
  )
}

/// Publishes `queue` in a protected named ETS table keyed by `name` and owned
/// by `process.self()`, allowing callers to discover it via `lookup`.
@external(erlang, "beryl_work_queue_ffi", "name")
pub fn name(queue: Queue(message), name: Name(message)) -> Nil

/// Looks up the `Queue` published under `name`, returning
/// `Error(overload.Unavailable)` if the owner has not published or has exited.
@external(erlang, "beryl_work_queue_ffi", "lookup")
pub fn lookup(name: Name(message)) -> Result(Queue(message), AdmissionError)

/// Returns `True` if `queue` still exists and is open to new admissions.
@external(erlang, "beryl_work_queue_ffi", "is_open")
pub fn is_open(queue: Queue(message)) -> Bool

/// Closes `queue` and records `error` as its first terminal `close_reason`.
///
/// Returns `True` if this call recorded `error`, or `False` if a reason was
/// already set or a late `Closed` arrived after an intentional drain close.
@external(erlang, "beryl_work_queue_ffi", "close_with_error")
pub fn close_with_error(queue: Queue(message), error: AdmissionError) -> Bool

/// Returns the recorded terminal `AdmissionError` from `close_with_error`, or
/// `None` if unset or unavailable.
@external(erlang, "beryl_work_queue_ffi", "close_reason")
pub fn close_reason(queue: Queue(message)) -> option.Option(AdmissionError)

/// Registers child `target` queue under `key` on `owner` (owner-only), using
/// an odd/even registry epoch so concurrent `close_target` calls serialize
/// safely with registration and removal.
@external(erlang, "beryl_work_queue_ffi", "register_target")
pub fn register_target(
  owner: Queue(message),
  key: String,
  target: Queue(message),
) -> Nil

/// Removes the target registered at `key` from `owner` (owner-only) and strips
/// any pending `target_close` controls for `key`.
@external(erlang, "beryl_work_queue_ffi", "remove_target")
pub fn remove_target(owner: Queue(message), key: String) -> Nil

/// Enqueues a deduplicated target-close control on `owner` for the live target
/// incarnation at `key`; the owner closes that target queue and invokes its
/// wakeup callback when draining controls in `take`.
@external(erlang, "beryl_work_queue_ffi", "close_target")
pub fn close_target(owner: Queue(message), key: String) -> Nil

/// Performs a synchronous request/reply call through `queue` with a
/// `timeout_ms` deadline using a reply-only process alias and owner monitor.
///
/// Cancels the pending lease on timeout if the owner has not yet dequeued it.
@external(erlang, "beryl_work_queue_ffi", "call")
pub fn call(
  queue: Queue(message),
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
) -> Result(reply, overload.CallError)

/// Performs a synchronous call backed by `publish_with_cleanup`, reserving a
/// dormant `cleanup` message under `key` alongside `request`.
///
/// On timeout, keeps the pending request discoverable so the owner can still
/// drain it and activate the reserved cleanup without orphaning capacity.
@external(erlang, "beryl_work_queue_ffi", "call_with_cleanup")
pub fn call_with_cleanup(
  queue: Queue(message),
  key: key,
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
  cleanup: message,
) -> Result(reply, overload.CallError)

/// Performs a synchronous call using a pre-allocated `reservation` (from
/// `retain`) via `publish_reserved`.
@external(erlang, "beryl_work_queue_ffi", "call_reserved")
pub fn call_reserved(
  queue: Queue(message),
  reservation: Reservation,
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
) -> Result(reply, overload.CallError)

/// Enqueues `message` into `queue` charging an explicit `bytes` weight.
///
/// Returns the allocated `Reservation` or `Error(AdmissionError)` (`Closed`,
/// `ItemTooLarge`, `Overloaded`, or `Unavailable`), invoking `wake` on an
/// empty-to-non-empty transition.
@external(erlang, "beryl_work_queue_ffi", "publish")
pub fn publish(
  queue: Queue(message),
  message: message,
  bytes: Int,
) -> Result(Reservation, AdmissionError)

/// Enqueues `message` into `queue`, charging its structural byte size computed
/// up to `queue`'s byte limit (without inspecting function closure
/// environments).
@external(erlang, "beryl_work_queue_ffi", "publish_value")
pub fn publish_value(
  queue: Queue(message),
  message: message,
) -> Result(Reservation, AdmissionError)

/// Checks whether the structural byte size of `value` fits within `max_bytes`,
/// returning `Error(overload.ItemTooLarge(boundary))` if it exceeds the limit.
@external(erlang, "beryl_work_queue_ffi", "validate")
pub fn validate(
  value: value,
  max_bytes: Int,
  boundary: Boundary,
) -> Result(Nil, AdmissionError)

/// Convenience wrapper over `publish_value` that discards the returned
/// `Reservation` when the caller does not need to manage the lease.
pub fn send(
  queue: Queue(message),
  message: message,
) -> Result(Nil, AdmissionError) {
  publish_value(queue, message) |> result.map(fn(_) { Nil })
}

/// Reserves one item slot and the structural byte size of `value` in `queue`
/// without enqueuing a pending message (for in-flight input or reply leases).
///
/// Fails if `queue` is closed. Reclaimed by `recover` / `recover_active` if
/// the retaining producer process exits.
@external(erlang, "beryl_work_queue_ffi", "retain")
pub fn retain(
  queue: Queue(message),
  value: value,
) -> Result(Reservation, AdmissionError)

/// Like `retain`, but permitted even after `queue` has been closed so
/// in-progress workers can still reserve output capacity during drain.
@external(erlang, "beryl_work_queue_ffi", "retain_output")
pub fn retain_output(
  queue: Queue(message),
  value: value,
) -> Result(Reservation, AdmissionError)

/// Attaches a zero-argument `cleanup` callback to a retained `reservation`;
/// runs when that lease is released, cancelled, or reclaimed after producer
/// exit.
@external(erlang, "beryl_work_queue_ffi", "attach_cleanup")
pub fn attach_cleanup(
  queue: Queue(message),
  reservation: Reservation,
  cleanup: fn() -> Nil,
) -> Result(Nil, AdmissionError)

/// Reclaims all retained leases whose producer PID is no longer alive and runs
/// their attached cleanups (owner-only).
@external(erlang, "beryl_work_queue_ffi", "recover")
pub fn recover(queue: Queue(message)) -> Nil

/// Owner-only recovery tick handler: reclaims retained leases from dead
/// producers, fences pre-CAS publishers, and either re-arms or cancels the
/// recovery timer depending on whether pending or foreign-retained work
/// remains.
@external(erlang, "beryl_work_queue_ffi", "recover_active")
pub fn recover_active(queue: Queue(message)) -> Nil

/// Adjusts the byte charge of an existing `reservation` to the structural byte
/// size of `value`, failing with `ItemTooLarge` or `Overloaded` if the new
/// size exceeds `queue` limits.
@external(erlang, "beryl_work_queue_ffi", "resize")
pub fn resize(
  queue: Queue(message),
  reservation: Reservation,
  value: value,
) -> Result(Nil, AdmissionError)

/// Converts a retained `reservation` into a pending queued `message` (adjusting
/// its byte charge and preserving any attached cleanup) and wakes the owner if
/// needed.
@external(erlang, "beryl_work_queue_ffi", "publish_reserved")
pub fn publish_reserved(
  queue: Queue(message),
  reservation: Reservation,
  message: message,
) -> Result(Reservation, AdmissionError)

/// Immediately reclaims all retained leases belonging to `producer` and runs
/// their attached cleanups.
@external(erlang, "beryl_work_queue_ffi", "release_producer")
pub fn release_producer(queue: Queue(message), producer: process.Pid) -> Nil

/// Atomically enqueues `message` and reserves a dormant `cleanup` entry under
/// `key` (if not already reserved), ensuring cleanup capacity is pre-admitted
/// before work begins.
@external(erlang, "beryl_work_queue_ffi", "publish_with_cleanup")
pub fn publish_with_cleanup(
  queue: Queue(message),
  key: key,
  message: message,
  cleanup: message,
) -> Result(Reservation, AdmissionError)

/// Promotes the dormant cleanup entry reserved under `key` into the pending
/// FIFO and wakes the owner. No-op (`Ok(Nil)`) if already activated or absent.
@external(erlang, "beryl_work_queue_ffi", "activate_cleanup")
pub fn activate_cleanup(
  queue: Queue(message),
  key: key,
) -> Result(Nil, AdmissionError)

/// Dequeues the next pending message for the owner, processing up to 16
/// `target_close` controls first.
///
/// Transitions the dequeued lease from `pending` to `running`; the owner must
/// call `release` once handling finishes. Returns `Error(Empty)` when idle or
/// `Error(Yielded)` when the control limit was reached.
@external(erlang, "beryl_work_queue_ffi", "take")
pub fn take(queue: Queue(message)) -> Result(#(Reservation, message), TakeError)

/// Scans the pending FIFO (skipping target-close controls) for the first
/// message where `eligible(message)` returns `True` and marks its lease
/// `running` (owner-only).
@external(erlang, "beryl_work_queue_ffi", "take_matching")
pub fn take_matching(
  queue: Queue(message),
  eligible: fn(message) -> Bool,
) -> Result(#(Reservation, message), Nil)

/// Like `take_matching`, but caches the skipped ineligible prefix under `key`
/// so repeated drains while eligibility is unchanged scan only newly arrived
/// tail entries in amortized O(1) time (owner-only).
///
/// Pass a new `key` whenever eligibility for previously skipped messages may
/// have changed to re-normalize the full FIFO.
@external(erlang, "beryl_work_queue_ffi", "take_matching_for")
pub fn take_matching_for(
  queue: Queue(message),
  key: key,
  eligible: fn(message) -> Bool,
) -> Result(#(Reservation, message), Nil)

/// Releases a pending, retained, or running `reservation`, freeing its item
/// and byte capacity and running any attached cleanup callback. Idempotent.
@external(erlang, "beryl_work_queue_ffi", "release")
pub fn release(queue: Queue(message), reservation: Reservation) -> Nil

/// Marks `queue` closed so new `publish`/`retain` calls return
/// `Error(overload.Closed)`, while still allowing existing work to drain.
@external(erlang, "beryl_work_queue_ffi", "close")
pub fn close(queue: Queue(message)) -> Nil

/// Projects a point-in-time `overload.Occupancy` snapshot from `queue` without
/// copying message payloads or mutating the CAS ledger.
@external(erlang, "beryl_work_queue_ffi", "snapshot")
pub fn snapshot(queue: Queue(message)) -> Result(Occupancy, AdmissionError)
