/// Return the absolute value through Erlang's built-in function.
@external(erlang, "erlang", "abs")
pub fn absolute(value: Int) -> Int

/// Add one as a control for source coverage.
pub fn add_one(value: Int) -> Int {
  value + 1
}
