//// Owner-scoped, capacity-limited local work publication.
////
//// Publishing the payload and reserving capacity is one ETS operation.
//// Wake messages are coalesced. Owners must also check the queue on their
//// recovery tick: a publisher can stop after publication but before waking.

import beryl/overload.{
  type AdmissionError, type Boundary, type Limits, type Occupancy,
}
import gleam/erlang/process.{type Name, type Timer}
import gleam/option
import gleam/result

/// A queue belongs to the process that created it.
pub type Queue(message)

/// A reservation remains charged after dequeue, until completion.
pub type Reservation

/// Why a queue turn did not return data.
pub type TakeError {
  Empty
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

/// Create a queue owned by the calling process.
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

/// Create an owner-scoped queue with active-only recovery.
/// `recover_after` must schedule a future owner turn and return its timer.
/// Pin it to the original owner, not a registered name. It can run in a producer.
/// Each recovery turn must call `recover_active`, then drain eligible work.
/// Failed publication attempts can leave extra ticks; process every tick.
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

/// Publish a stable lookup name for an owner-scoped queue.
@external(erlang, "beryl_work_queue_ffi", "name")
pub fn name(queue: Queue(message), name: Name(message)) -> Nil

/// Resolve the current queue incarnation. A stopped owner has no queue.
@external(erlang, "beryl_work_queue_ffi", "lookup")
pub fn lookup(name: Name(message)) -> Result(Queue(message), AdmissionError)

/// Whether the current incarnation still admits work.
@external(erlang, "beryl_work_queue_ffi", "is_open")
pub fn is_open(queue: Queue(message)) -> Bool

/// Record the first admission failure and close ingress, returning `True` once.
/// While open, any admission error can become the terminal reason. After normal
/// closure, `Closed` is a no-op: late ingress must not abort the normal drain.
/// `Unavailable`, `Overloaded`, and `ItemTooLarge` can still record the first
/// failure after normal closure, so accepted work can trigger a fail-fast abort.
/// No error replaces an existing reason. Missing queues return `False`.
/// Reservations remain charged until the owner explicitly releases or drains them.
@external(erlang, "beryl_work_queue_ffi", "close_with_error")
pub fn close_with_error(queue: Queue(message), error: AdmissionError) -> Bool

/// Read the first recorded admission failure. Normal closure alone leaves `None`;
/// a later failure other than `Closed` can set the reason without reopening input.
/// Missing queues return `None`.
@external(erlang, "beryl_work_queue_ffi", "close_reason")
pub fn close_reason(queue: Queue(message)) -> option.Option(AdmissionError)

/// Register an owned target for coalesced lifecycle requests.
/// Each registration has a distinct incarnation and one lifecycle control slot.
/// This slot does not reduce the owner's data capacity.
@external(erlang, "beryl_work_queue_ffi", "register_target")
pub fn register_target(
  owner: Queue(message),
  key: String,
  target: Queue(message),
) -> Nil

/// Remove an owned target and its queued close control after its terminal transition.
@external(erlang, "beryl_work_queue_ffi", "remove_target")
pub fn remove_target(owner: Queue(message), key: String) -> Nil

/// Append one coalesced close control behind the owner's pending data.
/// The owner's `take` closes and wakes the captured target when it reaches the
/// control. Repeated requests do not add controls or wake messages. Missing or
/// stopped owners and removed targets are harmless.
@external(erlang, "beryl_work_queue_ffi", "close_target")
pub fn close_target(owner: Queue(message), key: String) -> Nil

/// Admit a request and wait on a one-shot reply alias. Late replies are dropped.
@external(erlang, "beryl_work_queue_ffi", "call")
pub fn call(
  queue: Queue(message),
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
) -> Result(reply, overload.CallError)

/// Reserve completion work with a call. The caller must activate cleanup after
/// the call returns; the owner must also do so when the caller dies.
/// Timeout retains the request for owner-side cancellation and cleanup.
@external(erlang, "beryl_work_queue_ffi", "call_with_cleanup")
pub fn call_with_cleanup(
  queue: Queue(message),
  key: key,
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
  cleanup: message,
) -> Result(reply, overload.CallError)

/// Publish a pre-reserved request and wait on a one-shot reply alias.
@external(erlang, "beryl_work_queue_ffi", "call_reserved")
pub fn call_reserved(
  queue: Queue(message),
  reservation: Reservation,
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
) -> Result(reply, overload.CallError)

/// Publish one item atomically, or return an error without publishing it.
@external(erlang, "beryl_work_queue_ffi", "publish")
pub fn publish(
  queue: Queue(message),
  message: message,
  bytes: Int,
) -> Result(Reservation, AdmissionError)

/// Publish with structural byte accounting. Closure environments are excluded.
@external(erlang, "beryl_work_queue_ffi", "publish_value")
pub fn publish_value(
  queue: Queue(message),
  message: message,
) -> Result(Reservation, AdmissionError)

/// Validate inspectable payload size without creating a reservation.
@external(erlang, "beryl_work_queue_ffi", "validate")
pub fn validate(
  value: value,
  max_bytes: Int,
  boundary: Boundary,
) -> Result(Nil, AdmissionError)

/// Admit work without exposing its reservation to the producer.
pub fn send(
  queue: Queue(message),
  message: message,
) -> Result(Nil, AdmissionError) {
  publish_value(queue, message) |> result.map(fn(_) { Nil })
}

/// Reserve an item held outside the pending queue, such as an unanswered ref.
@external(erlang, "beryl_work_queue_ffi", "retain")
pub fn retain(
  queue: Queue(message),
  value: value,
) -> Result(Reservation, AdmissionError)

/// Reserve output for already accepted work or teardown, even after input closes.
/// The same aggregate count and byte limits still apply.
@external(erlang, "beryl_work_queue_ffi", "retain_output")
pub fn retain_output(
  queue: Queue(message),
  value: value,
) -> Result(Reservation, AdmissionError)

/// Bind cleanup before a provisional resource becomes visible to its caller.
@external(erlang, "beryl_work_queue_ffi", "attach_cleanup")
pub fn attach_cleanup(
  queue: Queue(message),
  reservation: Reservation,
  cleanup: fn() -> Nil,
) -> Result(Nil, AdmissionError)

/// Reclaim unpublished reservations of dead producers from the owner's tick.
@external(erlang, "beryl_work_queue_ffi", "recover")
pub fn recover(queue: Queue(message)) -> Nil

/// Reclaim dead producers and fence every delivered recovery tick.
/// Rearm before committing only while pending work or foreign retained leases
/// remain. Running and owner-retained work does not keep recovery active.
/// Call only from the queue owner, including for extra ticks from failed CAS.
@external(erlang, "beryl_work_queue_ffi", "recover_active")
pub fn recover_active(queue: Queue(message)) -> Nil

/// Change an existing reservation's charge before publishing a callback result.
@external(erlang, "beryl_work_queue_ffi", "resize")
pub fn resize(
  queue: Queue(message),
  reservation: Reservation,
  value: value,
) -> Result(Nil, AdmissionError)

/// Atomically publish a retained result. Producer cleanup cannot reclaim it.
@external(erlang, "beryl_work_queue_ffi", "publish_reserved")
pub fn publish_reserved(
  queue: Queue(message),
  reservation: Reservation,
  message: message,
) -> Result(Reservation, AdmissionError)

/// Reclaim retained, unpublished work when its producing process exits.
@external(erlang, "beryl_work_queue_ffi", "release_producer")
pub fn release_producer(queue: Queue(message), producer: process.Pid) -> Nil

/// Admit work and reserve its owner's coalesced cleanup in the same operation.
@external(erlang, "beryl_work_queue_ffi", "publish_with_cleanup")
pub fn publish_with_cleanup(
  queue: Queue(message),
  key: key,
  message: message,
  cleanup: message,
) -> Result(Reservation, AdmissionError)

/// Schedule an existing cleanup obligation, even when data admission is full.
@external(erlang, "beryl_work_queue_ffi", "activate_cleanup")
pub fn activate_cleanup(
  queue: Queue(message),
  key: key,
) -> Result(Nil, AdmissionError)

/// Take the oldest item, retaining its reservation until `release`.
/// Apply at most 16 target close controls before yielding to the owner's mailbox.
/// On `Yielded`, schedule another turn; only `Empty` means the FIFO is drained.
@external(erlang, "beryl_work_queue_ffi", "take")
pub fn take(queue: Queue(message)) -> Result(#(Reservation, message), TakeError)

/// Take the first eligible item without changing the order of other items.
/// Target close controls remain pending until a normal `take` reaches them.
@external(erlang, "beryl_work_queue_ffi", "take_matching")
pub fn take_matching(
  queue: Queue(message),
  eligible: fn(message) -> Bool,
) -> Result(#(Reservation, message), Nil)

/// Take eligible work using a stable eligibility key.
/// For the same key, existing messages must keep the same eligibility. This
/// avoids inspecting skipped messages again when producers append new work.
/// Change the key whenever eligibility changes. Normal takes and pending
/// removals reset the cursor. Target close controls remain for normal `take`.
@external(erlang, "beryl_work_queue_ffi", "take_matching_for")
pub fn take_matching_for(
  queue: Queue(message),
  key: key,
  eligible: fn(message) -> Bool,
) -> Result(#(Reservation, message), Nil)

/// Complete or cancel a reservation. Repeated releases are harmless.
@external(erlang, "beryl_work_queue_ffi", "release")
pub fn release(queue: Queue(message), reservation: Reservation) -> Nil

/// Stop admitting work. Existing reservations remain available to drain.
@external(erlang, "beryl_work_queue_ffi", "close")
pub fn close(queue: Queue(message)) -> Nil

/// Read occupancy and oldest outstanding age without asking the owner.
@external(erlang, "beryl_work_queue_ffi", "snapshot")
pub fn snapshot(queue: Queue(message)) -> Result(Occupancy, AdmissionError)
