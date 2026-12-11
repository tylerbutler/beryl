//// Work-queue boundaries, admission errors, occupancy snapshots, and capacity
//// limits for overload protection across beryl.
////
//// Counts include queued and executing work. Accounted payload bytes are not
//// a measurement of BEAM heap memory. Typed messages, closures, application
//// state, raw PubSub delivery, and transport buffers are outside byte limits.

/// Identifies which queue or batch boundary rejected work or reported
/// occupancy.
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

/// Errors returned when work cannot be admitted into a queue or boundary.
pub type AdmissionError {
  /// The owning process or queue handle is not running or is on another node.
  Unavailable
  /// The target queue or channel has been closed.
  Closed
  /// The queue reached its item or byte limit.
  Overloaded(
    /// The boundary whose capacity would be exceeded.
    boundary: Boundary,
  )
  /// A single work item exceeded the queue's maximum byte limit.
  ItemTooLarge(
    /// Queue boundary whose byte limit was exceeded.
    boundary: Boundary,
  )
}

/// A time-limited request failed before admission or while awaiting completion.
///
/// Exhaustive matches must include `RequestInvalidTimeout`. Internal callers
/// with fixed valid timeouts must still preserve this error when forwarding it.
pub type CallError {
  /// The request could not be admitted to the target queue.
  AdmissionRejected(AdmissionError)
  /// The request was admitted, but no reply arrived before the timeout elapsed.
  RequestTimedOut
  /// The owning process exited or became unreachable while handling the call.
  OwnerUnavailable
  /// A public call timeout is outside 1..4_294_967_295 ms. No work was admitted.
  RequestInvalidTimeout(
    /// The rejected timeout duration in milliseconds.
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
    /// Total estimated bytes of queued items currently waiting.
    bytes: Int,
    /// The configured maximum accounted item count.
    max_items: Int,
    /// The configured maximum accounted payload bytes.
    max_bytes: Int,
    /// The highest accounted item count since this queue was created.
    high_items: Int,
    /// The highest accounted byte count since this queue was created.
    high_bytes: Int,
    /// Cumulative number of items rejected at admission.
    rejected: Int,
    /// The number of cancelled pending items and reclaimed reservations.
    cancelled: Int,
    /// Age in milliseconds of the oldest queued item, or `0` when empty.
    oldest_age_milliseconds: Int,
  )
}

/// A queue limit must be positive.
pub type LimitError {
  /// The item limit was zero or negative.
  InvalidItemLimit
  /// The byte limit was zero or negative.
  InvalidByteLimit
}

/// Validated positive item and byte capacity limits for a work queue.
pub opaque type Limits {
  Limits(items: Int, bytes: Int)
}

/// Validates and constructs positive queue capacity `Limits`.
///
/// Returns `Error(InvalidItemLimit)` when `items <= 0`, or
/// `Error(InvalidByteLimit)` when `bytes <= 0`.
///
/// ## Examples
///
/// ```gleam
/// import beryl
/// import beryl/overload
/// import beryl/wire
///
/// let assert Ok(router_limits) =
///   overload.limits(items: 512, bytes: 4_194_304)
/// let _app_config =
///   beryl.config(wire.phoenix_codec())
///   |> beryl.with_router_queue_limits(router_limits)
/// ```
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

/// Returns the default limits for shared queues such as the router and
/// presence queues: `4096` items and `33_554_432` bytes (32 MiB).
pub fn shared_limits() -> Limits {
  Limits(4096, 33_554_432)
}

/// Returns the default limits for per-socket queues: `1024` items and
/// `8_388_608` bytes (8 MiB).
pub fn socket_limits() -> Limits {
  Limits(1024, 8_388_608)
}

/// Returns the default limits for channel worker queues: `256` items and
/// `8_388_608` bytes (8 MiB).
pub fn worker_limits() -> Limits {
  Limits(256, 8_388_608)
}

/// Returns the maximum item count in `limits`.
pub fn max_items(limits: Limits) -> Int {
  limits.items
}

/// Returns the maximum byte total in `limits`.
pub fn max_bytes(limits: Limits) -> Int {
  limits.bytes
}

/// Formats an `AdmissionError` as a short human-readable message.
///
/// ## Examples
///
/// ```gleam
/// import beryl/overload
///
/// overload.describe(overload.Overloaded(overload.RouterQueue))
/// // -> "work queue full"
/// ```
pub fn describe(error: AdmissionError) -> String {
  case error {
    Unavailable -> "owner unavailable"
    Closed -> "target closed"
    Overloaded(_) -> "work queue full"
    ItemTooLarge(_) -> "work item exceeds its size limit"
  }
}
