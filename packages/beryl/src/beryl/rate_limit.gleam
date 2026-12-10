//// Monotonic-clock token bucket for per-socket frame, join, message, and
//// per-IP connection rate limiting.
////
//// Credit is stored in integer nanoseconds (`tokens_ns`) so refills avoid
//// floating-point rounding drift. One token costs
//// `1_000_000_000 / max(per_second, 1)` nanoseconds, and capacity caps at
//// `burst * ns_per_token`.

import gleam/int
import rasa/monotonic

/// Reads the BEAM monotonic clock in nanoseconds.
fn monotonic_time_ns() -> Int {
  monotonic.time(monotonic.Nanosecond)
}

// ── Configuration ───────────────────────────────────────────────────────────

/// Refill rate and burst capacity for a `Bucket`.
pub type RateLimitConfig {
  RateLimitConfig(
    /// Sustained tokens refilled per second.
    per_second: Int,
    /// Maximum tokens held in the bucket at once.
    burst: Int,
  )
}

/// Builds a `RateLimitConfig`, defaulting `burst` to `per_second` when
/// `burst` is `0`.
pub fn config(per_second per_second: Int, burst burst: Int) -> RateLimitConfig {
  let effective_burst = case burst {
    0 -> per_second
    configured_burst -> configured_burst
  }
  RateLimitConfig(per_second: per_second, burst: effective_burst)
}

// ── Token bucket ────────────────────────────────────────────────────────────

/// Immutable token bucket state tracking current nanosecond credit, maximum
/// credit, per-token cost, and last refill timestamp.
pub opaque type Bucket {
  Bucket(
    tokens_ns: Int,
    max_tokens_ns: Int,
    ns_per_token: Int,
    last_refill_ns: Int,
  )
}

/// Nanoseconds in one second (`10^9`).
const one_second_ns = 1_000_000_000

/// Allocates a full `Bucket` at the current monotonic nanosecond timestamp
/// with `config.burst` tokens available right away.
pub fn new_bucket(config: RateLimitConfig) -> Bucket {
  let ns_per_token = one_second_ns / int.max(config.per_second, 1)
  Bucket(
    tokens_ns: config.burst * ns_per_token,
    max_tokens_ns: config.burst * ns_per_token,
    ns_per_token: ns_per_token,
    last_refill_ns: monotonic_time_ns(),
  )
}

/// Refills `bucket` from elapsed monotonic time and attempts to spend one
/// token.
///
/// Returns `#(updated_bucket, Ok(Nil))` when at least `ns_per_token` credit is
/// available, or `#(refilled_bucket, Error(Nil))` when the bucket lacks a full
/// token.
pub fn take(bucket: Bucket) -> #(Bucket, Result(Nil, Nil)) {
  let bucket = refill(bucket)
  case bucket.tokens_ns >= bucket.ns_per_token {
    True -> #(
      Bucket(..bucket, tokens_ns: bucket.tokens_ns - bucket.ns_per_token),
      Ok(Nil),
    )
    False -> #(bucket, Error(Nil))
  }
}

/// Adds positive elapsed nanoseconds since `bucket.last_refill_ns`, capped at
/// `bucket.max_tokens_ns`. Leaves `bucket` unchanged if the clock has not
/// advanced.
fn refill(bucket: Bucket) -> Bucket {
  let now = monotonic_time_ns()
  let elapsed = now - bucket.last_refill_ns
  case elapsed > 0 {
    False -> bucket
    True -> {
      let new_tokens = int.min(bucket.tokens_ns + elapsed, bucket.max_tokens_ns)
      Bucket(..bucket, tokens_ns: new_tokens, last_refill_ns: now)
    }
  }
}
