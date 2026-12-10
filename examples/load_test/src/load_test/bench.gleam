
import envoy
import gleam/int
import gleam/result

pub fn environment_integer(name: String, default: Int) -> Int {
  envoy.get(name)
  |> result.try(int.parse)
  |> result.unwrap(default)
}

pub fn callback_elapsed_us() -> Int {
  environment_integer("BENCH_CALLBACK_ELAPSED_US", 0)
}

pub fn use_channel_layer() -> Bool {
  envoy.get("BERYL_API") == Ok("channel")
}

@external(erlang, "load_test_bench_ffi", "wait_elapsed")
pub fn wait_elapsed(microseconds: Int) -> Nil
