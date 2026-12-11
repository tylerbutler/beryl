//// Runtime occupancy and connection-count snapshots for `beryl.Sockets`.
////
//// Snapshots are point-in-time values as observed by the runtime process
//// servicing the request. Counts may lag in-flight connect and disconnect
//// notifications that have not yet reached that process, so they are
//// eventually consistent rather than exact at the instant of the call. They
//// are intended for operational polling, not as an event stream. Start with
//// roughly once-per-second polling or less, then measure the observation load
//// for your workload.

import beryl
import beryl/overload

/// Returns a point-in-time `overload.Occupancy` snapshot of the runtime's
/// router work queue.
///
/// ## Examples
///
/// ```gleam
/// import beryl/snapshot
///
/// let _queue_usage = case snapshot.queue(sockets) {
///   Ok(occupancy) -> #(occupancy.items, occupancy.max_items)
///   Error(_) -> #(0, 0)
/// }
/// ```
pub fn queue(
  sockets: beryl.Sockets,
) -> Result(overload.Occupancy, overload.AdmissionError) {
  beryl.app_dispatch(sockets).queue_snapshot()
}

/// Point-in-time counts of active connections, joined memberships, and active
/// topics for a beryl runtime.
///
/// Inspect with `connected_sockets`, `joined_socket_topic_pairs`, and
/// `active_topics`.
pub opaque type Snapshot {
  Snapshot(
    connected_sockets: Int,
    joined_socket_topic_pairs: Int,
    active_topics: Int,
  )
}

/// Errors from a runtime snapshot request.
///
/// Exhaustive matches must include `InvalidTimeout`, although `get` uses
/// a fixed valid timeout.
pub type SnapshotError {
  /// The runtime process is stopped, unreachable, or on another node.
  RuntimeUnavailable
  /// The runtime did not reply before the configured call timeout elapsed.
  RequestTimedOut
  /// The router queue rejected the snapshot request (for example due to
  /// overload or closure).
  AdmissionRejected(overload.AdmissionError)
  /// The internal request timeout was invalid; no request was admitted.
  InvalidTimeout(timeout_milliseconds: Int)
}

/// Request a snapshot from the local runtime.
///
/// The request waits for about one second at most. During a runtime restart,
/// this function returns `RuntimeUnavailable` or `RequestTimedOut`. A
/// full runtime queue returns `AdmissionRejected`. A handle from another BEAM
/// node returns `RuntimeUnavailable` without reading a local namesake.
/// Neither condition panics. This API reports only the node represented by
/// `sockets`; aggregate multi-node statistics outside beryl.
///
/// Start with roughly once-per-second polling or less, then measure the
/// observation load for your workload.
///
/// ## Examples
///
/// ```gleam
/// import beryl/snapshot
///
/// let _counts = case snapshot.get(sockets) {
///   Ok(current) -> #(
///     snapshot.connected_sockets(current),
///     snapshot.joined_socket_topic_pairs(current),
///     snapshot.active_topics(current),
///   )
///   Error(_) -> #(0, 0, 0)
/// }
/// ```
pub fn get(sockets: beryl.Sockets) -> Result(Snapshot, SnapshotError) {
  case beryl.app_dispatch(sockets).stats() {
    Error(beryl.StatsRuntimeUnavailable) -> Error(RuntimeUnavailable)
    Error(beryl.StatsRequestTimedOut) -> Error(RequestTimedOut)
    Error(beryl.StatsInvalidTimeout(timeout)) -> Error(InvalidTimeout(timeout))
    Error(beryl.StatsAdmissionRejected(overload.Unavailable)) ->
      Error(RuntimeUnavailable)
    Error(beryl.StatsAdmissionRejected(error)) ->
      Error(AdmissionRejected(error))
    Ok(stats) ->
      Ok(Snapshot(
        connected_sockets: stats.connected_sockets,
        joined_socket_topic_pairs: stats.joined_socket_topic_pairs,
        active_topics: stats.active_topics,
      ))
  }
}

/// Return the number of sockets connected to the local runtime.
pub fn connected_sockets(snapshot: Snapshot) -> Int {
  snapshot.connected_sockets
}

/// Return the number of joined socket/topic pairs.
///
/// One socket joined to two topics contributes two pairs.
pub fn joined_socket_topic_pairs(snapshot: Snapshot) -> Int {
  snapshot.joined_socket_topic_pairs
}

/// Returns the number of distinct topics with at least one established socket
/// membership in `snapshot`.
pub fn active_topics(snapshot: Snapshot) -> Int {
  snapshot.active_topics
}
