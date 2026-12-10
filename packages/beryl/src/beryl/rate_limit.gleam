
import gleam/int
import rasa/monotonic

fn monotonic_time_ns() -> Int {
  monotonic.time(monotonic.Nanosecond)
}

// ── Configuration ───────────────────────────────────────────────────────────

pub type RateLimitConfig {
  RateLimitConfig(
    per_second: Int,
    burst: Int,
  )
}

pub fn config(per_second per_second: Int, burst burst: Int) -> RateLimitConfig {
  let effective_burst = case burst {
    0 -> per_second
    configured_burst -> configured_burst
  }
  RateLimitConfig(per_second: per_second, burst: effective_burst)
}

// ── Token bucket ────────────────────────────────────────────────────────────

pub opaque type Bucket {
  Bucket(
    tokens_ns: Int,
    max_tokens_ns: Int,
    ns_per_token: Int,
    last_refill_ns: Int,
  )
}

const one_second_ns = 1_000_000_000

pub fn new_bucket(config: RateLimitConfig) -> Bucket {
  let ns_per_token = one_second_ns / int.max(config.per_second, 1)
  Bucket(
    tokens_ns: config.burst * ns_per_token,
    max_tokens_ns: config.burst * ns_per_token,
    ns_per_token: ns_per_token,
    last_refill_ns: monotonic_time_ns(),
  )
}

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
