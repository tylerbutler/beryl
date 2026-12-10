
import gleam/erlang/process
import rasa/atomic

const pending_state = 0

const claimed_state = 1

const cancelled_state = 2

pub opaque type Token {
  Token(state: atomic.Atomic, owner: process.Pid)
}

pub fn new() -> Token {
  Token(state: atomic.new(), owner: process.self())
}

pub fn owner(token: Token) -> process.Pid {
  token.owner
}

pub fn cancel(token: Token) -> Bool {
  atomic.compare_exchange(token.state, pending_state, cancelled_state)
  == Ok(Nil)
}

pub fn claim_if_owner_alive(token: Token) -> Bool {
  process.is_alive(token.owner)
  && atomic.compare_exchange(token.state, pending_state, claimed_state)
  == Ok(Nil)
}

pub fn pending_if_owner_alive(token: Token) -> Bool {
  process.is_alive(token.owner) && pending(token)
}

pub fn pending(token: Token) -> Bool {
  atomic.get(token.state) == pending_state
}
