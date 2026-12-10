//// Single-use atomic admission token used to arbitrate races between a
//// caller timing out and the router actor admitting a newly started socket.
////
//// Backed by one `rasa/atomic` word transitioning strictly once from
//// `pending (0)` to either `claimed (1)` or `cancelled (2)`.

import gleam/erlang/process
import rasa/atomic

const pending_state = 0

const claimed_state = 1

const cancelled_state = 2

/// Opaque one-shot admission token bound to the `owner` PID that created it.
pub opaque type Token {
  Token(state: atomic.Atomic, owner: process.Pid)
}

/// Allocates a new `Token` in the pending state owned by `process.self()`.
pub fn new() -> Token {
  Token(state: atomic.new(), owner: process.self())
}

/// Returns the PID that created `token`.
pub fn owner(token: Token) -> process.Pid {
  token.owner
}

/// Attempts to transition `token` from pending to cancelled.
///
/// Returns `True` if this call won the transition (meaning the consumer did
/// not and will not claim it), or `False` if already claimed or cancelled.
pub fn cancel(token: Token) -> Bool {
  atomic.compare_exchange(token.state, pending_state, cancelled_state)
  == Ok(Nil)
}

/// Attempts to transition `token` from pending to claimed, succeeding only if
/// `owner` is still alive and no cancellation or prior claim won the CAS.
pub fn claim_if_owner_alive(token: Token) -> Bool {
  process.is_alive(token.owner)
  && atomic.compare_exchange(token.state, pending_state, claimed_state)
  == Ok(Nil)
}

/// Non-mutating check returning `True` if `owner` is alive and `token` is
/// still pending.
pub fn pending_if_owner_alive(token: Token) -> Bool {
  process.is_alive(token.owner) && pending(token)
}

/// Non-mutating check returning `True` if `token` is still in the pending
/// state.
pub fn pending(token: Token) -> Bool {
  atomic.get(token.state) == pending_state
}
