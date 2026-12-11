//// Work-queue boundaries, admission errors, occupancy snapshots, and capacity
//// limits for overload protection across `beryl`.

/// Identifies which queue or batch boundary rejected work or reported
/// occupancy.
pub type Boundary {
  /// Shared app-dispatch router queue.
  RouterQueue
  /// Per-socket inbox queue.
  SocketQueue
  /// Per-channel worker queue.
  WorkerQueue
  /// Presence actor work queue.
  PresenceQueue
  /// Per-connection outbound frame queue.
  ConnectionQueue
  /// Batch of callback effects returned from one update step.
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
    /// Queue boundary that rejected admission.
    boundary: Boundary,
  )
  /// A single work item exceeded the queue's maximum byte limit.
  ItemTooLarge(
    /// Queue boundary whose byte limit was exceeded.
    boundary: Boundary,
  )
}

/// Errors returned by synchronous calls backed by an admission-controlled queue.
pub type CallError {
  /// The request could not be admitted to the target queue.
  AdmissionRejected(AdmissionError)
  /// The request was admitted, but no reply arrived before the timeout elapsed.
  RequestTimedOut
  /// The owning process exited or became unreachable while handling the call.
  OwnerUnavailable
  /// The caller supplied a non-positive timeout value.
  RequestInvalidTimeout(
    /// The rejected timeout duration in milliseconds.
    timeout_milliseconds: Int,
  )
}

/// Point-in-time queue usage and rejection counters for a single `Boundary`.
pub type Occupancy {
  Occupancy(
    /// Queue boundary this snapshot describes.
    boundary: Boundary,
    /// Number of queued items currently waiting.
    items: Int,
    /// Total estimated bytes of queued items currently waiting.
    bytes: Int,
    /// Configured maximum item count.
    max_items: Int,
    /// Configured maximum byte total.
    max_bytes: Int,
    /// Peak observed queued item count.
    high_items: Int,
    /// Peak observed queued byte total.
    high_bytes: Int,
    /// Cumulative number of items rejected at admission.
    rejected: Int,
    /// Cumulative number of queued items cancelled before execution.
    cancelled: Int,
    /// Age in milliseconds of the oldest queued item, or `0` when empty.
    oldest_age_milliseconds: Int,
  )
}

/// Validation errors returned by `limits`.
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
