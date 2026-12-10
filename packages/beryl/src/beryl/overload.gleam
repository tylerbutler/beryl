
pub type Boundary {
  RouterQueue
  SocketQueue
  WorkerQueue
  PresenceQueue
  ConnectionQueue
  CallbackBatch
}

pub type AdmissionError {
  Unavailable
  Closed
  Overloaded(
    boundary: Boundary,
  )
  ItemTooLarge(
    boundary: Boundary,
  )
}

pub type CallError {
  AdmissionRejected(AdmissionError)
  RequestTimedOut
  OwnerUnavailable
  RequestInvalidTimeout(
    timeout_milliseconds: Int,
  )
}

pub type Occupancy {
  Occupancy(
    boundary: Boundary,
    items: Int,
    bytes: Int,
    max_items: Int,
    max_bytes: Int,
    high_items: Int,
    high_bytes: Int,
    rejected: Int,
    cancelled: Int,
    oldest_age_milliseconds: Int,
  )
}

pub type LimitError {
  InvalidItemLimit
  InvalidByteLimit
}

pub opaque type Limits {
  Limits(items: Int, bytes: Int)
}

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

pub fn shared_limits() -> Limits {
  Limits(4096, 33_554_432)
}

pub fn socket_limits() -> Limits {
  Limits(1024, 8_388_608)
}

pub fn worker_limits() -> Limits {
  Limits(256, 8_388_608)
}

pub fn max_items(limits: Limits) -> Int {
  limits.items
}

pub fn max_bytes(limits: Limits) -> Int {
  limits.bytes
}

pub fn describe(error: AdmissionError) -> String {
  case error {
    Unavailable -> "owner unavailable"
    Closed -> "target closed"
    Overloaded(_) -> "work queue full"
    ItemTooLarge(_) -> "work item exceeds its size limit"
  }
}
