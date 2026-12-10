//// Single-use atomic admission token that arbitrates races between a caller
//// timing out and the router actor admitting a new socket.
////
//// Each token holds one `rasa/atomic` word that transitions at most once from
//// `pending_state` (`0`) to either `claimed_state` (`1`) or
//// `cancelled_state` (`2`).

import gleam/erlang/process
import rasa/atomic

const pending_state = 0

const claimed_state = 1

const cancelled_state = 2

/// One-shot admission token tied to the `owner` PID that allocated it.
pub opaque type Token {
  Token(state: atomic.Atomic, owner: process.Pid)
}

/// Allocates a `Token` in `pending_state` owned by `process.self()`.
pub fn new() -> Token {
  Token(state: atomic.new(), owner: process.self())
}

/// Returns the PID that allocated `token`.
pub fn owner(token: Token) -> process.Pid {
  token.owner
}

/// Transitions `token` from `pending_state` to `cancelled_state`.
///
/// Returns `True` when this call wins the compare-and-exchange (so no consumer
/// has claimed or can later claim `token`), or `False` when `token` was
/// already claimed or cancelled.
pub fn cancel(token: Token) -> Bool {
  atomic.compare_exchange(token.state, pending_state, cancelled_state)
  == Ok(Nil)
}

/// Transitions `token` from `pending_state` to `claimed_state` when
/// `token.owner` is alive and no cancellation or earlier claim won the
/// compare-and-exchange.
///
/// Checking `process.is_alive(token.owner)` first avoids claiming a token
/// whose owning transport process already exited before cancelling.
pub fn claim_if_owner_alive(token: Token) -> Bool {
  process.is_alive(token.owner)
  && atomic.compare_exchange(token.state, pending_state, claimed_state)
  == Ok(Nil)
}

/// Returns `True` when `token.owner` is alive and `token` is still in
/// `pending_state`, without changing token state.
pub fn pending_if_owner_alive(token: Token) -> Bool {
  process.is_alive(token.owner) && pending(token)
}

/// Returns `True` when `token` is still in `pending_state`, without changing
/// token state.
pub fn pending(token: Token) -> Bool {
  atomic.get(token.state) == pending_state
}
