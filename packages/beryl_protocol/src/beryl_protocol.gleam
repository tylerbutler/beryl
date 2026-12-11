//// Pure, dual-target sans-IO channel protocol state machine for beryl.
////
//// `beryl_protocol` compiles on both Erlang and JavaScript and performs no
//// I/O, scheduling, or application execution. A host decodes wire frames into
//// `Decoded` values, passes inputs and monotonic millisecond timestamps to
//// `step`, and executes the resulting `Action` list.
////
//// ## Lifecycle and capabilities
////
//// Every join, admission check, replyable message, and channel cleanup creates
//// a typed, single-use `Operation(kind)` bound to a specific `Connection`
//// epoch and `Channel` generation. Stale or cross-connection operations are
//// ignored when fed back into `step`.
////
//// ## Clocks and snapshots
////
//// All limits, counters, and timestamps stay within the IEEE-754 safe integer
//// range (`9_007_199_254_740_991`) so Erlang and JavaScript hosts behave
//// identically. Negative monotonic clock origins are valid. Only `Heartbeat`
//// frames refresh the heartbeat deadline; normal channel messages do not.
////
//// Hosts that hibernate or migrate connections can serialize state with
//// `export` and reconstruct it with `restore`. Snapshots are versioned JSON
//// payloads capped at 1 MiB (`1_048_576` bytes). On restore, channels that
//// were not established or that had pending replies close with
//// `Fault("work_lost")` while monotonic identity counters are preserved.
////
//// ## Example
////
//// ```gleam
//// import beryl_protocol
//// import gleam/dynamic
//// import gleam/json
//// import gleam/option.{Some}
////
//// let assert Ok(state) =
////   beryl_protocol.new(beryl_protocol.config(), "conn-1", 1000)
//// let join =
////   beryl_protocol.Join(
////     topic: "room:lobby",
////     payload: dynamic.nil(),
////     join_reference: Some("1"),
////     reference: Some("1"),
////   )
////
//// let assert Ok(#(state, [beryl_protocol.DeliverJoin(_, join_op, _, _), ..])) =
////   beryl_protocol.step(state, beryl_protocol.Receive(join), 1000)
//// let assert Ok(#(state, [beryl_protocol.AdmitJoin(_, admit_op, _), ..])) =
////   beryl_protocol.step(
////     state,
////     beryl_protocol.AcceptJoin(
////       join_op,
////       json.object([]),
////       beryl_protocol.InvalidateImmediately,
////     ),
////     1005,
////   )
//// let assert Ok(#(_state, _actions)) =
////   beryl_protocol.step(state, beryl_protocol.AdmissionFinished(admit_op, True), 1010)
//// ```

import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const maximum_integer = 9_007_199_254_740_991

const maximum_snapshot_bytes = 1_048_576

/// Protocol limits and dispatch rules for a connection.
///
/// Construct with `config` and adjust with `with_limits` or the individual
/// `with_*` builders.
pub opaque type Config {
  Config(
    max_topic_bytes: Int,
    max_event_bytes: Int,
    max_channels: Int,
    max_pending: Int,
    heartbeat_timeout_milliseconds: Int,
    topicless_events: Bool,
  )
}

/// Opaque identity of a single protocol connection, scoped by its epoch label.
pub opaque type Connection {
  Connection(epoch: String)
}

/// Unique identity of one channel membership instance on a `Connection`.
///
/// Rejoining the same topic allocates a new generation so late operations from
/// a previous membership cannot affect the replacement channel.
pub opaque type Channel {
  Channel(connection: Connection, generation: Int)
}

/// Phantom kind tag for a pending join authorization operation.
pub type JoinKind {
  /// Marks a join-authorization capability.
  JoinKind
}

/// Phantom kind tag for a pending client message reply operation.
pub type ReplyKind {
  /// Marks an application reply/discard capability.
  ReplyKind
}

/// Phantom kind tag for a pending host admission operation after join acceptance.
pub type AdmissionKind {
  /// Marks a host subscription-admission capability.
  AdmissionKind
}

/// Phantom kind tag for a pending channel close and cleanup operation.
pub type CleanupKind {
  /// Marks a channel drain/cleanup capability.
  CleanupKind
}

/// Single-use capability token for a pending protocol operation of `kind`.
///
/// Bound to a specific `Channel` instance and monotonic sequence number. Return
/// the exact token from an `Action` in the matching `Input` variant.
pub opaque type Operation(kind) {
  Operation(channel: Channel, sequence: Int)
}

/// Controls how pending replies and server pushes behave while a channel closes.
pub type CloseMode {
  /// Drops pending replies and blocks `Push` actions immediately when close
  /// starts.
  InvalidateImmediately
  /// Allows in-flight replies and `Push` actions to complete until
  /// `DrainFinished` or `CleanupFinished` is supplied.
  DrainBeforeCleanup
}

/// Reason a channel or connection closed.
pub type CloseReason {
  /// Expected client leave, duplicate-join replacement, or clean close.
  Normal
  /// The host is shutting down.
  Shutdown
  /// Connection exceeded its heartbeat deadline without receiving a heartbeat.
  HeartbeatTimeout
  /// A host or protocol failure, with a description supplied by its caller.
  Fault(String)
}

/// Reply status sent to clients in `ReplyMessage` frames.
pub type Status {
  /// Operation succeeded (`"ok"` on the wire).
  StatusOk
  /// Operation failed (`"error"` on the wire).
  StatusError
}

/// Codec-normalized inbound frames. Framing and rate limiting stay in the host.
pub type Decoded {
  /// Request to join `topic` with an arbitrary decoded `payload`.
  Join(
    /// The requested topic name.
    topic: String,
    /// The decoded authorization payload.
    payload: Dynamic,
    /// The client's wire join reference, not a channel identity.
    join_reference: Option(String),
    /// The client's reply correlation reference, when supplied.
    reference: Option(String),
  )
  /// Application event delivered to an established channel on `topic`.
  Message(
    /// The target topic; topicless resolution requires explicit configuration.
    topic: String,
    /// The application event name.
    event: String,
    /// The decoded application payload.
    payload: Dynamic,
    /// The client's wire join reference for stale-instance checks.
    join_reference: Option(String),
    /// The client's reply correlation reference, or `None` for no reply handle.
    reference: Option(String),
  )
  /// A request to leave a topic.
  Leave(
    /// The topic to leave.
    topic: String,
    /// The client's wire join reference for stale-instance checks.
    join_reference: Option(String),
    /// The client's correlation reference for the leave acknowledgement.
    reference: Option(String),
  )
  /// A connection heartbeat that refreshes the deadline and receives a reply.
  Heartbeat(
    /// The client's correlation reference to echo in the heartbeat reply.
    reference: Option(String),
  )
}

/// A transition input. Stale capabilities and completions are successful no-ops.
pub type Input {
  /// Processes a decoded inbound client frame unless the connection is closing.
  Receive(Decoded)
  /// Authorizes a pending join and moves it to host admission with `close_mode`.
  AcceptJoin(
    /// The exact capability from `DeliverJoin`.
    operation: Operation(JoinKind),
    /// The successful join response to send after admission.
    payload: Json,
    /// How this channel handles pending work when it closes.
    close_mode: CloseMode,
  )
  /// Rejects a pending join and sends `StatusError` with `payload`.
  RejectJoin(
    /// Pending join operation from `DeliverJoin`.
    operation: Operation(JoinKind),
    /// The error response to send to the client.
    payload: Json,
  )
  /// Signals that the host's join callback returned without accepting or
  /// rejecting `operation`.
  ///
  /// If `operation` is still authorizing, rejects it with
  /// `{"reason":"join not acknowledged"}`. Ignored if already answered.
  CallbackFinished(
    /// The join capability whose callback has finished.
    operation: Operation(JoinKind),
  )
  /// Reports whether host admission succeeded for a previously accepted join.
  ///
  /// On `True`, establishes the channel and emits `Joined` plus the `StatusOk`
  /// join reply. On `False`, removes the membership and disconnects the
  /// connection with `Fault("admission_rejected")` without sending a join reply.
  AdmissionFinished(
    /// Pending admission operation from `AdmitJoin`.
    operation: Operation(AdmissionKind),
    /// Whether host admission succeeded; `False` begins connection teardown.
    accepted: Bool,
  )
  /// Sends a `ReplyMessage` for a pending message operation and releases its
  /// wire reference for reuse.
  Reply(
    /// Pending reply operation from `DeliverMessage`.
    operation: Operation(ReplyKind),
    /// The response status before codec framing.
    status: Status,
    /// JSON reply body.
    payload: Json,
  )
  /// Releases a pending reply capability without sending a reply frame.
  Discard(
    /// Pending reply operation to release.
    operation: Operation(ReplyKind),
  )
  /// Send an unsolicited event to an instance that can still receive pushes.
  Push(
    /// The exact target channel instance.
    channel: Channel,
    /// Event name sent to the client.
    event: String,
    /// The outbound event payload.
    payload: Json,
  )
  /// Begins closing a single `channel` with `reason`.
  BeginClose(
    /// The channel instance to close.
    channel: Channel,
    /// Reason recorded for cleanup and the terminal frame.
    reason: CloseReason,
  )
  /// Signals that draining finished during `DrainBeforeCleanup`, dropping any
  /// remaining pending replies, blocking further pushes, and recording `reason`
  /// as the terminal close reason.
  DrainFinished(
    /// Pending cleanup operation from `CloseChannel`.
    operation: Operation(CleanupKind),
    /// Final close reason used when cleanup finishes.
    reason: CloseReason,
  )
  /// Completes channel cleanup, emits `TerminalMessage`, and starts any queued
  /// duplicate-join replacement or finishes a pending connection close.
  CleanupFinished(
    /// Pending cleanup operation from `CloseChannel`.
    operation: Operation(CleanupKind),
  )
  /// Checks the heartbeat deadline against `now_milliseconds` and disconnects
  /// with `HeartbeatTimeout` when the deadline has been reached.
  CheckDeadline
  /// Begins disconnecting the connection and closing all memberships in sorted
  /// topic order.
  Disconnect(
    /// Connection close reason applied to remaining memberships and
    /// `CloseConnection`.
    reason: CloseReason,
  )
}

/// Outbound protocol messages emitted by `Send` actions for the host to encode.
pub type Outbound {
  /// Reply to a join, leave, or client message reference.
  ReplyMessage(
    /// The wire join reference for this reply.
    join_reference: Option(String),
    /// The client's reply correlation reference.
    reference: Option(String),
    /// The topic on which to send the reply.
    topic: String,
    /// The response status before codec framing.
    status: Status,
    /// The response payload.
    payload: Json,
  )
  /// Server-initiated event pushed to an active or draining channel.
  PushMessage(
    /// Channel topic name.
    topic: String,
    /// The application event name.
    event: String,
    /// JSON event payload.
    payload: Json,
  )
  /// Final close or error frame emitted once a channel finishes cleanup or is
  /// lost during snapshot restore.
  TerminalMessage(
    /// The closing channel's wire join reference.
    join_reference: Option(String),
    /// The closing topic.
    topic: String,
    /// The reason the host uses to select close or error framing.
    reason: CloseReason,
  )
  /// Reply to an inbound `Heartbeat` frame.
  HeartbeatReply(
    /// Client reference echoed from the inbound heartbeat.
    reference: Option(String),
  )
}

/// Side effects produced by `step` and `restore` for the host to execute in order.
pub type Action {
  /// Ask the host application to authorize a new channel instance.
  DeliverJoin(
    /// The new instance awaiting authorization.
    channel: Channel,
    /// Return this exact capability in the join decision.
    operation: Operation(JoinKind),
    /// The requested topic.
    topic: String,
    /// The decoded join payload.
    payload: Dynamic,
  )
  /// Ask the host to admit subscriptions before confirming the join.
  AdmitJoin(
    /// The authorized instance awaiting admission.
    channel: Channel,
    /// Return this exact capability in `AdmissionFinished`.
    operation: Operation(AdmissionKind),
    /// The topic whose subscriptions the host must admit.
    topic: String,
  )
  /// Notify the host that authorization and subscription admission succeeded.
  Joined(
    /// Established channel handle.
    channel: Channel,
    /// Topic name of the established channel.
    topic: String,
  )
  /// Delivers an inbound application event to `channel`, with an optional reply
  /// capability when the frame included a client reference.
  DeliverMessage(
    /// The established channel instance.
    channel: Channel,
    /// The resolved topic name.
    topic: String,
    /// The application event name.
    event: String,
    /// The decoded application payload.
    payload: Dynamic,
    /// An exact reply/discard capability, absent when no reference was supplied.
    operation: Option(Operation(ReplyKind)),
  )
  /// Ask the host to drain and clean up a closing channel instance.
  CloseChannel(
    /// The instance whose resources the host must release.
    channel: Channel,
    /// Return this exact capability for drain and cleanup completion.
    operation: Operation(CleanupKind),
    /// The closing topic.
    topic: String,
    /// The initial closure reason supplied to host cleanup.
    reason: CloseReason,
  )
  /// Encode and send one logical outbound message through the active codec.
  Send(Outbound)
  /// Instructs the host to terminate the underlying transport connection.
  CloseConnection(
    /// Reason for closing the connection.
    reason: CloseReason,
  )
  /// Updates the host's next heartbeat timer to `deadline_milliseconds`, or
  /// cancels the timer when `None`.
  ///
  /// Appended as the final action of every non-closed `step` result.
  Deadline(
    /// The absolute instant on the host's clock, or `None` to cancel the timer.
    deadline_milliseconds: Option(Int),
  )
}

/// Identifies which limit failed validation in `InvalidConfig`.
pub type ConfigLimit {
  /// Maximum UTF-8 byte length of a topic name.
  MaxTopicBytes
  /// Maximum UTF-8 bytes in an inbound application event name.
  MaxEventBytes
  /// Maximum retained channel instances, including cleanup barriers.
  MaxChannels
  /// Maximum combined pending joins and in-flight reply capabilities.
  MaxPending
  /// Maximum time between heartbeats, in milliseconds.
  HeartbeatTimeoutMilliseconds
}

/// Errors returned by configuration, state construction, stepping, and
/// snapshot operations.
pub type Error {
  /// A configuration limit fell outside its valid safe-integer range.
  InvalidConfig(
    /// The configuration limit that failed validation.
    limit: ConfigLimit,
    /// The invalid value supplied.
    value: Int,
  )
  /// The connection `epoch` was empty or exceeded 256 UTF-8 bytes.
  InvalidIdentity
  /// A timestamp, elapsed duration, or computed deadline was invalid, moved
  /// backward relative to the last heartbeat, or overflowed the safe-integer
  /// range.
  InvalidClock
  /// The monotonic channel or operation sequence counter reached the safe
  /// integer ceiling.
  CounterExhausted
  /// The snapshot JSON was malformed or violated state invariants.
  InvalidSnapshot
  /// The snapshot declares an unsupported version; carries that version number.
  UnsupportedVersion(Int)
  /// The serialized or input snapshot exceeded 1 MiB (`1_048_576` bytes).
  SnapshotTooLarge
}

/// Errors returned when validating a topic, topic pattern, or event name.
pub type ValidationError {
  /// The topic or pattern string was empty.
  EmptyTopic
  /// The topic, pattern, or event violates syntax rules; carries the reason.
  InvalidFormat(String)
}

// nolint: unused_exports -- host API used by BEAM and JavaScript adapters
/// Formats an `Error` as a human-readable diagnostic message.
pub fn describe_error(error: Error) -> String {
  case error {
    InvalidConfig(limit, value) -> {
      let field = case limit {
        MaxTopicBytes -> "max_topic_bytes"
        MaxEventBytes -> "max_event_bytes"
        MaxChannels -> "max_channels"
        MaxPending -> "max_pending"
        HeartbeatTimeoutMilliseconds -> "heartbeat_timeout_milliseconds"
      }
      "invalid protocol limit " <> field <> ": " <> int.to_string(value)
    }
    InvalidIdentity -> "invalid connection epoch"
    InvalidClock -> "invalid or backward clock"
    CounterExhausted -> "protocol identity counter exhausted"
    InvalidSnapshot -> "invalid protocol snapshot"
    UnsupportedVersion(version) ->
      "unsupported snapshot version " <> int.to_string(version)
    SnapshotTooLarge -> "protocol snapshot exceeds attachment limit"
  }
}

type Phase {
  Authorizing(operation: Operation(JoinKind), reference: Option(String))
  Admitting(
    operation: Operation(AdmissionKind),
    reference: Option(String),
    payload: Json,
    close_mode: CloseMode,
  )
  Established(close_mode: CloseMode)
  Closing(
    operation: Operation(CleanupKind),
    reason: CloseReason,
    close_mode: CloseMode,
    replacement: Option(Decoded),
    drain_finished: Bool,
  )
}

type Membership {
  Membership(
    channel: Channel,
    topic: String,
    join_reference: Option(String),
    phase: Phase,
  )
}

type PendingReply {
  PendingReply(channel: Channel, reference: String)
}

/// Opaque state for one protocol connection.
///
/// Create with `new` or reconstruct from a snapshot with `restore`, then
/// advance with `step`.
pub opaque type State {
  State(
    config: Config,
    connection: Connection,
    next_channel: Int,
    next_operation: Int,
    memberships: Dict(String, Membership),
    channel_topics: Dict(Channel, String),
    pending_joins: Int,
    replies: Dict(Operation(ReplyKind), PendingReply),
    reply_references: Dict(#(Channel, String), Nil),
    last_heartbeat_milliseconds: Int,
    closing: Option(CloseReason),
    closed: Bool,
  )
}

/// Returns the default protocol configuration.
///
/// Defaults:
/// - `max_topic_bytes`: `256`
/// - `max_event_bytes`: `64`
/// - `max_channels`: `1000`
/// - `max_pending`: `1024`
/// - `heartbeat_timeout_milliseconds`: `60_000`
/// - `topicless_events`: `False`
pub fn config() -> Config {
  Config(256, 64, 1000, 1024, 60_000, False)
}

/// Set finite limits. Pending operations include joins and deferred replies;
/// the channel limit caps cleanup barriers separately.
///
/// Topic and event byte limits must be 0..9_007_199_254_740_991. Channel and
/// pending-operation limits must be 1..9_007_199_254_740_991. The heartbeat
/// timeout must be 1..9_007_199_254_740_990 milliseconds. Invalid values return
/// `InvalidConfig` with the rejected limit and value.
pub fn with_limits(
  config: Config,
  max_topic_bytes max_topic_bytes: Int,
  max_event_bytes max_event_bytes: Int,
  max_channels max_channels: Int,
  max_pending max_pending: Int,
  heartbeat_timeout_milliseconds heartbeat_timeout_milliseconds: Int,
) -> Result(Config, Error) {
  use <- bool.guard(
    when: max_topic_bytes < 0 || !safe_integer(max_topic_bytes),
    return: Error(InvalidConfig(MaxTopicBytes, max_topic_bytes)),
  )
  use <- bool.guard(
    when: max_event_bytes < 0 || !safe_integer(max_event_bytes),
    return: Error(InvalidConfig(MaxEventBytes, max_event_bytes)),
  )
  use <- bool.guard(
    when: max_channels < 1 || !safe_integer(max_channels),
    return: Error(InvalidConfig(MaxChannels, max_channels)),
  )
  use <- bool.guard(
    when: max_pending < 1 || !safe_integer(max_pending),
    return: Error(InvalidConfig(MaxPending, max_pending)),
  )
  use <- bool.guard(
    when: heartbeat_timeout_milliseconds < 1
      || heartbeat_timeout_milliseconds >= maximum_integer,
    return: Error(InvalidConfig(
      HeartbeatTimeoutMilliseconds,
      heartbeat_timeout_milliseconds,
    )),
  )
  Ok(
    Config(
      ..config,
      max_topic_bytes: max_topic_bytes,
      max_event_bytes: max_event_bytes,
      max_channels: max_channels,
      max_pending: max_pending,
      heartbeat_timeout_milliseconds: heartbeat_timeout_milliseconds,
    ),
  )
}

/// Sets the maximum UTF-8 byte length allowed for topic names.
///
/// Accepts `0` through `9_007_199_254_740_991`. Preserves all other fields in
/// `config`.
pub fn with_max_topic_bytes(
  config: Config,
  max_topic_bytes max_topic_bytes: Int,
) -> Result(Config, Error) {
  with_limits(
    config,
    max_topic_bytes,
    config.max_event_bytes,
    config.max_channels,
    config.max_pending,
    config.heartbeat_timeout_milliseconds,
  )
}

/// Sets the maximum UTF-8 byte length allowed for event names.
///
/// Accepts `0` through `9_007_199_254_740_991`. Preserves all other fields in
/// `config`.
pub fn with_max_event_bytes(
  config: Config,
  max_event_bytes max_event_bytes: Int,
) -> Result(Config, Error) {
  with_limits(
    config,
    config.max_topic_bytes,
    max_event_bytes,
    config.max_channels,
    config.max_pending,
    config.heartbeat_timeout_milliseconds,
  )
}

/// Sets the maximum number of concurrent channel memberships per connection.
///
/// Accepts `1` through `9_007_199_254_740_991`. Preserves all other fields in
/// `config`.
pub fn with_max_channels(
  config: Config,
  max_channels max_channels: Int,
) -> Result(Config, Error) {
  with_limits(
    config,
    config.max_topic_bytes,
    config.max_event_bytes,
    max_channels,
    config.max_pending,
    config.heartbeat_timeout_milliseconds,
  )
}

/// Sets the maximum combined number of pending joins and pending reply
/// operations per connection.
///
/// Accepts `1` through `9_007_199_254_740_991`. Exceeding this limit on an
/// incoming join or replyable message disconnects the connection with
/// `Fault("pending_capacity")`.
pub fn with_max_pending(
  config: Config,
  max_pending max_pending: Int,
) -> Result(Config, Error) {
  with_limits(
    config,
    config.max_topic_bytes,
    config.max_event_bytes,
    config.max_channels,
    max_pending,
    config.heartbeat_timeout_milliseconds,
  )
}

/// Sets the heartbeat timeout duration in milliseconds.
///
/// Accepts `1` through `9_007_199_254_740_990`. The connection expires when
/// `now_milliseconds` reaches `last_heartbeat_milliseconds + timeout + 1`.
pub fn with_heartbeat_timeout(
  config: Config,
  timeout_milliseconds timeout_milliseconds: Int,
) -> Result(Config, Error) {
  with_limits(
    config,
    config.max_topic_bytes,
    config.max_event_bytes,
    config.max_channels,
    config.max_pending,
    timeout_milliseconds,
  )
}

/// Enables or disables resolving an empty `""` message topic to the sole
/// established channel on a connection.
///
/// When enabled and the connection has exactly one established channel,
/// `resolve_topic` maps `""` to that channel's topic. With zero or multiple
/// established channels, `""` stays unresolved.
pub fn with_topicless_events(config: Config, enabled: Bool) -> Config {
  Config(..config, topicless_events: enabled)
}

/// Creates a new protocol `State` for a connection identified by `epoch`.
///
/// `epoch` must be non-empty and at most 256 UTF-8 bytes; otherwise returns
/// `Error(InvalidIdentity)`. `now_milliseconds` sets the initial heartbeat
/// clock baseline and must leave room for the configured heartbeat deadline
/// within the safe-integer range; otherwise returns `Error(InvalidClock)`.
/// Negative monotonic clock origins are valid.
///
/// ## Examples
///
/// ```gleam
/// import beryl_protocol
///
/// let assert Ok(config) =
///   beryl_protocol.config()
///   |> beryl_protocol.with_heartbeat_timeout(30_000)
/// let assert Ok(_state) = beryl_protocol.new(config, "conn-1", 1000)
/// ```
pub fn new(
  config: Config,
  epoch: String,
  now_milliseconds: Int,
) -> Result(State, Error) {
  use <- bool.guard(
    when: string.is_empty(epoch) || string.byte_size(epoch) > 256,
    return: Error(InvalidIdentity),
  )
  use <- bool.guard(
    when: !safe_deadline(
      now_milliseconds,
      config.heartbeat_timeout_milliseconds,
    ),
    return: Error(InvalidClock),
  )
  Ok(State(
    config: config,
    connection: Connection(epoch),
    next_channel: 1,
    next_operation: 1,
    memberships: dict.new(),
    channel_topics: dict.new(),
    pending_joins: 0,
    replies: dict.new(),
    reply_references: dict.new(),
    last_heartbeat_milliseconds: now_milliseconds,
    closing: None,
    closed: False,
  ))
}

/// Validates a concrete channel topic name.
///
/// Rejects empty strings (`EmptyTopic`), leading or trailing `":"` characters,
/// and C0/DEL/C1 control characters (`U+0000`–`U+001F` and `U+007F`–`U+009F`).
/// Does not check byte length or reserved `"beryl:"` prefixes; use
/// `valid_topic` and `reserved_topic` for policy checks.
///
/// ## Examples
///
/// ```gleam
/// import beryl_protocol
///
/// beryl_protocol.validate_topic("room:lobby")
/// // -> Ok("room:lobby")
///
/// beryl_protocol.validate_topic("")
/// // -> Error(beryl_protocol.EmptyTopic)
/// ```
pub fn validate_topic(topic: String) -> Result(String, ValidationError) {
  use <- bool.guard(when: string.is_empty(topic), return: Error(EmptyTopic))
  use <- bool.guard(
    when: string.starts_with(topic, ":") || string.ends_with(topic, ":"),
    return: Error(InvalidFormat("topic cannot start or end with ':'")),
  )
  use <- bool.guard(
    when: has_control_characters(topic),
    return: Error(InvalidFormat("topic contains control characters")),
  )
  Ok(topic)
}

/// Validates a topic pattern string such as `"room:*"` or `"*"`.
///
/// Rejects empty strings (`EmptyTopic`) and C0/DEL/C1 control characters
/// (`U+0000`–`U+001F` and `U+007F`–`U+009F`). Leading or trailing colons are
/// permitted in patterns.
pub fn validate_pattern(pattern: String) -> Result(String, ValidationError) {
  use <- bool.guard(when: string.is_empty(pattern), return: Error(EmptyTopic))
  use <- bool.guard(
    when: has_control_characters(pattern),
    return: Error(InvalidFormat("pattern contains control characters")),
  )
  Ok(pattern)
}

/// Validates a protocol event name.
///
/// Rejects empty strings and C0/DEL/C1 control characters (`U+0000`–`U+001F`
/// and `U+007F`–`U+009F`). Allows `"phx_*"` names; use `valid_event` or
/// `event_allowed` to reject reserved Phoenix events and enforce byte limits.
pub fn validate_event(event: String) -> Result(String, ValidationError) {
  use <- bool.guard(
    when: string.is_empty(event),
    return: Error(InvalidFormat("event name is empty")),
  )
  use <- bool.guard(
    when: has_control_characters(event),
    return: Error(InvalidFormat("event contains control characters")),
  )
  Ok(event)
}

/// Returns `True` if `topic` passes `validate_topic` and its UTF-8 byte length
/// does not exceed `config`'s `max_topic_bytes`.
pub fn valid_topic(config: Config, topic: String) -> Bool {
  topic_allowed(topic, config.max_topic_bytes)
}

// nolint: unused_exports -- host API used by beryl's configuration
/// Returns `True` if `topic` passes `validate_topic` and its UTF-8 byte length
/// is at most `max_bytes`.
pub fn topic_allowed(topic: String, max_bytes: Int) -> Bool {
  string.byte_size(topic) <= max_bytes && result.is_ok(validate_topic(topic))
}

// nolint: unused_exports -- host API used by beryl's decoded dispatch
/// Returns `True` if `topic` uses the reserved `"beryl:"` prefix.
///
/// Inbound client joins to reserved topics are rejected with
/// `{"reason":"invalid_topic"}` before application dispatch.
pub fn reserved_topic(topic: String) -> Bool {
  string.starts_with(topic, "beryl:")
}

/// Returns `True` if `event` passes `validate_event`, does not start with
/// `"phx_"`, and its UTF-8 byte length does not exceed `config`'s
/// `max_event_bytes`.
pub fn valid_event(config: Config, event: String) -> Bool {
  event_allowed(event, config.max_event_bytes)
}

// nolint: unused_exports -- host API used by beryl's configuration
/// Returns `True` if `event` passes `validate_event`, does not start with
/// `"phx_"`, and its UTF-8 byte length is at most `max_bytes`.
pub fn event_allowed(event: String, max_bytes: Int) -> Bool {
  string.byte_size(event) <= max_bytes
  && !string.starts_with(event, "phx_")
  && result.is_ok(validate_event(event))
}

fn has_control_characters(value: String) -> Bool {
  value
  |> string.to_utf_codepoints
  |> list.any(fn(codepoint) {
    let code = string.utf_codepoint_to_int(codepoint)
    code < 32 || code >= 127 && code <= 159
  })
}

fn safe_integer(value: Int) -> Bool {
  value >= 0 - maximum_integer && value <= maximum_integer
}

fn safe_deadline(now_milliseconds: Int, timeout_milliseconds: Int) -> Bool {
  safe_integer(now_milliseconds)
  && now_milliseconds < maximum_integer - timeout_milliseconds
}

// nolint: unused_exports -- host API for connection-scoped indexes
/// Returns the opaque `Connection` identity for `state`.
pub fn connection(state: State) -> Connection {
  state.connection
}

/// Returns the connection's close reason once `Disconnect` or a fatal fault
/// begins closing it, or `None` while the connection is open.
pub fn close_reason(state: State) -> Option(CloseReason) {
  state.closing
}

/// Returns the monotonic millisecond timestamp when the connection expires due
/// to a missed heartbeat, or `None` once the connection is closing or closed.
pub fn next_deadline(state: State) -> Option(Int) {
  case state.closing, state.closed {
    None, False ->
      Some(
        state.last_heartbeat_milliseconds
        + state.config.heartbeat_timeout_milliseconds
        + 1,
      )
    Some(_), False | None, True | Some(_), True -> None
  }
}

/// Returns the active `Channel` for `topic` only when its membership is in the
/// established phase.
///
/// Returns `Error(Nil)` if `topic` is authorizing, admitting, closing, or not
/// joined.
pub fn channel(state: State, topic: String) -> Result(Channel, Nil) {
  use membership <- result.try(dict.get(state.memberships, topic))
  case membership.phase {
    Established(_) -> Ok(membership.channel)
    Authorizing(..) | Admitting(..) | Closing(..) -> Error(Nil)
  }
}

/// Returns `True` if `topic` can start a join without exceeding `max_channels`.
///
/// Replacing an existing membership on `topic` is permitted even when the
/// connection is already at `max_channels`.
pub fn can_join(state: State, topic: String) -> Bool {
  dict.has_key(state.memberships, topic)
  || dict.size(state.memberships) < state.config.max_channels
}

/// Returns the client's wire `join_reference` for `topic` when the channel is
/// established, or `None` otherwise.
pub fn joined_reference(state: State, topic: String) -> Option(String) {
  case dict.get(state.memberships, topic) {
    Ok(Membership(phase: Established(_), join_reference:, ..)) -> join_reference
    Ok(Membership(phase: Authorizing(..), ..))
    | Ok(Membership(phase: Admitting(..), ..))
    | Ok(Membership(phase: Closing(..), ..))
    | Error(Nil) -> None
  }
}

// nolint: unused_exports -- host API used by beryl's cleanup interpreter
/// Returns the wire `join_reference` for any current membership on `topic`
/// across all phases (authorizing, admitting, established, or closing), or
/// `None` if `topic` has no membership or no join reference.
pub fn instance_reference(state: State, topic: String) -> Option(String) {
  case dict.get(state.memberships, topic) {
    Ok(membership) -> membership.join_reference
    Error(Nil) -> None
  }
}

// nolint: unused_exports -- host API used by beryl's effect interpreter
/// Returns the `Channel` for `topic` if `can_push` is `True` for it.
///
/// Succeeds for established channels and for closing channels configured with
/// `DrainBeforeCleanup` until `DrainFinished` or `CleanupFinished` runs.
pub fn push_channel(state: State, topic: String) -> Result(Channel, Nil) {
  use membership <- result.try(dict.get(state.memberships, topic))
  case can_push(state, membership.channel) {
    True -> Ok(membership.channel)
    False -> Error(Nil)
  }
}

/// Returns the sorted list of topics with established memberships.
pub fn topics(state: State) -> List(String) {
  state.memberships
  |> dict.to_list
  |> list.filter_map(fn(entry) {
    case entry.1.phase {
      Established(_) -> Ok(entry.0)
      Authorizing(..) | Admitting(..) | Closing(..) -> Error(Nil)
    }
  })
  |> list.sort(string.compare)
}

// nolint: unused_exports -- host API used before per-channel rate admission
/// Resolves an empty `requested` topic to the sole established topic when
/// `topicless_events` is enabled in `Config`.
///
/// Returns `requested` unchanged when `requested` is non-empty, when
/// `topicless_events` is disabled, or when zero or more than one topic is
/// established.
pub fn resolve_topic(state: State, requested: String) -> String {
  use <- bool.guard(
    when: requested != "" || !state.config.topicless_events,
    return: requested,
  )
  case topics(state) {
    [only] -> only
    [] | [_, _, ..] -> requested
  }
}

// nolint: unused_exports -- host API used before per-channel rate admission
/// Returns `True` when `sent` has a join reference that does not match the
/// current membership's `instance_reference` on `topic`.
///
/// An omitted (`None`) join reference is never considered stale.
pub fn stale_join_reference(
  state: State,
  topic: String,
  sent: Option(String),
) -> Bool {
  case sent, instance_reference(state, topic) {
    Some(sent), Some(current) -> sent != current
    Some(_), None | None, Some(_) | None, None -> False
  }
}

/// Returns `True` if `Push` actions on `channel` are currently permitted.
///
/// Returns `True` while `channel` is established or while it is closing under
/// `DrainBeforeCleanup` before `DrainFinished`. Returns `False` during
/// authorization, admission, immediate-invalidation close, or after cleanup.
pub fn can_push(state: State, channel: Channel) -> Bool {
  case membership_for_channel(state, channel) {
    Ok(membership) ->
      case membership.phase {
        Established(_) | Closing(close_mode: DrainBeforeCleanup, ..) -> True
        Authorizing(..)
        | Admitting(..)
        | Closing(close_mode: InvalidateImmediately, ..) -> False
      }
    Error(Nil) -> False
  }
}

/// Returns the `(channel, operation)` pair for a topic currently awaiting join
/// authorization, or `Error(Nil)` if `topic` is not in the authorizing phase.
pub fn pending_join(
  state: State,
  topic: String,
) -> Result(#(Channel, Operation(JoinKind)), Nil) {
  use membership <- result.try(dict.get(state.memberships, topic))
  case membership.phase {
    Authorizing(operation, _) -> Ok(#(membership.channel, operation))
    Admitting(..) | Established(_) | Closing(..) -> Error(Nil)
  }
}

/// Returns `#(topic, join_reference, message_reference)` for a pending join
/// `operation` while its membership is authorizing or admitting.
///
/// Returns `Error(Nil)` once the join completes, is rejected, or is superseded.
pub fn join_wire_key(
  state: State,
  operation: Operation(JoinKind),
) -> Result(#(String, Option(String), Option(String)), Nil) {
  use membership <- result.try(membership_for_channel(state, operation.channel))
  case membership.phase {
    Authorizing(pending, reference) if pending == operation ->
      Ok(#(membership.topic, membership.join_reference, reference))
    Admitting(pending, reference, _, _)
      if pending.sequence == operation.sequence
    -> Ok(#(membership.topic, membership.join_reference, reference))
    Authorizing(..) | Admitting(..) | Established(_) | Closing(..) -> Error(Nil)
  }
}

/// Returns the pending cleanup `Operation(CleanupKind)` for `topic` while its
/// membership is closing, or `Error(Nil)` otherwise.
pub fn pending_cleanup(
  state: State,
  topic: String,
) -> Result(Operation(CleanupKind), Nil) {
  use membership <- result.try(dict.get(state.memberships, topic))
  case membership.phase {
    Closing(operation:, ..) -> Ok(operation)
    Authorizing(..) | Admitting(..) | Established(_) -> Error(Nil)
  }
}

/// Returns the total count of pending joins (authorizing or admitting) plus
/// in-flight reply capabilities currently tracked by `state`.
pub fn pending_count(state: State) -> Int {
  state.pending_joins + dict.size(state.replies)
}

/// Returns `True` if `operation` still refers to an unanswered reply
/// capability in `state`.
pub fn reply_pending(state: State, operation: Operation(ReplyKind)) -> Bool {
  dict.has_key(state.replies, operation)
}

/// Returns `#(topic, join_reference, Some(message_reference))` for an
/// unanswered reply `operation`, or `Error(Nil)` if already answered,
/// discarded, or invalidated by channel close.
pub fn reply_wire_key(
  state: State,
  operation: Operation(ReplyKind),
) -> Result(#(String, Option(String), Option(String)), Nil) {
  use reply <- result.try(dict.get(state.replies, operation))
  use membership <- result.map(membership_for_channel(state, reply.channel))
  #(membership.topic, membership.join_reference, Some(reply.reference))
}

/// Advances the protocol state machine by one `input` at `now_milliseconds`.
///
/// Returns `Ok(#(next_state, actions))` on success. While the connection is
/// not closed, the returned action list always ends with
/// `Deadline(next_deadline(next_state))`. Once closed, `step` is a no-op and
/// returns `Ok(#(state, []))`.
///
/// Returns `Error(InvalidClock)` if `now_milliseconds` cannot form a safe
/// deadline or moves backward on a `Heartbeat` frame. Returns
/// `Error(CounterExhausted)` if the channel or operation counter reaches the
/// safe-integer ceiling.
///
/// ## Examples
///
/// ```gleam
/// import beryl_protocol
/// import gleam/dynamic
/// import gleam/json
/// import gleam/option.{Some}
///
/// let assert Ok(state) =
///   beryl_protocol.new(beryl_protocol.config(), "conn-step", 1000)
/// let join =
///   beryl_protocol.Join(
///     topic: "room:lobby",
///     payload: dynamic.nil(),
///     join_reference: Some("1"),
///     reference: Some("1"),
///   )
/// let assert Ok(#(state, actions)) =
///   beryl_protocol.step(state, beryl_protocol.Receive(join), 1000)
/// let assert [beryl_protocol.DeliverJoin(_channel, op, _topic, _payload), ..] =
///   actions
/// let assert Ok(#(_state, _actions)) =
///   beryl_protocol.step(
///     state,
///     beryl_protocol.AcceptJoin(
///       op,
///       json.object([]),
///       beryl_protocol.InvalidateImmediately,
///     ),
///     1005,
///   )
/// ```
pub fn step(
  state: State,
  input: Input,
  now_milliseconds: Int,
) -> Result(#(State, List(Action)), Error) {
  use <- bool.guard(
    when: !safe_deadline(
      now_milliseconds,
      state.config.heartbeat_timeout_milliseconds,
    ),
    return: Error(InvalidClock),
  )
  use <- bool.guard(when: state.closed, return: Ok(#(state, [])))
  use #(next, actions) <- result.map(transition(state, input, now_milliseconds))
  #(next, list.append(actions, [Deadline(next_deadline(next))]))
}

fn transition(
  state: State,
  input: Input,
  now_milliseconds: Int,
) -> Result(#(State, List(Action)), Error) {
  case input {
    Receive(decoded) ->
      case state.closing {
        Some(_) -> Ok(#(state, []))
        None -> receive(state, decoded, now_milliseconds)
      }
    AcceptJoin(operation, payload, mode) ->
      answer_join(state, operation, payload, Some(mode))
    RejectJoin(operation, payload) ->
      answer_join(state, operation, payload, None)
    CallbackFinished(operation) ->
      answer_join(state, operation, reason("join not acknowledged"), None)
    AdmissionFinished(operation, accepted) ->
      finish_admission(state, operation, accepted)
    Reply(operation, status, payload) ->
      Ok(consume_reply(state, operation, Some(#(status, payload))))
    Discard(operation) -> Ok(consume_reply(state, operation, None))
    Push(channel, event, payload) -> {
      let actions = case
        membership_for_channel(state, channel),
        can_push(state, channel)
      {
        Ok(membership), True -> [
          Send(PushMessage(membership.topic, event, payload)),
        ]
        Ok(_), False | Error(Nil), _ -> []
      }
      Ok(#(state, actions))
    }
    BeginClose(channel, reason) ->
      case membership_for_channel(state, channel) {
        Ok(membership) -> begin_close(state, membership, reason, None)
        Error(Nil) -> Ok(#(state, []))
      }
    DrainFinished(operation, reason) ->
      Ok(finish_drain(state, operation, reason))
    CleanupFinished(operation) ->
      finish_cleanup(state, operation, now_milliseconds)
    CheckDeadline ->
      case next_deadline(state) {
        Some(deadline) if now_milliseconds >= deadline ->
          disconnect(state, HeartbeatTimeout)
        Some(_) | None -> Ok(#(state, []))
      }
    Disconnect(reason) -> disconnect(state, reason)
  }
}

fn receive(
  state: State,
  decoded: Decoded,
  now_milliseconds: Int,
) -> Result(#(State, List(Action)), Error) {
  case decoded {
    Heartbeat(reference) -> {
      use <- bool.guard(
        when: now_milliseconds < state.last_heartbeat_milliseconds,
        return: Error(InvalidClock),
      )
      Ok(
        #(State(..state, last_heartbeat_milliseconds: now_milliseconds), [
          Send(HeartbeatReply(reference)),
        ]),
      )
    }
    Join(topic, payload, join_reference, reference) -> {
      use <- bool.guard(
        when: !valid_topic(state.config, topic) || reserved_topic(topic),
        return: Ok(
          #(state, [
            error_reply(join_reference, reference, topic, "invalid_topic"),
          ]),
        ),
      )
      case dict.get(state.memberships, topic) {
        Ok(membership) -> begin_close(state, membership, Normal, Some(decoded))
        Error(Nil) ->
          begin_join(state, topic, payload, join_reference, reference)
      }
    }
    Leave(topic, join_reference, reference) -> {
      use <- bool.guard(
        when: !valid_topic(state.config, topic)
          || stale_join_reference(state, topic, join_reference),
        return: Ok(#(state, [])),
      )
      let acknowledgment = case reference {
        Some(_) -> [
          Send(ReplyMessage(
            instance_reference(state, topic),
            reference,
            topic,
            StatusOk,
            json.object([]),
          )),
        ]
        None -> []
      }
      case dict.get(state.memberships, topic) {
        Error(Nil) -> Ok(#(state, acknowledgment))
        Ok(membership) -> {
          use #(next, actions) <- result.map(begin_close(
            state,
            membership,
            Normal,
            None,
          ))
          #(next, list.append(acknowledgment, actions))
        }
      }
    }
    Message(topic, event, payload, join_reference, reference) -> {
      receive_message(state, topic, event, payload, join_reference, reference)
    }
  }
}

fn receive_message(
  state: State,
  topic: String,
  event: String,
  payload: Dynamic,
  join_reference: Option(String),
  reference: Option(String),
) -> Result(#(State, List(Action)), Error) {
  let topic = resolve_topic(state, topic)
  use <- bool.guard(
    when: !valid_topic(state.config, topic) || !valid_event(state.config, event),
    return: Ok(#(state, [])),
  )
  case channel(state, topic) {
    Error(Nil) -> {
      let actions = case reference {
        Some(_) -> [error_reply(None, reference, topic, "unmatched topic")]
        None -> []
      }
      Ok(#(state, actions))
    }
    Ok(channel) -> {
      use <- bool.guard(
        when: stale_join_reference(state, topic, join_reference),
        return: Ok(#(state, [])),
      )
      begin_message(state, channel, topic, event, payload, reference)
    }
  }
}

fn begin_join(
  state: State,
  topic: String,
  payload: Dynamic,
  join_reference: Option(String),
  reference: Option(String),
) -> Result(#(State, List(Action)), Error) {
  use <- bool.guard(
    when: !can_join(state, topic),
    return: Ok(
      #(state, [
        error_reply(join_reference, reference, topic, "too_many_topics"),
      ]),
    ),
  )
  use <- bool.lazy_guard(
    when: pending_count(state) >= state.config.max_pending,
    return: fn() { disconnect(state, Fault("pending_capacity")) },
  )
  use <- bool.guard(
    when: state.next_channel >= maximum_integer,
    return: Error(CounterExhausted),
  )
  let channel = Channel(state.connection, state.next_channel)
  use #(state, operation) <- result.map(allocate(state, channel))
  let membership =
    Membership(
      channel,
      topic,
      join_reference,
      Authorizing(operation, reference),
    )
  #(
    put_membership(
      State(..state, next_channel: state.next_channel + 1),
      membership,
    ),
    [DeliverJoin(channel, operation, topic, payload)],
  )
}

fn allocate(
  state: State,
  channel: Channel,
) -> Result(#(State, Operation(kind)), Error) {
  use <- bool.guard(
    when: state.next_operation >= maximum_integer,
    return: Error(CounterExhausted),
  )
  Ok(#(
    State(..state, next_operation: state.next_operation + 1),
    Operation(channel, state.next_operation),
  ))
}

fn membership_for_channel(
  state: State,
  channel: Channel,
) -> Result(Membership, Nil) {
  use topic <- result.try(dict.get(state.channel_topics, channel))
  dict.get(state.memberships, topic)
}

fn pending_join_count(membership: Membership) -> Int {
  case membership.phase {
    Authorizing(..) | Admitting(..) -> 1
    Established(_) | Closing(..) -> 0
  }
}

fn put_membership(state: State, membership: Membership) -> State {
  let state = delete_membership(state, membership.topic)
  State(
    ..state,
    memberships: dict.insert(state.memberships, membership.topic, membership),
    channel_topics: dict.insert(
      state.channel_topics,
      membership.channel,
      membership.topic,
    ),
    pending_joins: state.pending_joins + pending_join_count(membership),
  )
}

fn delete_membership(state: State, topic: String) -> State {
  case dict.get(state.memberships, topic) {
    Error(Nil) -> state
    Ok(membership) ->
      State(
        ..state,
        memberships: dict.delete(state.memberships, topic),
        channel_topics: dict.delete(state.channel_topics, membership.channel),
        pending_joins: state.pending_joins - pending_join_count(membership),
      )
  }
}

fn answer_join(
  state: State,
  operation: Operation(JoinKind),
  payload: Json,
  mode: Option(CloseMode),
) -> Result(#(State, List(Action)), Error) {
  case membership_for_channel(state, operation.channel) {
    Ok(Membership(phase: Authorizing(pending, reference), ..) as membership)
      if pending == operation
    ->
      case mode {
        None ->
          Ok(
            #(delete_membership(state, membership.topic), [
              Send(ReplyMessage(
                membership.join_reference,
                reference,
                membership.topic,
                StatusError,
                payload,
              )),
            ]),
          )
        Some(mode) -> {
          let admission = Operation(operation.channel, operation.sequence)
          let membership =
            Membership(
              ..membership,
              phase: Admitting(admission, reference, payload, mode),
            )
          Ok(
            #(put_membership(state, membership), [
              AdmitJoin(membership.channel, admission, membership.topic),
            ]),
          )
        }
      }
    Ok(_) | Error(Nil) -> Ok(#(state, []))
  }
}

fn finish_admission(
  state: State,
  operation: Operation(AdmissionKind),
  accepted: Bool,
) -> Result(#(State, List(Action)), Error) {
  case membership_for_channel(state, operation.channel) {
    Ok(
      Membership(phase: Admitting(pending, reference, payload, mode), ..) as membership,
    )
      if pending == operation
    ->
      case accepted {
        False -> {
          let state = delete_membership(state, membership.topic)
          disconnect(state, Fault("admission_rejected"))
        }
        True -> {
          let membership = Membership(..membership, phase: Established(mode))
          Ok(
            #(put_membership(state, membership), [
              Joined(membership.channel, membership.topic),
              Send(ReplyMessage(
                membership.join_reference,
                reference,
                membership.topic,
                StatusOk,
                payload,
              )),
            ]),
          )
        }
      }
    Ok(_) | Error(Nil) -> Ok(#(state, []))
  }
}

fn begin_message(
  state: State,
  channel: Channel,
  topic: String,
  event: String,
  payload: Dynamic,
  reference: Option(String),
) -> Result(#(State, List(Action)), Error) {
  case reference {
    None -> Ok(#(state, [DeliverMessage(channel, topic, event, payload, None)]))
    Some(reference) -> {
      use <- bool.guard(
        when: dict.has_key(state.reply_references, #(channel, reference)),
        return: Ok(
          #(state, [
            error_reply(
              joined_reference(state, topic),
              Some(reference),
              topic,
              "duplicate_ref",
            ),
          ]),
        ),
      )
      use <- bool.lazy_guard(
        when: pending_count(state) >= state.config.max_pending,
        return: fn() { disconnect(state, Fault("pending_capacity")) },
      )
      use #(state, operation) <- result.map(allocate(state, channel))
      #(
        State(
          ..state,
          replies: dict.insert(
            state.replies,
            operation,
            PendingReply(channel, reference),
          ),
          reply_references: dict.insert(
            state.reply_references,
            #(channel, reference),
            Nil,
          ),
        ),
        [DeliverMessage(channel, topic, event, payload, Some(operation))],
      )
    }
  }
}

fn consume_reply(
  state: State,
  operation: Operation(ReplyKind),
  answer: Option(#(Status, Json)),
) -> #(State, List(Action)) {
  case dict.get(state.replies, operation) {
    Error(Nil) -> #(state, [])
    Ok(reply) -> {
      let actions = case answer, membership_for_channel(state, reply.channel) {
        Some(#(status, payload)), Ok(membership) -> [
          Send(ReplyMessage(
            membership.join_reference,
            Some(reply.reference),
            membership.topic,
            status,
            payload,
          )),
        ]
        None, Ok(_) | Some(_), Error(Nil) | None, Error(Nil) -> []
      }
      #(delete_reply(state, operation, reply), actions)
    }
  }
}

fn delete_reply(
  state: State,
  operation: Operation(ReplyKind),
  reply: PendingReply,
) -> State {
  State(
    ..state,
    replies: dict.delete(state.replies, operation),
    reply_references: dict.delete(state.reply_references, #(
      reply.channel,
      reply.reference,
    )),
  )
}

fn begin_close(
  state: State,
  membership: Membership,
  reason: CloseReason,
  replacement: Option(Decoded),
) -> Result(#(State, List(Action)), Error) {
  case membership.phase {
    Closing(..) -> Ok(#(state, []))
    Authorizing(..) | Admitting(..) -> {
      use #(state, actions) <- result.try(reject_pending_for_close(
        state,
        membership,
      ))
      case replacement {
        Some(Join(topic, payload, join_reference, reference)) -> {
          use #(state, next_actions) <- result.map(begin_join(
            state,
            topic,
            payload,
            join_reference,
            reference,
          ))
          #(state, list.append(actions, next_actions))
        }
        Some(Message(..)) | Some(Leave(..)) | Some(Heartbeat(_)) | None ->
          Ok(#(state, actions))
      }
    }
    Established(mode) -> {
      use #(state, operation) <- result.map(allocate(state, membership.channel))
      let membership =
        Membership(
          ..membership,
          phase: Closing(operation, reason, mode, replacement, False),
        )
      let state = put_membership(state, membership)
      let state = case mode {
        InvalidateImmediately -> drop_channel_replies(state, membership.channel)
        DrainBeforeCleanup -> state
      }
      #(state, [
        CloseChannel(membership.channel, operation, membership.topic, reason),
      ])
    }
  }
}

fn reject_pending_for_close(
  state: State,
  membership: Membership,
) -> Result(#(State, List(Action)), Error) {
  case membership.phase {
    Authorizing(operation, _) ->
      answer_join(state, operation, reason("join not acknowledged"), None)
    Admitting(_, reference, _, _) ->
      Ok(
        #(delete_membership(state, membership.topic), [
          error_reply(
            membership.join_reference,
            reference,
            membership.topic,
            "join not acknowledged",
          ),
        ]),
      )
    Established(_) | Closing(..) -> Ok(#(state, []))
  }
}

fn drop_channel_replies(state: State, channel: Channel) -> State {
  dict.fold(state.replies, state, fn(state, operation, reply) {
    case reply.channel == channel {
      True -> delete_reply(state, operation, reply)
      False -> state
    }
  })
}

fn finish_drain(
  state: State,
  operation: Operation(CleanupKind),
  reason: CloseReason,
) -> #(State, List(Action)) {
  case membership_for_channel(state, operation.channel) {
    Ok(
      Membership(phase: Closing(pending, _, _, replacement, False), ..) as membership,
    )
      if pending == operation
    -> {
      let membership =
        Membership(
          ..membership,
          phase: Closing(
            pending,
            reason,
            InvalidateImmediately,
            replacement,
            True,
          ),
        )
      #(
        put_membership(
          drop_channel_replies(state, membership.channel),
          membership,
        ),
        [],
      )
    }
    Ok(_) | Error(Nil) -> #(state, [])
  }
}

fn finish_cleanup(
  state: State,
  operation: Operation(CleanupKind),
  now_milliseconds: Int,
) -> Result(#(State, List(Action)), Error) {
  case membership_for_channel(state, operation.channel) {
    Ok(
      Membership(phase: Closing(pending, reason, _, replacement, _), ..) as membership,
    )
      if pending == operation
    -> {
      let state =
        delete_membership(
          drop_channel_replies(state, membership.channel),
          membership.topic,
        )
      let terminal =
        Send(TerminalMessage(
          membership.join_reference,
          membership.topic,
          reason,
        ))
      case state.closing, replacement {
        None, Some(decoded) -> {
          use #(state, actions) <- result.map(receive(
            state,
            decoded,
            now_milliseconds,
          ))
          #(state, [terminal, ..actions])
        }
        None, None | Some(_), _ -> {
          let #(state, actions) = close_if_finished(state)
          Ok(#(state, [terminal, ..actions]))
        }
      }
    }
    Ok(_) | Error(Nil) -> Ok(#(state, []))
  }
}

fn disconnect(
  state: State,
  reason: CloseReason,
) -> Result(#(State, List(Action)), Error) {
  case state.closing {
    Some(_) -> Ok(#(state, []))
    None -> {
      let state = State(..state, closing: Some(reason))
      let memberships =
        state.memberships
        |> dict.to_list
        |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
      use #(state, actions) <- result.map(
        list.try_fold(memberships, #(state, []), fn(accumulator, entry) {
          use #(state, actions) <- result.map(begin_close(
            accumulator.0,
            entry.1,
            reason,
            None,
          ))
          #(state, list.append(accumulator.1, actions))
        }),
      )
      let #(state, final_actions) = close_if_finished(state)
      #(state, list.append(actions, final_actions))
    }
  }
}

fn close_if_finished(state: State) -> #(State, List(Action)) {
  case state.closing, dict.size(state.memberships) {
    Some(reason), 0 -> #(State(..state, closed: True), [CloseConnection(reason)])
    Some(_), _ | None, _ -> #(state, [])
  }
}

fn reason(text: String) -> Json {
  json.object([#("reason", json.string(text))])
}

fn error_reply(
  join_reference: Option(String),
  reference: Option(String),
  topic: String,
  text: String,
) -> Action {
  Send(ReplyMessage(join_reference, reference, topic, StatusError, reason(text)))
}

type ExportedMembership {
  ExportedMembership(
    generation: Int,
    topic: String,
    join_reference: Option(String),
    phase: String,
    mode: String,
    operation: Option(Int),
    reference: Option(String),
    replacement: Bool,
  )
}

type ExportedReply {
  ExportedReply(generation: Int, operation: Int, reference: String)
}

type ExportedState {
  ExportedState(
    config: Config,
    epoch: String,
    next_channel: Int,
    next_operation: Int,
    heartbeat_remaining_milliseconds: Int,
    memberships: List(ExportedMembership),
    replies: List(ExportedReply),
    closing: Option(String),
    closed: Bool,
  )
}

/// Serializes `state` into a version `1` JSON snapshot at `now_milliseconds`.
///
/// Records remaining heartbeat time relative to `now_milliseconds` so `restore`
/// can rebase the deadline onto a new monotonic clock. Returns
/// `Error(InvalidClock)` if `now_milliseconds` is out of range or precedes the
/// last heartbeat, and `Error(SnapshotTooLarge)` if the JSON output exceeds
/// 1 MiB (`1_048_576` bytes).
pub fn export(state: State, now_milliseconds: Int) -> Result(String, Error) {
  use <- bool.guard(
    when: !safe_deadline(
      now_milliseconds,
      state.config.heartbeat_timeout_milliseconds,
    )
      || now_milliseconds < state.last_heartbeat_milliseconds,
    return: Error(InvalidClock),
  )
  let deadline =
    state.last_heartbeat_milliseconds
    + state.config.heartbeat_timeout_milliseconds
    + 1
  let remaining = case now_milliseconds >= deadline {
    True -> 0
    False -> deadline - now_milliseconds
  }
  let encoded =
    json.object([
      #("version", json.int(1)),
      #("config", encode_config(state.config)),
      #("epoch", json.string(state.connection.epoch)),
      #("next_channel", json.int(state.next_channel)),
      #("next_operation", json.int(state.next_operation)),
      #("heartbeat_remaining_ms", json.int(remaining)),
      #(
        "memberships",
        state.memberships
          |> dict.values
          |> list.sort(fn(left, right) {
            string.compare(left.topic, right.topic)
          })
          |> json.array(encode_membership),
      ),
      #(
        "replies",
        state.replies
          |> dict.to_list
          |> list.sort(fn(left, right) {
            int.compare(left.0.sequence, right.0.sequence)
          })
          |> json.array(fn(entry) {
            json.object([
              #("generation", json.int(entry.1.channel.generation)),
              #("operation", json.int(entry.0.sequence)),
              #("ref", json.string(entry.1.reference)),
            ])
          }),
      ),
      #("closing", encode_optional(option.map(state.closing, encode_reason))),
      #("closed", json.bool(state.closed)),
    ])
    |> json.to_string
  use <- bool.guard(
    when: string.byte_size(encoded) > maximum_snapshot_bytes,
    return: Error(SnapshotTooLarge),
  )
  Ok(encoded)
}

fn encode_config(config: Config) -> Json {
  json.object([
    #("max_topic_bytes", json.int(config.max_topic_bytes)),
    #("max_event_bytes", json.int(config.max_event_bytes)),
    #("max_channels", json.int(config.max_channels)),
    #("max_pending", json.int(config.max_pending)),
    #(
      "heartbeat_timeout_milliseconds",
      json.int(config.heartbeat_timeout_milliseconds),
    ),
    #("topicless_events", json.bool(config.topicless_events)),
  ])
}

fn encode_mode(mode: CloseMode) -> String {
  case mode {
    InvalidateImmediately -> "immediate"
    DrainBeforeCleanup -> "drain"
  }
}

fn encode_reason(reason: CloseReason) -> String {
  case reason {
    Normal -> "normal"
    Shutdown -> "shutdown"
    HeartbeatTimeout -> "heartbeat_timeout"
    Fault(text) -> "fault:" <> text
  }
}

fn encode_optional(value: Option(String)) -> Json {
  case value {
    Some(value) -> json.string(value)
    None -> json.null()
  }
}

fn encode_membership(membership: Membership) -> Json {
  let #(phase, mode, operation, reference, replacement) = case
    membership.phase
  {
    Authorizing(operation, reference) -> #(
      "authorizing",
      "immediate",
      Some(operation.sequence),
      reference,
      False,
    )
    Admitting(operation, reference, _, mode) -> #(
      "admitting",
      encode_mode(mode),
      Some(operation.sequence),
      reference,
      False,
    )
    Established(mode) -> #("established", encode_mode(mode), None, None, False)
    Closing(operation, _, mode, replacement, _) -> #(
      "closing",
      encode_mode(mode),
      Some(operation.sequence),
      None,
      option.is_some(replacement),
    )
  }
  json.object([
    #("generation", json.int(membership.channel.generation)),
    #("topic", json.string(membership.topic)),
    #("join_ref", encode_optional(membership.join_reference)),
    #("phase", json.string(phase)),
    #("mode", json.string(mode)),
    #("operation", case operation {
      Some(sequence) -> json.int(sequence)
      None -> json.null()
    }),
    #("ref", encode_optional(reference)),
    #("replacement", json.bool(replacement)),
  ])
}

fn config_decoder() -> decode.Decoder(Config) {
  use topic <- decode.field("max_topic_bytes", decode.int)
  use event <- decode.field("max_event_bytes", decode.int)
  use channels <- decode.field("max_channels", decode.int)
  use pending <- decode.field("max_pending", decode.int)
  use heartbeat <- decode.field("heartbeat_timeout_milliseconds", decode.int)
  use topicless <- decode.field("topicless_events", decode.bool)
  decode.success(Config(topic, event, channels, pending, heartbeat, topicless))
}

fn membership_decoder() -> decode.Decoder(ExportedMembership) {
  use generation <- decode.field("generation", decode.int)
  use topic <- decode.field("topic", decode.string)
  use join_reference <- decode.field("join_ref", decode.optional(decode.string))
  use phase <- decode.field("phase", decode.string)
  use mode <- decode.field("mode", decode.string)
  use operation <- decode.field("operation", decode.optional(decode.int))
  use reference <- decode.field("ref", decode.optional(decode.string))
  use replacement <- decode.field("replacement", decode.bool)
  decode.success(ExportedMembership(
    generation,
    topic,
    join_reference,
    phase,
    mode,
    operation,
    reference,
    replacement,
  ))
}

fn reply_decoder() -> decode.Decoder(ExportedReply) {
  use generation <- decode.field("generation", decode.int)
  use operation <- decode.field("operation", decode.int)
  use reference <- decode.field("ref", decode.string)
  decode.success(ExportedReply(generation, operation, reference))
}

fn state_decoder() -> decode.Decoder(ExportedState) {
  use config <- decode.field("config", config_decoder())
  use epoch <- decode.field("epoch", decode.string)
  use next_channel <- decode.field("next_channel", decode.int)
  use next_operation <- decode.field("next_operation", decode.int)
  use remaining <- decode.field("heartbeat_remaining_ms", decode.int)
  use memberships <- decode.field(
    "memberships",
    decode.list(membership_decoder()),
  )
  use replies <- decode.field("replies", decode.list(reply_decoder()))
  use closing <- decode.field("closing", decode.optional(decode.string))
  use closed <- decode.field("closed", decode.bool)
  decode.success(ExportedState(
    config,
    epoch,
    next_channel,
    next_operation,
    remaining,
    memberships,
    replies,
    closing,
    closed,
  ))
}

/// Reconstructs a `State` and recovery `Action` list from a JSON snapshot.
///
/// Subtracts `elapsed_milliseconds` from the snapshot's remaining heartbeat
/// time and rebases the deadline onto `now_milliseconds`. Checks the 1 MiB size
/// limit first (`SnapshotTooLarge`), then the clock (`InvalidClock`), then the
/// schema version (`UnsupportedVersion`), and then full state invariants
/// (`InvalidSnapshot`).
///
/// Established channels without in-flight replies survive intact with their
/// original `Channel` identity and `CloseMode`. Channels that were authorizing,
/// admitting, closing, or waiting on replies are dropped in sorted topic order
/// with a `TerminalMessage` for `Fault("work_lost")`, while monotonic
/// channel and operation counters are preserved. If the snapshot was already
/// closed, replays `CloseConnection(reason)` and `Deadline(None)`. If the
/// snapshot was mid-close, disconnects with `Fault("restore_during_close")`.
/// Otherwise checks whether the rebased heartbeat deadline has already passed.
///
/// ## Examples
///
/// ```gleam
/// import beryl_protocol
///
/// let assert Ok(initial) =
///   beryl_protocol.new(beryl_protocol.config(), "conn-snap", 1000)
/// let assert Ok(snapshot) = beryl_protocol.export(initial, 1500)
/// let assert Ok(#(_restored, _actions)) =
///   beryl_protocol.restore(snapshot, 200, 5000)
/// ```
pub fn restore(
  snapshot: String,
  elapsed_milliseconds: Int,
  now_milliseconds: Int,
) -> Result(#(State, List(Action)), Error) {
  use <- bool.guard(
    when: string.byte_size(snapshot) > maximum_snapshot_bytes,
    return: Error(SnapshotTooLarge),
  )
  use <- bool.guard(
    when: elapsed_milliseconds < 0 || !safe_integer(elapsed_milliseconds),
    return: Error(InvalidClock),
  )
  use value <- result.try(
    json.parse(snapshot, decode.dynamic)
    |> result.replace_error(InvalidSnapshot),
  )
  use version <- result.try(
    decode.run(value, decode.at(["version"], decode.int))
    |> result.replace_error(InvalidSnapshot),
  )
  use <- bool.guard(
    when: version != 1,
    return: Error(UnsupportedVersion(version)),
  )
  use exported <- result.try(
    decode.run(value, state_decoder())
    |> result.replace_error(InvalidSnapshot),
  )
  use _ <- result.try(validate_export(exported))
  use initial <- result.try(new(
    exported.config,
    exported.epoch,
    now_milliseconds,
  ))
  let remaining = case
    elapsed_milliseconds >= exported.heartbeat_remaining_milliseconds
  {
    True -> 0
    False -> exported.heartbeat_remaining_milliseconds - elapsed_milliseconds
  }
  let last_heartbeat_milliseconds =
    now_milliseconds
    - { exported.config.heartbeat_timeout_milliseconds + 1 - remaining }
  use <- bool.guard(
    when: !safe_integer(last_heartbeat_milliseconds),
    return: Error(InvalidClock),
  )
  let reply_generations =
    exported.replies
    |> list.map(fn(reply) { #(reply.generation, Nil) })
    |> dict.from_list
  let #(state, lost_actions) =
    exported.memberships
    |> list.sort(fn(left, right) { string.compare(left.topic, right.topic) })
    |> list.fold(#(initial, []), fn(accumulator, item) {
      let channel = Channel(initial.connection, item.generation)
      let lost =
        item.phase != "established"
        || dict.has_key(reply_generations, item.generation)
      case lost {
        True -> #(accumulator.0, [
          Send(TerminalMessage(
            item.join_reference,
            item.topic,
            Fault("work_lost"),
          )),
          ..accumulator.1
        ])
        False -> {
          let mode = case item.mode {
            "drain" -> DrainBeforeCleanup
            _ -> InvalidateImmediately
          }
          #(
            put_membership(
              accumulator.0,
              Membership(
                channel,
                item.topic,
                item.join_reference,
                Established(mode),
              ),
            ),
            accumulator.1,
          )
        }
      }
    })
  let state =
    State(
      ..state,
      next_channel: exported.next_channel,
      next_operation: exported.next_operation,
      last_heartbeat_milliseconds: last_heartbeat_milliseconds,
      closed: exported.closed,
    )
  let restored = case exported.closed, exported.closing {
    True, Some(reason) -> {
      use reason <- result.map(decode_reason(reason))
      #(State(..state, closing: Some(reason)), [
        CloseConnection(reason),
        Deadline(None),
      ])
    }
    True, None -> Error(InvalidSnapshot)
    False, closing -> {
      let input = case closing {
        Some(_) -> Disconnect(Fault("restore_during_close"))
        None -> CheckDeadline
      }
      step(state, input, now_milliseconds)
    }
  }
  use #(state, actions) <- result.map(restored)
  #(state, list.append(list.reverse(lost_actions), actions))
}

fn validate_export(exported: ExportedState) -> Result(Nil, Error) {
  let config = exported.config
  let reply_count = list.length(exported.replies)
  use _ <- result.try(with_limits(
    config,
    max_topic_bytes: config.max_topic_bytes,
    max_event_bytes: config.max_event_bytes,
    max_channels: config.max_channels,
    max_pending: config.max_pending,
    heartbeat_timeout_milliseconds: config.heartbeat_timeout_milliseconds,
  ))
  use <- bool.guard(
    when: exported.next_channel < 1
      || exported.next_operation < 1
      || !safe_integer(exported.next_channel)
      || !safe_integer(exported.next_operation)
      || exported.next_operation < exported.next_channel
      || exported.heartbeat_remaining_milliseconds < 0
      || !safe_integer(exported.heartbeat_remaining_milliseconds)
      || exported.heartbeat_remaining_milliseconds
      > config.heartbeat_timeout_milliseconds + 1
      || list.length(exported.memberships) > config.max_channels
      || reply_count > config.max_pending
      || { exported.closed && exported.memberships != [] }
      || { exported.closed && exported.closing == None }
      || {
      !exported.closed && exported.closing != None && exported.memberships == []
    },
    return: Error(InvalidSnapshot),
  )
  use _ <- result.try(case exported.closing {
    None -> Ok(Normal)
    Some(reason) -> decode_reason(reason)
  })
  use seen_memberships <- result.try(
    list.try_fold(
      exported.memberships,
      #(dict.new(), dict.new(), dict.new(), 0),
      fn(seen, item) {
        use <- bool.guard(
          when: item.generation < 1
            || item.generation >= exported.next_channel
            || !valid_topic(config, item.topic)
            || reserved_topic(item.topic)
            || dict.has_key(seen.0, item.topic)
            || dict.has_key(seen.1, item.generation)
            || { item.mode != "immediate" && item.mode != "drain" }
            || { exported.closing != None && item.phase != "closing" },
          return: Error(InvalidSnapshot),
        )
        use sequences <- result.try(validate_exported_phase(
          item,
          exported.next_operation,
          seen.2,
        ))
        let pending =
          seen.3
          + case item.phase {
            "authorizing" | "admitting" -> 1
            _ -> 0
          }
        use <- bool.guard(
          when: pending + reply_count > config.max_pending,
          return: Error(InvalidSnapshot),
        )
        Ok(#(
          dict.insert(seen.0, item.topic, Nil),
          dict.insert(seen.1, item.generation, item),
          sequences,
          pending,
        ))
      },
    ),
  )
  use _ <- result.map(
    list.try_fold(
      exported.replies,
      #(seen_memberships.2, dict.new()),
      fn(seen, reply) {
        let membership = dict.get(seen_memberships.1, reply.generation)
        let compatible = case membership {
          Ok(item) ->
            item.phase == "established"
            || { item.phase == "closing" && item.mode == "drain" }
          Error(Nil) -> False
        }
        use <- bool.guard(
          when: !compatible
            || reply.operation < 1
            || reply.operation >= exported.next_operation
            || dict.has_key(seen.0, reply.operation)
            || dict.has_key(seen.1, #(reply.generation, reply.reference)),
          return: Error(InvalidSnapshot),
        )
        Ok(#(
          dict.insert(seen.0, reply.operation, Nil),
          dict.insert(seen.1, #(reply.generation, reply.reference), Nil),
        ))
      },
    ),
  )
  Nil
}

fn decode_reason(reason: String) -> Result(CloseReason, Error) {
  case reason {
    "normal" -> Ok(Normal)
    "shutdown" -> Ok(Shutdown)
    "heartbeat_timeout" -> Ok(HeartbeatTimeout)
    "fault:" <> text -> Ok(Fault(text))
    _ -> Error(InvalidSnapshot)
  }
}

fn validate_exported_phase(
  item: ExportedMembership,
  next_operation: Int,
  seen: Dict(Int, Nil),
) -> Result(Dict(Int, Nil), Error) {
  case item.phase, item.operation {
    "established", None if !item.replacement && item.reference == None ->
      Ok(seen)
    "authorizing", Some(sequence)
    | "admitting", Some(sequence)
    | "closing", Some(sequence)
    -> {
      use <- bool.guard(
        when: sequence < 1
          || sequence >= next_operation
          || dict.has_key(seen, sequence)
          || { item.phase != "closing" && item.replacement }
          || { item.phase == "closing" && item.reference != None },
        return: Error(InvalidSnapshot),
      )
      Ok(dict.insert(seen, sequence, Nil))
    }
    _, _ -> Error(InvalidSnapshot)
  }
}
