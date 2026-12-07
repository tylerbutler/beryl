//// Admission limits for local beryl work.
////
//// Counts include queued and executing work. Accounted payload bytes are not
//// a measurement of BEAM heap memory. Typed messages, closures, application
//// state, raw PubSub delivery, and transport buffers are outside byte limits.

/// A local admission boundary. These values are also telemetry labels.
pub type Boundary {
  /// Work awaiting or executing runtime routing.
  RouterQueue
  /// Work retained for one socket, including suspended work and reports.
  SocketQueue
  /// Input retained for a topic worker.
  WorkerQueue
  /// Presence mutations awaiting or executing application.
  PresenceQueue
  /// Connection admission work, including reserved cancellation work.
  ConnectionQueue
  /// The complete set of effects returned by one application callback.
  CallbackBatch
}

/// Work was not admitted, or a callback's complete result was rejected.
pub type AdmissionError {
  /// The admission owner is unavailable.
  Unavailable
  /// The target no longer accepts work.
  Closed
  /// Admitting this work would exceed the boundary's capacity.
  Overloaded(
    /// The boundary whose capacity would be exceeded.
    boundary: Boundary,
  )
  /// This work item exceeds the boundary's individual size limit.
  ItemTooLarge(
    /// The boundary that rejected the item.
    boundary: Boundary,
  )
}

/// A time-limited request failed before admission or while awaiting completion.
///
/// Exhaustive matches must include `RequestInvalidTimeout`. Internal callers
/// with fixed valid timeouts must still preserve this error when forwarding it.
pub type CallError {
  /// Admission rejected the request before execution.
  AdmissionRejected(AdmissionError)
  /// A timeout does not prove that the operation was not applied.
  RequestTimedOut
  /// The owner became unavailable while the request awaited completion.
  OwnerUnavailable
  /// A public call timeout is outside 1..4_294_967_295 ms. No work was admitted.
  RequestInvalidTimeout(
    /// The rejected timeout in milliseconds.
    timeout_milliseconds: Int,
  )
}

/// Owner-independent accounting. Bytes exclude opaque function environments.
/// `cancelled` counts removed pending work and reclaimed abandoned reservations.
/// Age is in milliseconds.
pub type Occupancy {
  /// A snapshot of current counts and cumulative queue statistics.
  Occupancy(
    /// The admission boundary measured by this snapshot.
    boundary: Boundary,
    /// Current accounted items, including queued and executing work.
    items: Int,
    /// Current accounted payload bytes.
    bytes: Int,
    /// The configured maximum accounted item count.
    max_items: Int,
    /// The configured maximum accounted payload bytes.
    max_bytes: Int,
    /// The highest accounted item count since this queue was created.
    high_items: Int,
    /// The highest accounted byte count since this queue was created.
    high_bytes: Int,
    /// The number of rejected admission attempts.
    rejected: Int,
    /// The number of cancelled pending items and reclaimed reservations.
    cancelled: Int,
    /// Age of the oldest retained work in milliseconds, or zero when empty.
    oldest_age_milliseconds: Int,
  )
}

/// A queue limit must be positive.
pub type LimitError {
  /// The item limit is zero or negative.
  InvalidItemLimit
  /// The byte limit is zero or negative.
  InvalidByteLimit
}

/// Positive count and accounted-payload limits.
pub opaque type Limits {
  Limits(items: Int, bytes: Int)
}

/// Construct finite limits. Zero does not disable queue admission.
pub fn limits(
  items items: Int,
  bytes bytes: Int,
) -> Result(Limits, LimitError) {
  case items > 0, bytes > 0 {
    False, _ -> Error(InvalidItemLimit)
    True, False -> Error(InvalidByteLimit)
    True, True -> Ok(Limits(items, bytes))
  }
}

/// Default router or presence mutation limits.
pub fn shared_limits() -> Limits {
  Limits(4096, 33_554_432)
}

/// Default socket limits, including suspended work and pending reports.
pub fn socket_limits() -> Limits {
  Limits(1024, 8_388_608)
}

/// Default topic-worker input limits.
pub fn worker_limits() -> Limits {
  Limits(256, 8_388_608)
}

/// Maximum outstanding items.
pub fn max_items(limits: Limits) -> Int {
  limits.items
}

/// Maximum accounted payload bytes.
pub fn max_bytes(limits: Limits) -> Int {
  limits.bytes
}

/// Describe an admission failure without including application data.
pub fn describe(error: AdmissionError) -> String {
  case error {
    Unavailable -> "owner unavailable"
    Closed -> "target closed"
    Overloaded(_) -> "work queue full"
    ItemTooLarge(_) -> "work item exceeds its size limit"
  }
}
