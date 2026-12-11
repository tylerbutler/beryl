//// Runtime occupancy and connection-count snapshots for `beryl.Sockets`.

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
/// topics for a `beryl` runtime.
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

/// Errors returned by `get`.
pub type SnapshotError {
  /// The runtime process is stopped, unreachable, or on another node.
  RuntimeUnavailable
  /// The runtime did not reply before the configured call timeout elapsed.
  RequestTimedOut
  /// The router queue rejected the snapshot request (for example due to
  /// overload or closure).
  AdmissionRejected(overload.AdmissionError)
  /// The configured call timeout was zero or negative.
  InvalidTimeout(timeout_milliseconds: Int)
}

/// Fetches a point-in-time `Snapshot` of connection and topic counts from
/// `sockets`.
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

/// Returns the number of currently connected sockets in `snapshot`.
pub fn connected_sockets(snapshot: Snapshot) -> Int {
  snapshot.connected_sockets
}

/// Returns the total number of established `(socket, topic)` memberships in
/// `snapshot`.
pub fn joined_socket_topic_pairs(snapshot: Snapshot) -> Int {
  snapshot.joined_socket_topic_pairs
}

/// Returns the number of distinct topics with at least one established socket
/// membership in `snapshot`.
pub fn active_topics(snapshot: Snapshot) -> Int {
  snapshot.active_topics
}
