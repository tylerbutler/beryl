//// Lock-free per-connection outbound frame and byte budget used by
//// `beryl/transport/server` to protect WebSocket connection mailboxes from
//// stalled clients.
////
//// Packs both counters into one signed 64-bit `rasa/atomic` word:
//// `state = frames * 2^40 + reserved_bytes` (so `max_bytes < 2^40` and
//// `max_frames < 2^23`). A negative value (`-1`) marks the budget permanently
//// closed so overflow or shutdown halts further sends atomically.

import gleam/bool
import gleam/erlang/process
import gleam/int
import rasa/atomic

const bytes_per_frame = 1_099_511_627_776

const closed_state = -1

/// Opaque atomic frame-and-byte budget shared between outbound senders and the
/// WebSocket connection writer process.
pub opaque type Budget {
  Budget(state: atomic.Atomic)
}

/// Allocates a new open `Budget` initialized to zero frames and zero bytes.
pub fn new() -> Budget {
  Budget(atomic.new())
}

/// Atomically reserves one frame and `bytes` within `(max_frames, max_bytes)`
/// and sends `message` to `subject`.
///
/// Returns `True` if the reservation succeeded and `message` was sent. If the
/// budget is already closed or this send would exceed either limit, closes the
/// budget permanently and returns `False` without sending `message`.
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

fn close_and_reject(budget: Budget, state: Int) -> Bool {
  close_from(budget, state)
  False
}

/// Releases one frame and `bytes` after the connection process finishes
/// writing an outbound frame. No-op once `budget` is closed.
pub fn release(budget: Budget, bytes: Int) -> Nil {
  release_from(budget, bytes, atomic.get(budget.state))
}

fn release_from(budget: Budget, bytes: Int, state: Int) -> Nil {
  use <- bool.guard(when: state < 0, return: Nil)
  let next_state = int.max(state - bytes_per_frame - bytes, 0)
  case atomic.compare_exchange(budget.state, state, next_state) {
    Ok(Nil) -> Nil
    Error(actual) -> release_from(budget, bytes, actual)
  }
}

/// Transitions `budget` to closed and sends `message` (typically `Close`) to
/// `subject` at most once. No-op if `budget` is already closed.
pub fn close_and_send(
  budget: Budget,
  subject: process.Subject(message),
  message: message,
) -> Nil {
  close_and_send_from(budget, subject, message, atomic.get(budget.state))
}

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

/// Transitions `budget` to closed without sending a message, rejecting all
/// future `reserve_and_send` calls.
pub fn cancel(budget: Budget) -> Nil {
  close_from(budget, atomic.get(budget.state))
}

fn close_from(budget: Budget, state: Int) -> Nil {
  use <- bool.guard(when: state < 0, return: Nil)
  case atomic.compare_exchange(budget.state, state, closed_state) {
    Ok(Nil) -> Nil
    Error(actual) -> close_from(budget, actual)
  }
}
