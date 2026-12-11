//// Lock-free per-connection outbound frame and byte budget used by
//// `beryl/transport/server` to protect WebSocket connection mailboxes from
//// slow or stalled clients.
////
//// Both counters pack into one signed 64-bit `rasa/atomic` word:
//// `state = frames * 2^40 + reserved_bytes` (requiring `max_bytes < 2^40` and
//// `max_frames < 2^23`). Writing `closed_state` (`-1`) closes the budget so
//// an overflow or disconnect rejects every later send and preserves frame
//// ordering instead of dropping one frame and allowing later frames through.

import gleam/bool
import gleam/erlang/process
import gleam/int
import rasa/atomic

/// Bit stride separating the frame count (upper bits) from reserved bytes
/// (lower 40 bits): `2^40`.
const bytes_per_frame = 1_099_511_627_776

/// Terminal sentinel written to the atomic word once the budget closes.
const closed_state = -1

/// Shared atomic frame-and-byte budget coordinating outbound senders and the
/// WebSocket connection writer process.
pub opaque type Budget {
  Budget(state: atomic.Atomic)
}

/// Allocates an open `Budget` with zero reserved frames and zero reserved
/// bytes.
pub fn new() -> Budget {
  Budget(atomic.new())
}

/// Reserves one frame and `bytes` within `(max_frames, max_bytes)` in one CAS
/// step, then sends `message` to `subject`.
///
/// Returns `True` when the reservation succeeds and `message` is sent. When
/// `budget` is already closed or the reservation exceeds either limit, closes
/// `budget` and returns `False` without sending `message`.
pub fn reserve_and_send(
  budget: Budget,
  subject: process.Subject(message),
  message: message,
  bytes: Int,
  max_frames: Int,
  max_bytes: Int,
) -> Bool {
  reserve_and_send_from(
    budget,
    subject,
    message,
    bytes,
    max_frames,
    max_bytes,
    atomic.get(budget.state),
  )
}

/// CAS retry loop backing `reserve_and_send`.
fn reserve_and_send_from(
  budget: Budget,
  subject: process.Subject(message),
  message: message,
  bytes: Int,
  max_frames: Int,
  max_bytes: Int,
  state: Int,
) -> Bool {
  use <- bool.guard(when: state < 0, return: False)
  let frames = state / bytes_per_frame
  let reserved_bytes = state % bytes_per_frame
  use <- bool.lazy_guard(
    when: frames + 1 > max_frames || reserved_bytes + bytes > max_bytes,
    return: fn() { close_and_reject(budget, state) },
  )

  let next_state = state + bytes_per_frame + bytes
  case atomic.compare_exchange(budget.state, state, next_state) {
    Ok(Nil) -> {
      process.send(subject, message)
      True
    }
    Error(actual) ->
      reserve_and_send_from(
        budget,
        subject,
        message,
        bytes,
        max_frames,
        max_bytes,
        actual,
      )
  }
}

/// Closes `budget` after an overflow check fails and returns `False`.
fn close_and_reject(budget: Budget, state: Int) -> Bool {
  close_from(budget, state)
  False
}

/// Subtracts one frame and `bytes` after the connection writer finishes
/// sending a frame. Does nothing when `budget` is already closed.
pub fn release(budget: Budget, bytes: Int) -> Nil {
  release_from(budget, bytes, atomic.get(budget.state))
}

/// CAS retry loop backing `release`, clamping the packed counter at zero.
fn release_from(budget: Budget, bytes: Int, state: Int) -> Nil {
  use <- bool.guard(when: state < 0, return: Nil)
  let next_state = int.max(state - bytes_per_frame - bytes, 0)
  case atomic.compare_exchange(budget.state, state, next_state) {
    Ok(Nil) -> Nil
    Error(actual) -> release_from(budget, bytes, actual)
  }
}

/// Closes `budget` and sends `message` (such as a transport `Close` signal) to
/// `subject` at most once. Does nothing if another caller already closed
/// `budget`.
pub fn close_and_send(
  budget: Budget,
  subject: process.Subject(message),
  message: message,
) -> Nil {
  close_and_send_from(budget, subject, message, atomic.get(budget.state))
}

/// CAS retry loop backing `close_and_send`.
fn close_and_send_from(
  budget: Budget,
  subject: process.Subject(message),
  message: message,
  state: Int,
) -> Nil {
  use <- bool.guard(when: state < 0, return: Nil)
  case atomic.compare_exchange(budget.state, state, closed_state) {
    Ok(Nil) -> process.send(subject, message)
    Error(actual) -> close_and_send_from(budget, subject, message, actual)
  }
}

/// Closes `budget` without sending a notification, causing all future
/// `reserve_and_send` calls to return `False`.
pub fn cancel(budget: Budget) -> Nil {
  close_from(budget, atomic.get(budget.state))
}

/// CAS retry loop writing `closed_state` into `budget.state`.
fn close_from(budget: Budget, state: Int) -> Nil {
  use <- bool.guard(when: state < 0, return: Nil)
  case atomic.compare_exchange(budget.state, state, closed_state) {
    Ok(Nil) -> Nil
    Error(actual) -> close_from(budget, actual)
  }
}
