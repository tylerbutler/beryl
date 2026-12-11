//// Admission-controlled ETS work queue with item-count and structural
//// byte-size limits, lease accounting, pre-admitted cleanup entries, and
//// serialized target-close controls (`beryl_work_queue_ffi`).
////
//// ## Ownership and ETS layout
////
//// Each `Queue` allocates a public, `read_concurrency` ETS `set` owned by the
//// consuming actor. When that owner exits, Erlang deletes the table and later
//// calls return `Error(overload.Unavailable)`.
//// - `{state, Map}` holds the FIFO ledger and lease table, updated via
////   optimistic `ets:select_replace` CAS.
//// - `{rejected, Count}` tracks rejections via `ets:update_counter` to avoid
////   CAS contention during overload.
//// - `{recover_after, Fn}` and `{recovery_timer, Timer}` coordinate idle-safe
////   dead-producer reclamation for foreign retained leases.
//// - `{{target, Key}, Incarnation, TargetQueue, open | closed}` rows register
////   child queues so `close_target` can close a target queue through an
////   odd/even `registry_epoch` barrier without holding a lock.
////
//// ## Lease lifecycle and byte accounting
////
//// Leases move through `retained` (or dormant `cleanup`) -> `pending` ->
//// `running` -> released. Structural byte accounting walks Erlang terms up to
//// `max_bytes`, uses `binary:referenced_byte_size/1` for bitstrings, and
//// treats closures as constant 8-byte handles without inspecting their
//// captured environment.

import beryl/overload.{
  type AdmissionError, type Boundary, type Limits, type Occupancy,
}
import gleam/erlang/process.{type Name, type Timer}
import gleam/option
import gleam/result

/// ETS-backed work queue handle owned by its creating actor process.
pub type Queue(message)

/// Lease reference accounting for one retained, dormant-cleanup, pending, or
/// running item in a `Queue` until cleared by `release`.
pub type Reservation

/// Outcome returned by `take` when no regular message was dequeued.
pub type TakeError {
  /// The pending FIFO is empty and the coalesced wakeup flag is now clear.
  Empty
  /// `take` completed its per-turn limit of 16 `target_close` controls while
  /// more items remain; the owner must schedule another drain turn instead of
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
/// `boundary`. Invokes `wake` on empty-to-non-empty transitions and emits
/// `[beryl, queue, occupancy]` telemetry when `telemetry` is `True`.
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

/// Creates a `Queue` that arms an idle-safe recovery timer via `recover_after`
/// whenever a foreign process enqueues or retains work, preventing a crashed
/// producer from stranding capacity indefinitely.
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

/// Publishes `queue` under key `queue` in the caller-owned protected named ETS
/// table for `name` so callers can discover it via `lookup`.
///
/// Raises in Erlang if another process owns the named table.
@external(erlang, "beryl_work_queue_ffi", "name")
pub fn name(queue: Queue(message), name: Name(message)) -> Nil

/// Looks up the `Queue` published under `name`, returning
/// `Error(overload.Unavailable)` if no owner published it or the owner exited.
@external(erlang, "beryl_work_queue_ffi", "lookup")
pub fn lookup(name: Name(message)) -> Result(Queue(message), AdmissionError)

/// Returns `True` when `queue` exists and accepts new admissions.
@external(erlang, "beryl_work_queue_ffi", "is_open")
pub fn is_open(queue: Queue(message)) -> Bool

/// Closes `queue` and stores `error` as its first terminal `close_reason`.
///
/// Returns `True` when this call sets `close_reason`, or `False` when a reason
/// is already set, `queue` is unavailable, or a late `overload.Closed` arrives
/// after a normal drain close (which leaves `close_reason` as `None`).
@external(erlang, "beryl_work_queue_ffi", "close_with_error")
pub fn close_with_error(queue: Queue(message), error: AdmissionError) -> Bool

/// Returns the recorded terminal `AdmissionError` from `close_with_error`, or
/// `None` if unset or if `queue` is unavailable.
@external(erlang, "beryl_work_queue_ffi", "close_reason")
pub fn close_reason(queue: Queue(message)) -> option.Option(AdmissionError)

/// Registers child `target` queue under `key` with a fresh incarnation
/// reference (owner-only). Uses an odd/even `registry_epoch` transition so
/// concurrent `close_target` calls serialize with registration and removal.
@external(erlang, "beryl_work_queue_ffi", "register_target")
pub fn register_target(
  owner: Queue(message),
  key: String,
  target: Queue(message),
) -> Nil

/// Removes the target registered at `key` from `owner` (owner-only) and drops
/// pending `target_close` controls and dedupe entries for `key`.
@external(erlang, "beryl_work_queue_ffi", "remove_target")
pub fn remove_target(owner: Queue(message), key: String) -> Nil

/// Enqueues one deduplicated `target_close` control on `owner` for the live
/// target incarnation at `key`. When `owner` drains that control in `take`, it
/// marks the target row closed, closes `target` once, and invokes `target`'s
/// wakeup callback.
@external(erlang, "beryl_work_queue_ffi", "close_target")
pub fn close_target(owner: Queue(message), key: String) -> Nil

/// Runs a synchronous request/reply call through `queue` with a `timeout_ms`
/// deadline using a reply-only process alias and owner monitor.
///
/// Cancels the pending lease on timeout if the owner has not dequeued it yet.
@external(erlang, "beryl_work_queue_ffi", "call")
pub fn call(
  queue: Queue(message),
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
) -> Result(reply, overload.CallError)

/// Runs a synchronous call backed by `publish_with_cleanup`, pre-admitting a
/// dormant `cleanup` message under `key` alongside `request`.
///
/// On timeout, leaves the pending request in the FIFO so the owner still
/// drains it and can activate the reserved cleanup without orphaning capacity.
@external(erlang, "beryl_work_queue_ffi", "call_with_cleanup")
pub fn call_with_cleanup(
  queue: Queue(message),
  key: key,
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
  cleanup: message,
) -> Result(reply, overload.CallError)

/// Runs a synchronous call by converting a pre-allocated `reservation` (from
/// `retain`) into a pending request via `publish_reserved`.
@external(erlang, "beryl_work_queue_ffi", "call_reserved")
pub fn call_reserved(
  queue: Queue(message),
  reservation: Reservation,
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
) -> Result(reply, overload.CallError)

/// Enqueues `message` into `queue` with an explicit non-negative `bytes`
/// charge, invoking `wake` when transitioning from unnotified to notified.
///
/// Returns the allocated `Reservation` or `Error(AdmissionError)` (`Closed`,
/// `ItemTooLarge`, `Overloaded`, or `Unavailable`).
@external(erlang, "beryl_work_queue_ffi", "publish")
pub fn publish(
  queue: Queue(message),
  message: message,
  bytes: Int,
) -> Result(Reservation, AdmissionError)

/// Enqueues `message` into `queue`, charging its structural byte size computed
/// up to `queue`'s byte limit (without traversing closure environments).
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

/// Enqueues `message` via `publish_value` and discards the returned
/// `Reservation` when the caller does not manage the lease.
pub fn send(
  queue: Queue(message),
  message: message,
) -> Result(Nil, AdmissionError) {
  publish_value(queue, message) |> result.map(fn(_) { Nil })
}

/// Reserves one item slot and the structural byte size of `value` without
/// enqueuing a pending message (used for in-flight input or reply leases).
///
/// Fails with `Closed` once `queue` closes. `recover` and `recover_active`
/// reclaim the lease if the calling producer process exits.
@external(erlang, "beryl_work_queue_ffi", "retain")
pub fn retain(
  queue: Queue(message),
  value: value,
) -> Result(Reservation, AdmissionError)

/// Reserves capacity like `retain`, while still permitting admission after
/// `queue` closes so active workers can reserve output space during drain.
@external(erlang, "beryl_work_queue_ffi", "retain_output")
pub fn retain_output(
  queue: Queue(message),
  value: value,
) -> Result(Reservation, AdmissionError)

/// Attaches a zero-argument `cleanup` callback to a retained `reservation`
/// that does not already have one; the callback runs when that lease is
/// released, cancelled, or reclaimed after producer exit.
@external(erlang, "beryl_work_queue_ffi", "attach_cleanup")
pub fn attach_cleanup(
  queue: Queue(message),
  reservation: Reservation,
  cleanup: fn() -> Nil,
) -> Result(Nil, AdmissionError)

/// Reclaims every retained lease whose producer PID is dead and runs its
/// attached cleanup callback (owner-only).
@external(erlang, "beryl_work_queue_ffi", "recover")
pub fn recover(queue: Queue(message)) -> Nil

/// Owner-only recovery tick handler: reclaims retained leases from dead
/// producers, fences pre-CAS publishers, and re-arms or cancels the recovery
/// timer depending on whether pending or foreign-retained work remains.
@external(erlang, "beryl_work_queue_ffi", "recover_active")
pub fn recover_active(queue: Queue(message)) -> Nil

/// Updates the byte charge of an existing `reservation` to the structural byte
/// size of `value`, returning `Closed`, `ItemTooLarge`, or `Overloaded` on
/// failure.
@external(erlang, "beryl_work_queue_ffi", "resize")
pub fn resize(
  queue: Queue(message),
  reservation: Reservation,
  value: value,
) -> Result(Nil, AdmissionError)

/// Promotes a retained `reservation` into a pending queued `message` (updating
/// its byte charge, decrementing foreign-retained count, and keeping any
/// attached cleanup) and wakes the owner if unnotified.
@external(erlang, "beryl_work_queue_ffi", "publish_reserved")
pub fn publish_reserved(
  queue: Queue(message),
  reservation: Reservation,
  message: message,
) -> Result(Reservation, AdmissionError)

/// Reclaims every retained lease owned by `producer` and runs its attached
/// cleanup callback (owner-only).
@external(erlang, "beryl_work_queue_ffi", "release_producer")
pub fn release_producer(queue: Queue(message), producer: process.Pid) -> Nil

/// Enqueues `message` and reserves a dormant `cleanup` entry under `key` (when
/// absent) in one CAS step so disconnect or teardown capacity is pre-admitted
/// before work starts. Fails with `Closed` if `queue` is closed or `key`'s
/// cleanup was already activated.
@external(erlang, "beryl_work_queue_ffi", "publish_with_cleanup")
pub fn publish_with_cleanup(
  queue: Queue(message),
  key: key,
  message: message,
  cleanup: message,
) -> Result(Reservation, AdmissionError)

/// Promotes the dormant cleanup entry stored under `key` into the pending FIFO
/// and wakes the owner. Succeeds with `Ok(Nil)` when absent or already active.
@external(erlang, "beryl_work_queue_ffi", "activate_cleanup")
pub fn activate_cleanup(
  queue: Queue(message),
  key: key,
) -> Result(Nil, AdmissionError)

/// Dequeues the next pending message for the owner after draining up to 16
/// `target_close` controls.
///
/// Moves the dequeued lease from `pending` to `running`; the owner must call
/// `release` when handling finishes. Returns `Error(Empty)` when idle or
/// `Error(Yielded)` when the control limit was reached.
@external(erlang, "beryl_work_queue_ffi", "take")
pub fn take(queue: Queue(message)) -> Result(#(Reservation, message), TakeError)

/// Scans the normalized pending FIFO (skipping `target_close` controls) for
/// the first message where `eligible(message)` returns `True` and marks its
/// lease `running` (owner-only).
@external(erlang, "beryl_work_queue_ffi", "take_matching")
pub fn take_matching(
  queue: Queue(message),
  eligible: fn(message) -> Bool,
) -> Result(#(Reservation, message), Nil)

/// Scans pending messages like `take_matching`, caching the skipped ineligible
/// prefix under `key` so repeated drains with unchanged eligibility inspect
/// only the unexamined tail in amortized O(1) time (owner-only).
///
/// Pass a distinct `key` whenever eligibility for previously skipped items may
/// have changed so the queue normalizes the full FIFO once.
@external(erlang, "beryl_work_queue_ffi", "take_matching_for")
pub fn take_matching_for(
  queue: Queue(message),
  key: key,
  eligible: fn(message) -> Bool,
) -> Result(#(Reservation, message), Nil)

/// Releases a pending, retained, or running `reservation`, freeing its item
/// and byte counts and running any attached cleanup callback. Calling twice on
/// the same reservation does nothing.
@external(erlang, "beryl_work_queue_ffi", "release")
pub fn release(queue: Queue(message), reservation: Reservation) -> Nil

/// Marks `queue` closed so new `publish` and `retain` calls return
/// `Error(overload.Closed)`, while existing pending work can still drain.
@external(erlang, "beryl_work_queue_ffi", "close")
pub fn close(queue: Queue(message)) -> Nil

/// Projects a point-in-time `overload.Occupancy` snapshot from `queue` without
/// copying message payloads or modifying the CAS ledger.
@external(erlang, "beryl_work_queue_ffi", "snapshot")
pub fn snapshot(queue: Queue(message)) -> Result(Occupancy, AdmissionError)
