
import beryl
import beryl/overload

pub fn queue(
  sockets: beryl.Sockets,
) -> Result(overload.Occupancy, overload.AdmissionError) {
  beryl.app_dispatch(sockets).queue_snapshot()
}

pub opaque type Snapshot {
  Snapshot(
    connected_sockets: Int,
    joined_socket_topic_pairs: Int,
    active_topics: Int,
  )
}

pub type SnapshotError {
  RuntimeUnavailable
  RequestTimedOut
  AdmissionRejected(overload.AdmissionError)
  InvalidTimeout(timeout_milliseconds: Int)
}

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

pub fn connected_sockets(snapshot: Snapshot) -> Int {
  snapshot.connected_sockets
}

pub fn joined_socket_topic_pairs(snapshot: Snapshot) -> Int {
  snapshot.joined_socket_topic_pairs
}

pub fn active_topics(snapshot: Snapshot) -> Int {
  snapshot.active_topics
}
