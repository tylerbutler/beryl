
import beryl/overload.{
  type AdmissionError, type Boundary, type Limits, type Occupancy,
}
import gleam/erlang/process.{type Name, type Timer}
import gleam/option
import gleam/result

pub type Queue(message)

pub type Reservation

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

@external(erlang, "beryl_work_queue_ffi", "name")
pub fn name(queue: Queue(message), name: Name(message)) -> Nil

@external(erlang, "beryl_work_queue_ffi", "lookup")
pub fn lookup(name: Name(message)) -> Result(Queue(message), AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "is_open")
pub fn is_open(queue: Queue(message)) -> Bool

@external(erlang, "beryl_work_queue_ffi", "close_with_error")
pub fn close_with_error(queue: Queue(message), error: AdmissionError) -> Bool

@external(erlang, "beryl_work_queue_ffi", "close_reason")
pub fn close_reason(queue: Queue(message)) -> option.Option(AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "register_target")
pub fn register_target(
  owner: Queue(message),
  key: String,
  target: Queue(message),
) -> Nil

@external(erlang, "beryl_work_queue_ffi", "remove_target")
pub fn remove_target(owner: Queue(message), key: String) -> Nil

@external(erlang, "beryl_work_queue_ffi", "close_target")
pub fn close_target(owner: Queue(message), key: String) -> Nil

@external(erlang, "beryl_work_queue_ffi", "call")
pub fn call(
  queue: Queue(message),
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
) -> Result(reply, overload.CallError)

@external(erlang, "beryl_work_queue_ffi", "call_with_cleanup")
pub fn call_with_cleanup(
  queue: Queue(message),
  key: key,
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
  cleanup: message,
) -> Result(reply, overload.CallError)

@external(erlang, "beryl_work_queue_ffi", "call_reserved")
pub fn call_reserved(
  queue: Queue(message),
  reservation: Reservation,
  timeout_ms: Int,
  request: fn(fn(reply) -> Nil) -> message,
) -> Result(reply, overload.CallError)

@external(erlang, "beryl_work_queue_ffi", "publish")
pub fn publish(
  queue: Queue(message),
  message: message,
  bytes: Int,
) -> Result(Reservation, AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "publish_value")
pub fn publish_value(
  queue: Queue(message),
  message: message,
) -> Result(Reservation, AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "validate")
pub fn validate(
  value: value,
  max_bytes: Int,
  boundary: Boundary,
) -> Result(Nil, AdmissionError)

pub fn send(
  queue: Queue(message),
  message: message,
) -> Result(Nil, AdmissionError) {
  publish_value(queue, message) |> result.map(fn(_) { Nil })
}

@external(erlang, "beryl_work_queue_ffi", "retain")
pub fn retain(
  queue: Queue(message),
  value: value,
) -> Result(Reservation, AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "retain_output")
pub fn retain_output(
  queue: Queue(message),
  value: value,
) -> Result(Reservation, AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "attach_cleanup")
pub fn attach_cleanup(
  queue: Queue(message),
  reservation: Reservation,
  cleanup: fn() -> Nil,
) -> Result(Nil, AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "recover")
pub fn recover(queue: Queue(message)) -> Nil

@external(erlang, "beryl_work_queue_ffi", "recover_active")
pub fn recover_active(queue: Queue(message)) -> Nil

@external(erlang, "beryl_work_queue_ffi", "resize")
pub fn resize(
  queue: Queue(message),
  reservation: Reservation,
  value: value,
) -> Result(Nil, AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "publish_reserved")
pub fn publish_reserved(
  queue: Queue(message),
  reservation: Reservation,
  message: message,
) -> Result(Reservation, AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "release_producer")
pub fn release_producer(queue: Queue(message), producer: process.Pid) -> Nil

@external(erlang, "beryl_work_queue_ffi", "publish_with_cleanup")
pub fn publish_with_cleanup(
  queue: Queue(message),
  key: key,
  message: message,
  cleanup: message,
) -> Result(Reservation, AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "activate_cleanup")
pub fn activate_cleanup(
  queue: Queue(message),
  key: key,
) -> Result(Nil, AdmissionError)

@external(erlang, "beryl_work_queue_ffi", "take")
pub fn take(queue: Queue(message)) -> Result(#(Reservation, message), TakeError)

@external(erlang, "beryl_work_queue_ffi", "take_matching")
pub fn take_matching(
  queue: Queue(message),
  eligible: fn(message) -> Bool,
) -> Result(#(Reservation, message), Nil)

@external(erlang, "beryl_work_queue_ffi", "take_matching_for")
pub fn take_matching_for(
  queue: Queue(message),
  key: key,
  eligible: fn(message) -> Bool,
) -> Result(#(Reservation, message), Nil)

@external(erlang, "beryl_work_queue_ffi", "release")
pub fn release(queue: Queue(message), reservation: Reservation) -> Nil

@external(erlang, "beryl_work_queue_ffi", "close")
pub fn close(queue: Queue(message)) -> Nil

@external(erlang, "beryl_work_queue_ffi", "snapshot")
pub fn snapshot(queue: Queue(message)) -> Result(Occupancy, AdmissionError)
