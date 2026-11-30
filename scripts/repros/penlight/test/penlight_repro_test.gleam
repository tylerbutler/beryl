import gleeunit
import penlight_repro

/// Run the three tests with the baseline runner.
pub fn main() -> Nil {
  gleeunit.main()
}

@external(erlang, "penlight_repro_ffi", "raise_with_stack")
fn raise_with_stack() -> Nil

@external(erlang, "penlight_repro_ffi", "stack_functions")
fn stack_functions(action: fn() -> Nil) -> List(String)

@external(erlang, "penlight_repro_ffi", "on_peer")
fn on_peer(action: fn() -> Int) -> Int

/// Keep only the explicit original frame when a callback raises.
pub fn exception_stack_test() -> Nil {
  let functions = stack_functions(fn() { raise_with_stack() })
  assert functions == ["failure"]
}

/// Run a local Gleam closure on a peer that loads the on-disk modules.
pub fn peer_callback_test() -> Nil {
  let value = on_peer(fn() { 42 })
  assert value == 42
}

/// Execute the external operation and the ordinary Gleam control.
pub fn external_coverage_test() -> Nil {
  assert penlight_repro.absolute(-42) == 42
  assert penlight_repro.add_one(41) == 42
}
