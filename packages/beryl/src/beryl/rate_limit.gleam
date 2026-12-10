//// Pure monotonic-clock token bucket used for per-socket frame, join, and
//// message rate limiting.
////
//// Stores remaining credit in nanoseconds (`tokens_ns`) so refills use exact
//// integer arithmetic without floating-point drift.

import gleam/int
import rasa/monotonic

fn monotonic_time_ns() -> Int {
  monotonic.time(monotonic.Nanosecond)
}

// ── Configuration ───────────────────────────────────────────────────────────

/// Sustained refill rate and burst capacity for a `Bucket`.
pub type RateLimitConfig {
  RateLimitConfig(
    /// Sustained tokens refilled per second.
    per_second: Int,
    /// Maximum tokens accumulated in the bucket at once.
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

/// Immutable token bucket state storing current nanosecond credit, capacity,
/// per-token cost (`1_000_000_000 / max(per_second, 1)`), and last refill time.
pub opaque type Bucket {
  Bucket(
    tokens_ns: Int,
    max_tokens_ns: Int,
    ns_per_token: Int,
    last_refill_ns: Int,
  )
}

const one_second_ns = 1_000_000_000

/// Creates a full `Bucket` initialized at the current monotonic nanosecond
/// clock with `config.burst` tokens available immediately.
pub fn new_bucket(config: RateLimitConfig) -> Bucket {
  let ns_per_token = one_second_ns / int.max(config.per_second, 1)
  Bucket(
    tokens_ns: config.burst * ns_per_token,
    max_tokens_ns: config.burst * ns_per_token,
    ns_per_token: ns_per_token,
    last_refill_ns: monotonic_time_ns(),
  )
}

/// Refills `bucket` according to elapsed monotonic time and attempts to
/// consume one token.
///
/// Returns `#(updated_bucket, Ok(Nil))` when a token is available, or
/// `#(refilled_bucket, Error(Nil))` when the bucket is empty.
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
