//// CRDT-backed distributed presence tracking with lock-free ETS reads and
//// `pg`-based PubSub replication.
////
//// Start a presence actor under supervision with `supervised` and pass the
//// returned `Presence` handle to `beryl.with_presence_handle` (for declarative
//// `PresenceTrack`/`PresenceUntrack` socket effects and `beryl/channel`
//// `on_presence` observers) or call `track`, `update`, `untrack`,
//// `untrack_all`, `list`, `get_by_key`, and `count` directly.
////
//// `Presence` handles are bound to the BEAM node that created them: reads
//// query an actor-owned ETS table directly and fail with `Error(Nil)` if the
//// actor stops or if the handle is used from another node.
////
//// This module wraps the pure `lattice_presence/presence_state` CRDT in an
//// OTP actor that:
//// - Handles track/update/untrack calls
//// - Publishes an actor-owned ETS read model
//// - Requests snapshots at startup and periodically through PubSub
//// - Receives remote snapshots and merges them internally
//// - Hides unavailable remote replicas without forgetting their causal state
//// - Invokes `on_diff` when local changes or merges produce non-empty diffs
////
//// Each actor owns its local entries. Remote snapshots are accepted only from
//// a live owner answering an outstanding request, never through a relay.
//// Unavailable state is retained for 60 seconds before safe compaction; see
//// `with_pubsub` for the recovery and incarnation rules.
////
//// Presence is independent of the beryl runtime and runs under your
//// application's supervision tree.
////
//// ## Read consistency
////
//// The presence actor is the only writer to a protected ETS read model.
//// It atomically replaces each topic's snapshot after completing a mutation,
//// merge, or prune. Synchronous mutations publish before replying, and
//// runtime mutations acknowledge only after publishing, so a later read
//// observes the completed mutation without waiting on the actor mailbox.
//// A read-model deletion failure stops publication and enters the mutation or
//// sync processing error path; it is never treated as a successful write.
////
//// A read concurrent with a queued or in-progress mutation can observe the
//// previous or new complete snapshot. Reads of separate topics do not form
//// one atomic view. If the actor stops, it also destroys the table, and reads
//// return `Error(Nil)` instead of stale data.
////
//// ## Example
////
//// ```gleam
//// import beryl
//// import beryl/presence
//// import beryl/wire
//// import gleam/otp/static_supervisor
////
//// let #(presence_handle, presence_spec) =
////   presence.default_config("node_a")
////   |> presence.supervised
////
//// let _beryl_config =
////   beryl.config(wire.phoenix_codec())
////   |> beryl.with_presence_handle(presence: presence_handle)
////
//// let assert Ok(_supervisor) =
////   static_supervisor.new(static_supervisor.OneForOne)
////   |> static_supervisor.add(presence_spec)
////   |> static_supervisor.start()
//// ```

import beryl/endpoint
import beryl/internal
import beryl/log
import beryl/overload
import beryl/pubsub.{type Pubsub}
import beryl/pubsub_native
import beryl/telemetry
import beryl/work_queue
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import gleam/set.{type Set}
import gleam/string
import lattice_presence/presence_state as state
import rasa/monotonic

/// Well-known PubSub topic for presence state replication
const sync_topic = "beryl:presence:sync"

/// PubSub event name for presence sync messages
const sync_event = "presence_sync"

const replica_retention_ms = 60_000

const retirement_check_interval_ms = 1000

fn monotonic_time_ms() -> Int {
  monotonic.time(monotonic.Millisecond)
}

/// A running Presence instance.
///
/// This handle is opaque. Callers cannot forge actor subjects or depend on
/// the runtime representation. It contains the actor's stable registered
/// subject and the name of its actor-owned ETS read model.
///
/// ## Mutation errors
///
/// Synchronous mutations return `overload.CallError` values:
///
/// - `AdmissionRejected(reason)` when queue lookup or admission fails. The
///   reason is `Unavailable`, `Closed`, `Overloaded(boundary)`, or
///   `ItemTooLarge(boundary)`.
/// - `RequestTimedOut` when the actor does not reply within the configured
///   timeout. Pending work is cancelled, but a running mutation may complete.
/// - `OwnerUnavailable` when the queue owner exits while the caller waits.
/// - `RequestInvalidTimeout(value)` when the configured timeout is outside
///   1..4_294_967_295 ms. No request is constructed or admitted.
///
/// An actor that is already unavailable can cause
/// `AdmissionRejected(Unavailable)` during queue lookup.
/// `track` wraps call errors in `TrackRequestFailed`, and `update` wraps them
/// in `RequestFailed`. `untrack` and `untrack_all` return call errors directly.
/// `track` and `update` also return their documented mutation-specific errors.
///
/// ## Node affinity
///
/// The stable registered subject and ETS read model are resolved on the
/// caller's node, after checking the handle's origin. Keep a `Presence` handle
/// on the node where its child specification runs. From another BEAM node,
/// synchronous mutations (`track`, `update`, `untrack`, and `untrack_all`)
/// return typed unavailable errors. Reads (`list`, `get_by_key`, and `count`)
/// return `Error(Nil)` without reading a local namesake. Use PubSub
/// replication (`with_pubsub`) to share presence state across nodes instead of
/// moving the handle itself.
pub opaque type Presence {
  Presence(
    origin: process.Pid,
    subject: Subject(Message),
    read_name: process.Name(Message),
    call_timeout_ms: Int,
  )
}

type State =
  state.State

/// Broadcast scope for a `Diff`, indicating whether connected peers on remote
/// nodes still need to receive the change.
pub type DiffScope {
  /// Change originated locally (or via `diff`); broadcast across the cluster
  /// when PubSub is configured.
  Cluster
  /// Replication, failure detection, and recovery describe this node's view.
  /// Deliver these diffs only to socket subscribers on the observing node.
  LocalNode
}

/// Opaque set of presence joins and leaves grouped by topic, tagged with a
/// `DiffScope`.
///
/// Delivered to `with_on_diff` callbacks and accepted by
/// `beryl.broadcast_presence_diff` and `beryl/presence/wire.encode_diff`.
pub opaque type Diff {
  Diff(
    joins: Dict(String, List(PresenceEntry)),
    leaves: Dict(String, List(PresenceEntry)),
    scope: DiffScope,
  )
}

/// A single tracked presence record on a topic.
///
/// - `session_id`: identifier for the owning session or socket.
/// - `key`: logical presence key (such as a user ID); multiple sessions can
///   share a key.
/// - `metadata`: JSON metadata stored for this entry; when tracked as a JSON
///   object, beryl injects a unique `"phx_ref"` string field.
pub type PresenceEntry {
  PresenceEntry(session_id: String, key: String, metadata: json.Json)
}

/// One topic's presence stream, delivered by `channel.on_presence`.
///
/// A subscription starts with one snapshot, including an empty list for an
/// empty topic. Later changes include this connection's own changes and
/// changes merged from other nodes. Apply leaves before joins; a metadata
/// update contains both the old entry's leave and the new entry's join.
pub type Event {
  /// Initial full list of visible entries for the subscribed topic.
  Snapshot(entries: List(PresenceEntry))
  /// Incremental batch of entries that joined or left the subscribed topic.
  Changed(joins: List(PresenceEntry), leaves: List(PresenceEntry))
}

/// Sequenced presence event envelope used by credit-based observer delivery.
@internal
pub type Delivery {
  Delivery(sequence: Int, event: Event)
}

/// Failure reason reported when a topic presence observation stops.
@internal
pub type ObservationError {
  /// The presence actor was unavailable or restarted with a different PID.
  SourceUnavailable
  /// Initial snapshot delivery did not arrive before the runtime deadline.
  SubscriptionTimedOut
  /// The observer fell behind by more than 64 queued change batches.
  ObserverOverflow
}

/// Formats an `ObservationError` as a human-readable diagnostic string.
@internal
pub fn describe_observation_error(error: ObservationError) -> String {
  case error {
    SourceUnavailable -> "presence source unavailable"
    SubscriptionTimedOut -> "presence subscription timed out"
    ObserverOverflow -> "presence observer exceeded 64 pending change batches"
  }
}

/// A failure addressed to the socket actor, not the potentially blocked worker.
@internal
pub type ObservationFailure {
  ObservationFailure(
    socket_id: String,
    topic: String,
    worker: process.Pid,
    reason: ObservationError,
  )
}

/// Opaque handle representing an active credit-controlled topic observer
/// subscription.
@internal
pub opaque type Subscription {
  Subscription(
    id: Reference,
    subject: Subject(Message),
    monitor: process.Monitor,
  )
}

type Observer {
  Observer(
    topic: String,
    events: Subject(Delivery),
    failures: Subject(ObservationFailure),
    failure: ObservationFailure,
    monitor: process.Monitor,
    sequence: Int,
    in_flight: Bool,
    pending: List(Event),
    pending_count: Int,
  )
}

/// Registers a credit-controlled observer for `topic` on `presence`.
///
/// Captures and monitors the current presence actor PID, then requests an
/// initial `Snapshot` followed by acknowledged `Changed` batches. Returns
/// `Error(Nil)` if `presence` is remote or unavailable.
@internal
pub fn subscribe(
  presence: Presence,
  socket_id: String,
  topic: String,
  worker: process.Pid,
  events: Subject(Delivery),
  failures: Subject(ObservationFailure),
) -> Result(Subscription, Nil) {
  use <- bool.guard(
    when: !pubsub_native.is_local_pid(presence.origin),
    return: internal.result_error(Nil),
  )
  use #(subject, owner) <- result.try(endpoint.capture(presence.subject))
  let id = reference.new()
  let subscription = Subscription(id, subject, process.monitor(owner))
  process.send(
    subject,
    Observe(
      id,
      owner,
      worker,
      topic,
      events,
      failures,
      ObservationFailure(socket_id, topic, worker, SourceUnavailable),
    ),
  )
  Ok(subscription)
}

/// Returns the process monitor watching the presence actor for `subscription`.
@internal
pub fn subscription_monitor(subscription: Subscription) -> process.Monitor {
  subscription.monitor
}

/// Return credit only for the exact delivery whose effects have completed.
@internal
pub fn acknowledge(subscription: Subscription, sequence: Int) -> Nil {
  process.send(subscription.subject, ObserverCredit(subscription.id, sequence))
}

/// Stop observing. Call from the socket actor that created the source monitor.
@internal
pub fn unsubscribe(subscription: Subscription) -> Nil {
  process.demonitor_process(subscription.monitor)
  process.send(subscription.subject, Unobserve(subscription.id))
}

/// Build a presence diff from topic-grouped joins and leaves.
///
/// Most applications receive diffs from `Config.on_diff`. Use this function
/// to construct an application diff with `Cluster` scope for
/// `beryl.broadcast_presence_diff`. Do not rebuild a replica-view diff with
/// this function: that would discard its `LocalNode` scope.
pub fn diff(
  joins joins: List(#(String, List(PresenceEntry))),
  leaves leaves: List(#(String, List(PresenceEntry))),
) -> Diff {
  Diff(
    joins: dict.from_list(joins),
    leaves: dict.from_list(leaves),
    scope: Cluster,
  )
}

/// Return where this diff may be delivered.
///
/// Local application mutations produce `Cluster` diffs. Remote snapshots and
/// replica availability changes produce `LocalNode` diffs, even when one
/// update contains both causal changes and liveness changes. They repair the
/// observing node's view and must not be rebroadcast to other nodes.
///
/// Prefer `beryl.broadcast_presence_diff`, which handles this distinction.
/// Custom publishers must preserve it; the Phoenix JSON payload has no scope.
pub fn diff_scope(diff: Diff) -> DiffScope {
  diff.scope
}

/// Returns the deduplicated list of topics appearing in `diff`'s joins or
/// leaves.
pub fn diff_topics(diff: Diff) -> List(String) {
  list.append(dict.keys(diff.joins), dict.keys(diff.leaves))
  |> list.unique
}

/// Returns the joined `PresenceEntry` list for `topic` in `diff`, or `[]` if
/// none.
pub fn diff_joins(diff: Diff, topic: String) -> List(PresenceEntry) {
  dict.get(diff.joins, topic)
  |> result.unwrap([])
}

/// Returns the departed `PresenceEntry` list for `topic` in `diff`, or `[]` if
/// none.
pub fn diff_leaves(diff: Diff, topic: String) -> List(PresenceEntry) {
  dict.get(diff.leaves, topic)
  |> result.unwrap([])
}

type Projection =
  Dict(String, Dict(PresenceEntry, Int))

fn project_visible(crdt: State) -> Projection {
  state.online_list(crdt)
  |> list.fold(dict.new(), fn(projection, entry) {
    let #(session_id, topic, key, metadata) = entry
    change_projected_entry(
      projection,
      topic,
      PresenceEntry(session_id, key, metadata),
      1,
    )
  })
}

fn change_projected_entry(
  projection: Projection,
  topic: String,
  entry: PresenceEntry,
  amount: Int,
) -> Projection {
  let entries = dict.get(projection, topic) |> result.unwrap(dict.new())
  let count = dict.get(entries, entry) |> result.unwrap(0)
  let entries = case count + amount {
    0 -> dict.delete(entries, entry)
    remaining -> dict.insert(entries, entry, remaining)
  }
  case dict.is_empty(entries) {
    True -> dict.delete(projection, topic)
    False -> dict.insert(projection, topic, entries)
  }
}

fn apply_projected_entries(
  projection: Projection,
  changes: Dict(String, List(PresenceEntry)),
  amount: Int,
) -> Projection {
  dict.fold(changes, projection, fn(projection, topic, entries) {
    list.fold(entries, projection, fn(projection, entry) {
      change_projected_entry(projection, topic, entry, amount)
    })
  })
}

fn apply_projection(projection: Projection, diff: Diff) -> Projection {
  projection
  |> apply_projected_entries(diff.leaves, -1)
  |> apply_projected_entries(diff.joins, 1)
}

fn projected_entries(
  projection: Projection,
  topic: String,
) -> List(PresenceEntry) {
  dict.get(projection, topic)
  |> result.unwrap(dict.new())
  |> dict.fold([], fn(entries, entry, count) {
    list.append(list.repeat(entry, count), entries)
  })
}

fn added_entries(
  after: Projection,
  before: Projection,
) -> Dict(String, List(PresenceEntry)) {
  dict.fold(after, dict.new(), fn(grouped, topic, entries) {
    let previous = dict.get(before, topic) |> result.unwrap(dict.new())
    let added =
      dict.fold(entries, [], fn(added, entry, count) {
        let increase = count - { dict.get(previous, entry) |> result.unwrap(0) }
        case increase > 0 {
          True -> list.append(list.repeat(entry, increase), added)
          False -> added
        }
      })
    case added {
      [] -> grouped
      _ -> dict.insert(grouped, topic, added)
    }
  })
}

/// The CRDT's merge diff includes hidden entries. Compare final visible
/// multisets instead, preserving duplicate non-object metas without phx_ref.
fn visible_diff(before: Projection, after: Projection) -> Diff {
  Diff(
    joins: added_entries(after, before),
    leaves: added_entries(before, after),
    scope: LocalNode,
  )
}

/// The snapshot request carried over PubSub between presence replicas.
///
/// Version 2 replaces unsolicited state gossip with request/reply snapshots.
/// The version stays in the first tuple field so version 1 peers can reject
/// it before reading the changed fields. The outer PubSub tuple is unchanged.
@internal
pub type SyncPayload {
  SyncPayload(
    version: Int,
    request: Reference,
    reply: Subject(SyncReply),
    request_back: Bool,
  )
}

/// Snapshot reply returned by a remote presence replica in response to a
/// `SyncPayload`.
@internal
pub type SyncReply {
  SyncReply(request: Reference, owner: process.Pid, state: state.State)
}

/// Configuration for starting presence.
///
/// Build configurations with `default_config` and the `with_*` functions.
/// beryl can then add options without exposing record fields as public API.
pub opaque type Config {
  Config(
    /// PubSub scope configuration for cross-node replication
    pubsub: Option(pubsub.PubsubConfig),
    /// This node's replica base name. Must identify at most one live node
    /// in the cluster. Each actor start derives a unique incarnation name
    /// from it, so restarting a node never reuses the previous
    /// incarnation's CRDT clocks; state from older incarnations of the
    /// same base is pruned automatically. Two *live* nodes sharing
    /// a base violate the ownership contract; concurrent reuse is unsupported.
    replica: String,
    /// How often to request snapshots for replication (ms). Non-positive
    /// values disable periodic requests, but not the initial exchange or replies.
    broadcast_interval_ms: Int,
    /// Timeout for synchronous presence mutations (ms).
    call_timeout_ms: Int,
    /// Optional callback invoked immediately when a merge produces a non-empty diff.
    /// This ensures no diffs are lost when multiple merges occur in rapid succession.
    /// Runs synchronously on the actor. Publication ordering depends on
    /// whether the change is local or remote -- see `with_on_diff`.
    on_diff: Option(fn(Diff) -> Nil),
    queue_limits: overload.Limits,
    telemetry: Bool,
    local_clock: fn(Dict(String, Int), String) -> Result(Int, Nil),
  )
}

/// Errors from tracking a presence.
pub type PresenceTrackError {
  /// The timeout was invalid, admission failed, the actor exited, or the request timed out.
  TrackRequestFailed(overload.CallError)
  /// The underlying CRDT state was missing the local replica clock after join.
  TrackInvalidCrdtState
  /// Metadata is invalid JSON or an object field exceeds 64 nested containers. Nothing changed.
  TrackInvalidMetadata
}

/// Errors from an update to a tracked presence.
pub type PresenceUpdateError {
  /// `reference` was not found or belongs to a runtime-owned presence entry
  /// rather than a public `track` call.
  UnknownReference(reference: String)
  /// The timeout was invalid, queue lookup or admission failed, the actor exited, or the request timed out.
  RequestFailed(overload.CallError)
  /// The CRDT did not expose its local clock after joining. The old reference remains valid.
  UpdateInvalidCrdtState
  /// Metadata is invalid JSON or an object field exceeds 64 nested containers. The old reference remains valid.
  UpdateInvalidMetadata
}

/// Opaque actor message type for a supervised `Presence` worker.
pub opaque type Message {
  WorkAvailable
  WorkRecoveryTick
  Observe(
    id: Reference,
    owner: process.Pid,
    worker: process.Pid,
    topic: String,
    events: Subject(Delivery),
    failures: Subject(ObservationFailure),
    failure: ObservationFailure,
  )
  ObserverCredit(id: Reference, sequence: Int)
  Unobserve(id: Reference)
  Track(
    topic: String,
    key: String,
    session_id: String,
    metadata: json.Json,
    reply: fn(Result(String, PresenceTrackError)) -> Nil,
  )
  Update(
    reference: String,
    metadata: json.Json,
    reply: fn(Result(String, PresenceUpdateError)) -> Nil,
  )
  Untrack(reference: String, reply: fn(Nil) -> Nil)
  UntrackAll(session_id: String, reply: fn(Nil) -> Nil)
  /// Asynchronous track used by the runtime's effect interpreter. The new
  /// entry supersedes every runtime-owned reference this actor still holds for the
  /// same logical `(session_id, topic, key)` — `replace`, when the caller knows the
  /// previous reference, plus any runtime reference the caller has lost track of (an
  /// earlier operation it timed out on, say). Public synchronous references remain
  /// independently owned. The owner is monitored so all runtime references for its
  /// session are removed when it exits. All of that happens in actor order, so
  /// cleanup cannot race ahead of an in-flight mutation.
  TrackAsync(
    topic: String,
    key: String,
    session_id: String,
    metadata: json.Json,
    replace: Option(String),
    owner: process.Pid,
    tag: String,
    operation_id: Int,
    reply: Subject(MutationAck),
  )
  /// Asynchronous batch untrack by reference, used by the runtime for both the
  /// `PresenceUntrack` effect and topic-close cleanup. Every reference is removed
  /// in one turn, producing one `on_diff` and one read-model publication
  /// per touched topic.
  UntrackAsync(
    references: List(String),
    tag: String,
    operation_id: Int,
    reply: Subject(MutationAck),
  )
  /// Fire-and-forget runtime-owned socket sweep, used while the runtime is
  /// shutting down and unable to wait for an acknowledgement. Public references
  /// and references from replacement socket owners remain independently owned.
  UntrackRuntimeOwner(owner: process.Pid)
  BroadcastTick
  /// Incoming PubSub snapshot request from a remote replica.
  RemoteSync(pubsub_message: pubsub.Message(SyncPayload))
  RemoteSnapshot(reply: SyncReply)
  RemoteReplicaDown(down: process.Down)
  RetirementTick
}

/// Acknowledgement of an asynchronous presence mutation.
///
/// `tag` and `operation_id` are echoed back verbatim from the request so the
/// caller can route the acknowledgement to the right waiter and discard
/// acknowledgements for operations it has already given up on.
@internal
pub type MutationAck {
  MutationAck(tag: String, operation_id: Int, outcome: MutationOutcome)
}

/// Outcome reported inside a `MutationAck`.
@internal
pub type MutationOutcome {
  /// A track completed: the generated reference and the metadata as actually stored
  /// (the caller's metadata with `phx_ref` merged in), so the caller's own
  /// bookkeeping, diffs, and later leaves all use identical metadata.
  Tracked(reference: String, metadata: json.Json)
  /// Requested references were untracked (or owner had already exited).
  Untracked
  /// The track was rejected. No entry or replacement was committed.
  /// A retained replacement reference lets the caller clean up a late rejection.
  TrackFailed(replaced: Option(String))
}

type RuntimeOwnerWatch {
  RuntimeOwnerExited
  PresenceExited
}

// ── Read model (ETS) ─────────────────────────────────────────────────────────
//
// `list`, `get_by_key`, and `count` read a materialized snapshot per topic
// from an ETS table the actor owns, rather than calling the actor. Only the
// actor process ever writes to this table, and only after a local mutation,
// remote merge, or replica-pruning operation has produced a complete new
// CRDT state — so readers never observe a partially updated topic. The
// table's lifetime is tied to the actor process: it is destroyed
// automatically when the actor stops, so a dead actor's reads fail
// explicitly (via `TableGone`) instead of silently returning stale or empty
// data. ETS tables (and this raw table reference) are node-local, so those
// same reads also fail explicitly if a `Presence` handle is ever used from a
// process on a different BEAM node than the one that started it — see the
// node affinity note on `Presence`.
//
// Each topic's row stores its entry count alongside its entry list (rather
// than deriving the count from the list on read) so `count` can fetch just
// the count field via `ets:lookup_element/4` -- O(1) and without copying the
// entry list out of the table -- instead of paying `list.length` (and a full
// list copy) on every call the way `list(presence, topic) |> list.length`
// would.

/// The outcome of looking up a topic's materialized entries. Constructed
/// directly by `beryl_presence_read_ffi` (its runtime representation must
/// match this type's constructors exactly: `Found(x)` as `{found, x}`,
/// `NotFound` as `not_found`, `TableGone` as `table_gone`).
type TopicLookup {
  Found(List(PresenceEntry))
  NotFound
  TableGone
}

/// The outcome of looking up a topic's materialized count. Constructed
/// directly by `beryl_presence_read_ffi` (its runtime representation must
/// match this type's constructors exactly: `CountFound(n)` as
/// `{count_found, n}`, `CountTableGone` as `count_table_gone`). A missing
/// topic reads as `CountFound(0)`, not an error -- the count field defaults
/// to `0` in the FFI, since "never tracked" and "empty" mean the same thing
/// to a caller of `count`.
type CountLookup {
  CountFound(Int)
  CountTableGone
}

/// The actor-owned ETS read-model table reference. Opaque phantom type:
/// values are only created and consumed by `beryl_presence_read_ffi`.
type ReadTable

type ReadTableWriteError {
  ReadTableUnavailable
}

@external(erlang, "beryl_presence_read_ffi", "new_table")
fn ffi_new_read_table(name: process.Name(Message)) -> ReadTable

@external(erlang, "beryl_presence_read_ffi", "put_topic")
fn ffi_put_topic(
  table: ReadTable,
  topic: String,
  count: Int,
  entries: List(PresenceEntry),
) -> Result(Nil, ReadTableWriteError)

@external(erlang, "beryl_presence_read_ffi", "delete_topic")
fn ffi_delete_topic(
  table: ReadTable,
  topic: String,
) -> Result(Nil, ReadTableWriteError)

@external(erlang, "beryl_presence_read_ffi", "get_topic")
fn ffi_get_topic(name: process.Name(Message), topic: String) -> TopicLookup

@external(erlang, "beryl_presence_read_ffi", "get_count")
fn ffi_get_count(name: process.Name(Message), topic: String) -> CountLookup

/// Materialize a topic's current entries (and their count) from its projection into
/// the read model, or remove its snapshot entirely once it has no entries
/// left, so a missing topic is only ever "no snapshot recorded", never a
/// stale empty leftover.
fn publish_topic(
  table: ReadTable,
  projection: Projection,
  topic: String,
) -> Result(Nil, ReadTableWriteError) {
  let entries = projected_entries(projection, topic)
  case entries {
    [] -> ffi_delete_topic(table, topic)
    _ -> ffi_put_topic(table, topic, list.length(entries), entries)
  }
}

/// Republish every topic named in `topics` from the projection. Used after
/// operations (remote merges, replica pruning) that can touch several
/// topics at once.
fn publish_topics(
  table: ReadTable,
  projection: Projection,
  topics: List(String),
) -> Result(Nil, ReadTableWriteError) {
  list.try_each(topics, fn(topic) { publish_topic(table, projection, topic) })
}

fn publication_result(
  result: Result(Nil, ReadTableWriteError),
) -> Result(Nil, ReadTableWriteError) {
  case result {
    Ok(Nil) -> Ok(Nil)
    Error(error) -> {
      log.error(
        internal.logger("beryl.presence"),
        "Presence read model is unavailable for publication",
        [],
      )
      Error(error)
    }
  }
}

/// Read a topic's materialized entries directly from the read model.
///
/// Returns `Error(Nil)` if the read model table is unavailable -- either
/// because the presence actor that owns it is no longer running, or because
/// this handle is being used from a process on a different BEAM node than
/// the one the child was started on (see the node affinity note on `Presence`).
fn read_entries(
  presence: Presence,
  topic: String,
) -> Result(List(PresenceEntry), Nil) {
  use <- bool.guard(
    when: !pubsub_native.is_local_pid(presence.origin),
    return: internal.result_error(Nil),
  )
  case ffi_get_topic(presence.read_name, topic) {
    Found(entries) -> Ok(entries)
    NotFound -> Ok([])
    TableGone -> Error(Nil)
  }
}

/// A tracked presence's location within the CRDT, keyed by tracking reference.
type RefOwner {
  PublicOwner
  RuntimeOwner(process.Pid)
}

type TrackedPresence {
  TrackedPresence(
    topic: String,
    key: String,
    session_id: String,
    metadata: json.Json,
    tag: state.Tag,
    owner: RefOwner,
  )
}

type PendingSync {
  PendingSync(request: Reference, round: Int, requested_at: Int)
}

type ReplicaAvailability {
  Available(monitor: process.Monitor)
  Unavailable(since: Int)
}

type ReplicaOwner {
  ReplicaOwner(
    replica: String,
    pid: process.Pid,
    availability: ReplicaAvailability,
    confirmed_round: Int,
  )
}

type SyncState {
  SyncState(
    reply: Subject(SyncReply),
    requests: Dict(process.Pid, PendingSync),
    round: Int,
    /// One confirmed incarnation per configured replica base.
    owners: Dict(String, ReplicaOwner),
  )
}

/// Internal actor state
type ActorState {
  ActorState(
    crdt: State,
    config: Config,
    pubsub: Option(Pubsub(SyncPayload)),
    /// The actor's PID subject, used by queue wakeups and owner monitors.
    self_subject: Option(Subject(Message)),
    sync: Option(SyncState),
    /// Maps each server-generated tracking reference to the presence it created, so
    /// `untrack` can locate the correct CRDT entry to leave. Populated on
    /// `Track` and pruned on `Untrack`/`UntrackAll`.
    references: Dict(String, TrackedPresence),
    /// Secondary memberships are removed even when the CRDT tag is absent.
    owner_refs: Dict(process.Pid, Set(String)),
    session_refs: Dict(String, Set(String)),
    /// Logical runtime identity excludes the PID; public references are not indexed.
    runtime_key_refs: Dict(#(String, String, String), Set(String)),
    /// Socket actors with a reserved cleanup obligation and a live monitor.
    runtime_owners: Set(process.Pid),
    /// The ETS table backing the read model that `list`, `get_by_key`, and
    /// `count` read directly. Owned by this actor process; see `publish_topic`.
    read_table: ReadTable,
    inbox: work_queue.Queue(Message),
    observers: Dict(Reference, Observer),
    observer_topics: Dict(String, Set(Reference)),
    observer_monitors: Dict(process.Monitor, Reference),
    timer_subject: Subject(Message),
    /// Visible multisets, indexed by topic. Local mutations touch only their topics.
    projection: Projection,
  )
}

/// Returns the default `Config` for a presence replica named `replica`.
///
/// Each actor start mints a unique CRDT incarnation from `replica` so restarts
/// do not collide with clocks remembered by peers. Use distinct base replica
/// names across nodes in the same cluster.
///
/// Defaults:
/// - `pubsub`: `None` (single-node only)
/// - `broadcast_interval_ms`: `1500`
/// - `call_timeout_ms`: `5000`
/// - `on_diff`: `None`
/// - `queue_limits`: `overload.shared_limits()`
/// - `telemetry`: `False`
///
/// ## Examples
///
/// ```gleam
/// import beryl/presence
/// import beryl/pubsub
///
/// let config =
///   presence.default_config("node_a")
///   |> presence.with_pubsub(pubsub.default_config())
///   |> presence.with_broadcast_interval(2000)
///   |> presence.with_on_diff(fn(_diff) { Nil })
/// ```
pub fn default_config(replica: String) -> Config {
  Config(
    pubsub: None,
    replica: replica,
    broadcast_interval_ms: 1500,
    call_timeout_ms: 5000,
    on_diff: None,
    queue_limits: overload.shared_limits(),
    telemetry: False,
    local_clock: dict.get,
  )
}

/// Overrides the local CRDT clock lookup function (used for fault-injection
/// tests).
@internal
pub fn with_local_clock_lookup(
  config: Config,
  lookup: fn(Dict(String, Int), String) -> Result(Int, Nil),
) -> Config {
  Config(..config, local_clock: lookup)
}

/// Enable PubSub replication for presence.
///
/// Use a fixed scope reserved for presence sync payloads on every node.
/// Do not reuse the scope used by `beryl.with_pubsub`, which carries JSON
/// broadcasts. Different topics do not isolate incompatible payload types.
/// The PubSub same-scope caller obligation also applies to presence; its
/// envelope version is not runtime validation of arbitrary BEAM terms.
///
/// Pass a `pubsub.PubsubConfig`, not a running PubSub handle. Presence starts
/// or attaches to this scope in each actor initializer and rejoins after a
/// supervised restart, including after registry replacement. The original
/// `Presence` handle works again; local entries and references reset on restart.
/// Application-held stale PubSub handles remain invalid. No application type
/// annotation for the internal replication payload is needed.
///
/// Remote visibility follows monitored actor ownership and the local `pg`
/// membership view. Actor exit, node disconnection, or membership loss hides
/// that replica and emits leaves. Its causal state remains available for repair.
/// A fresh snapshot from the same actor restores its current entries; a
/// replacement actor starts a new incarnation. A partition can therefore hide
/// sessions that remain connected to their local node.
/// During local PubSub scope recovery, presence hides remote replicas, retains
/// their causal history, and retries membership checks on its scheduled ticks.
///
/// Each snapshot contains only its sender's authoritative state. A receiver's
/// request order, not a random suffix or message arrival order, determines
/// whether a new incarnation can replace its known owner. Concurrent live
/// actors sharing a replica base in one scope are unsupported.
///
/// A confirmed replacement retires its predecessor. Otherwise, unavailable
/// state remains for 60 seconds, checked every second while the actor runs.
/// Compaction invalidates outstanding requests. A returning actor must answer
/// a new request with its current full local snapshot, so delayed replies and
/// lagging peers cannot reintroduce compacted history. The retention check also
/// runs when periodic snapshot requests are disabled. Actor work can delay it.
pub fn with_pubsub(config: Config, pubsub: pubsub.PubsubConfig) -> Config {
  Config(..config, pubsub: Some(pubsub))
}

/// Bound queued and executing local mutations. Replication is not admitted here.
pub fn with_queue_limits(config: Config, limits: overload.Limits) -> Config {
  Config(..config, queue_limits: limits)
}

/// Enables `:telemetry` event emission for the presence actor and its work
/// queue.
pub fn with_telemetry(config: Config) -> Config {
  Config(..config, telemetry: True)
}

/// Set how often presence requests full snapshots from its PubSub peers.
///
/// Requests run at startup and every `interval_milliseconds` thereafter,
/// including when no application state changes. Lost requests or replies are
/// retried on later ticks. The default is 1500 ms; this is a repair cadence, not a convergence
/// deadline. Delivery, membership propagation, and actor work can delay repair.
///
/// A non-positive value disables periodic requests, not the initial request or
/// replies to peers. Without periodic requests, quiet recovery is not guaranteed.
pub fn with_broadcast_interval(
  config: Config,
  interval_milliseconds: Int,
) -> Config {
  Config(..config, broadcast_interval_ms: interval_milliseconds)
}

/// Set the timeout for synchronous presence mutations, in milliseconds.
///
/// This timeout applies to `track`, `update`, `untrack`, and `untrack_all`. These
/// functions return `RequestTimedOut` if the actor does not reply in time.
/// `track` wraps it in `TrackRequestFailed`, and `update` in `RequestFailed`.
/// Pending work is cancelled, but running mutations may still complete.
/// The default is 5000 ms.
///
/// The supported range is 1..4_294_967_295 ms. Other values are retained in
/// the configuration. Mutations return `RequestInvalidTimeout(value)` before
/// queue lookup, request construction, or admission. `track` wraps this error
/// in `TrackRequestFailed`, and `update` in `RequestFailed`.
pub fn with_call_timeout(config: Config, timeout_milliseconds: Int) -> Config {
  Config(..config, call_timeout_ms: timeout_milliseconds)
}

/// Set the callback for diffs from local changes, remote merges, or replica
/// availability changes.
///
/// Pass the original diff to `beryl.broadcast_presence_diff` to preserve its
/// delivery scope. Application mutations publish cluster-wide at their source.
/// Replication and availability callbacks repair local clients only. A custom
/// publisher must inspect `diff_scope` rather than broadcast encoded JSON
/// unconditionally. A local worker may handle the callback; do not move a
/// `LocalNode` diff to another node for publication.
///
/// The callback runs synchronously on the presence actor, for both local
/// mutations (`track`/`update`/`untrack`/`untrack_all`, and the asynchronous
/// mutations the runtime issues for presence effects),
/// before the affected topics' read-model snapshots are published and
/// before the triggering call replies or the mutation is acknowledged.
/// Remote merges and replica availability changes publish the affected
/// snapshots before invoking the callback. If publication fails, the actor
/// stops without invoking the callback or notifying observers.
///
/// If the callback reads presence state through the same
/// `Presence` handle (`list`, `get_by_key`, `count`) for a topic this diff
/// changes, it observes the *previous* snapshot for a local mutation, and the
/// new snapshot for a remote merge or availability change. Read the entries
/// and counts you need
/// directly from the `Diff` argument (via
/// `diff_joins`/`diff_leaves`) instead of re-reading through `presence`
/// inside the callback.
///
/// Keep the callback fast and non-blocking. It runs on the actor process.
/// A slow or blocking callback delays a local mutation's read-model publish,
/// the reply to (or acknowledgement of) the mutating operation, and every
/// other message behind it in the actor's mailbox. Concurrent
/// `list`/`get_by_key`/`count` calls from other processes do not use the
/// mailbox and are not delayed. A socket with an active presence effect waits
/// for the callback. Callers of synchronous mutations also wait for their
/// replies. Enqueue a small message to an application-owned worker with a queue limit and
/// return. Do not make network calls or synchronously mutate the same presence
/// actor from this callback.
///
/// beryl catches and logs callback exceptions, exits, and throws. A callback
/// failure does not veto an otherwise successful local mutation or remote
/// merge: beryl still publishes the snapshot and replies or acknowledges.
/// beryl does not retry the callback, and it cannot roll back callback effects
/// that completed before the failure. Treat delivery as a notification, not
/// exactly-once application processing.
///
/// Presence queue snapshots and occupancy telemetry retain an admitted local
/// mutation while its callback runs. They do not impose a callback deadline,
/// apply to remote sync, or bound an application worker's mailbox.
pub fn with_on_diff(config: Config, callback: fn(Diff) -> Nil) -> Config {
  Config(..config, on_diff: Some(callback))
}

/// Returns the named actor `Subject` backing `presence`.
@internal
pub fn subject(presence: Presence) -> Subject(Message) {
  presence.subject
}

/// Build the supervised presence actor.
///
/// Add the returned child specification to your application's supervisor.
/// The returned handle is name-backed and works again after a supervised
/// restart. A restart resets the in-memory presence entries and tracking references.
///
/// ## Examples
///
/// ```gleam
/// import beryl/presence
/// import gleam/otp/static_supervisor
///
/// let #(presence_handle, presence_spec) =
///   presence.default_config("node_a")
///   |> presence.supervised
///
/// let assert Ok(_supervisor) =
///   static_supervisor.new(static_supervisor.OneForOne)
///   |> static_supervisor.add(presence_spec)
///   |> static_supervisor.start()
/// ```
pub fn supervised(
  config: Config,
) -> #(Presence, supervision.ChildSpecification(Subject(Message))) {
  let name = process.new_name("beryl_presence")
  #(
    from_name(name, config.call_timeout_ms),
    supervision.worker(fn() { start_named(config, name) }),
  )
}

/// Starts a standalone linked presence actor directly (primarily for tests).
@internal
pub fn start(config: Config) -> Result(Presence, actor.StartError) {
  let name = process.new_name("beryl_presence")
  start_named(config, name)
  |> result.map(fn(_started) { from_name(name, config.call_timeout_ms) })
}

/// Read mutation and reserved-cleanup accounting without waiting for the actor.
pub fn queue_snapshot(
  presence: Presence,
) -> Result(overload.Occupancy, overload.AdmissionError) {
  use queue <- result.try(lookup_queue(presence))
  work_queue.snapshot(queue)
}

fn from_name(name: process.Name(Message), call_timeout_ms: Int) -> Presence {
  Presence(
    origin: process.self(),
    subject: process.named_subject(name),
    read_name: name,
    call_timeout_ms: call_timeout_ms,
  )
}

fn start_named(
  config: Config,
  name: process.Name(Message),
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  build_presence(config, name)
  |> actor.named(name)
  |> actor.start
}

fn build_presence(
  config: Config,
  read_name: process.Name(Message),
) -> actor.Builder(ActorState, Message, Subject(Message)) {
  // Each actor start is a fresh CRDT incarnation. Reusing the bare replica
  // name after a restart would reset its clocks while peers still remember
  // the old ones: new joins would be silently filtered as already-seen,
  // and the previous incarnation's entries would resurrect via merges.
  // The library mints an identity that is unique per start and keeps the
  // configured name recoverable. Receiver-issued requests establish
  // incarnation freshness; the identity itself does not order actor starts.
  let crdt = state.new_incarnation(config.replica)

  actor.new_with_initialiser(5000, fn(named_subject) {
    // Created here, in the actor process itself, so the read model's
    // lifetime is tied to the actor: it is destroyed automatically if this
    // process stops or crashes, matching the "actor unavailable" failure
    // mode readers already get from a dead actor.
    let read_table = ffi_new_read_table(read_name)
    let subject = endpoint.publish(read_name)
    let timer_subject = subject
    let inbox =
      work_queue.new(
        config.queue_limits,
        overload.PresenceQueue,
        config.telemetry,
        fn() { process.send(subject, WorkAvailable) },
      )
    work_queue.name(inbox, read_name)
    schedule_work_recovery(timer_subject)
    let initial =
      ActorState(
        crdt: crdt,
        config: config,
        pubsub: None,
        self_subject: Some(subject),
        timer_subject: timer_subject,
        sync: None,
        references: dict.new(),
        owner_refs: dict.new(),
        session_refs: dict.new(),
        runtime_key_refs: dict.new(),
        runtime_owners: set.new(),
        read_table: read_table,
        inbox: inbox,
        observers: dict.new(),
        observer_topics: dict.new(),
        observer_monitors: dict.new(),
        projection: dict.new(),
      )

    case config.pubsub {
      Some(pubsub_config) -> {
        use pubsub_instance <- result.try(
          pubsub.start(pubsub_config)
          |> result.map_error(pubsub.describe_error),
        )
        // Subscribe to the well-known sync topic for replication
        let subscriber = pubsub.subscriber(pubsub_instance)
        use _ <- result.try(
          pubsub.join(subscriber, sync_topic)
          |> result.map_error(pubsub.describe_error),
        )
        let reply = process.new_subject()
        let initial =
          ActorState(
            ..initial,
            pubsub: Some(pubsub_instance),
            sync: Some(SyncState(
              reply: reply,
              requests: dict.new(),
              round: 0,
              owners: dict.new(),
            )),
          )
        let logger = internal.logger("beryl.presence")
        logger
        |> log.debug("Subscribed to PubSub sync topic", [
          #("topic", sync_topic),
          #("replica", config.replica),
        ])

        // Build selector: handle actor subject messages + PubSub sync messages
        let selector =
          process.new_selector()
          |> process.select(named_subject)
          |> process.select(subject)
          |> process.select_map(reply, RemoteSnapshot)
          |> process.select_monitors(RemoteReplicaDown)
          |> pubsub.selecting(subscriber, RemoteSync)

        process.send(timer_subject, BroadcastTick)
        schedule_retirement_tick(timer_subject)

        actor.initialised(initial)
        |> actor.selecting(selector)
        |> actor.returning(subject)
        |> Ok
      }
      None -> {
        actor.initialised(initial)
        |> actor.selecting(
          process.new_selector()
          |> process.select(named_subject)
          |> process.select(subject)
          |> process.select_monitors(RemoteReplicaDown),
        )
        |> actor.returning(subject)
        |> Ok
      }
    }
  })
  |> actor.on_message(handle_message)
}

/// Keep one outstanding request per member. Retry its reference until a reply arrives
/// so a slow peer need not finish within a single repair interval.
fn request_snapshots(
  actor_state: ActorState,
  pubsub_instance: Pubsub(SyncPayload),
) -> Result(ActorState, SyncServiceError) {
  use members <- result.try(
    pubsub.subscribers(pubsub_instance, sync_topic)
    |> result.map_error(SyncPubsubFailed),
  )
  let members =
    members
    |> list.filter(fn(member) { member != process.self() })
    |> set.from_list
  use actor_state <- result.try(
    reconcile_membership(actor_state, members)
    |> result.map_error(SyncReadPublicationFailed),
  )
  Ok(case actor_state.sync {
    None -> actor_state
    Some(sync) -> {
      let sync =
        SyncState(
          ..sync,
          requests: dict.filter(sync.requests, fn(member, _) {
            set.contains(members, member)
          }),
          round: sync.round + 1,
        )
      let sync =
        set.fold(members, sync, fn(sync, member) {
          request_snapshot(sync, pubsub_instance, member, True)
        })
      ActorState(..actor_state, sync: Some(sync))
    }
  })
}

fn defer_snapshot_round(
  actor_state: ActorState,
) -> Result(ActorState, ReadTableWriteError) {
  use actor_state <- result.try(reconcile_membership(actor_state, set.new()))
  Ok(case actor_state.sync {
    Some(sync) ->
      ActorState(
        ..actor_state,
        sync: Some(
          SyncState(..sync, requests: dict.new(), round: sync.round + 1),
        ),
      )
    None -> actor_state
  })
}

fn reconcile_membership(
  actor_state: ActorState,
  members: Set(process.Pid),
) -> Result(ActorState, ReadTableWriteError) {
  case actor_state.sync {
    None -> Ok(actor_state)
    Some(sync) ->
      dict.fold(sync.owners, Ok(actor_state), fn(outcome, base, owner) {
        use actor_state <- result.try(outcome)
        case set.contains(members, owner.pid) {
          True -> Ok(actor_state)
          False -> hide_replica(actor_state, base)
        }
      })
  }
}

fn hide_replica(
  actor_state: ActorState,
  base: String,
) -> Result(ActorState, ReadTableWriteError) {
  case actor_state.sync {
    None -> Ok(actor_state)
    Some(sync) ->
      case dict.get(sync.owners, base) {
        Error(Nil) | Ok(ReplicaOwner(_, _, Unavailable(_), _)) ->
          Ok(actor_state)
        Ok(ReplicaOwner(replica, pid, Available(monitor), round)) ->
          hide_available_replica(
            actor_state,
            sync,
            base,
            replica,
            pid,
            monitor,
            round,
          )
      }
  }
}

fn hide_available_replica(
  actor_state: ActorState,
  sync: SyncState,
  base: String,
  replica: String,
  pid: process.Pid,
  monitor: process.Monitor,
  round: Int,
) -> Result(ActorState, ReadTableWriteError) {
  let #(crdt, _diff) = state.replica_down(actor_state.crdt, replica)
  let hidden =
    ActorState(
      ..actor_state,
      sync: Some(
        SyncState(
          ..sync,
          requests: dict.delete(sync.requests, pid),
          owners: dict.insert(
            sync.owners,
            base,
            ReplicaOwner(replica, pid, Unavailable(monotonic_time_ms()), round),
          ),
        ),
      ),
    )
  use state <- result.try(commit_replication(hidden, crdt))
  process.demonitor_process(monitor)
  Ok(state)
}

fn handle_replica_down(
  actor_state: ActorState,
  down: process.Down,
) -> Result(ActorState, ReadTableWriteError) {
  case actor_state.sync, down {
    Some(sync), process.ProcessDown(monitor, pid, _) ->
      dict.fold(sync.owners, Ok(actor_state), fn(outcome, base, owner) {
        use actor_state <- result.try(outcome)
        case owner.pid == pid && owner.availability == Available(monitor) {
          True -> hide_replica(actor_state, base)
          False -> Ok(actor_state)
        }
      })
    None, _ | _, process.PortDown(_, _, _) -> Ok(actor_state)
  }
}

fn watch_replica(
  actor_state: ActorState,
  replica: String,
  pid: process.Pid,
  round: Int,
) -> ActorState {
  case actor_state.sync {
    None -> actor_state
    Some(sync) -> {
      let base = state.base_replica(replica)
      let previous = dict.get(sync.owners, base)
      let monitor = case previous {
        Ok(ReplicaOwner(_, old_pid, Available(monitor), _)) if old_pid == pid ->
          monitor
        Ok(ReplicaOwner(_, _, Available(monitor), _)) -> {
          process.demonitor_process(monitor)
          process.monitor(pid)
        }
        Ok(ReplicaOwner(_, _, Unavailable(_), _)) | Error(Nil) ->
          process.monitor(pid)
      }
      let requests = case previous {
        Ok(previous) if previous.pid != pid ->
          dict.delete(sync.requests, previous.pid)
        Ok(_) | Error(Nil) -> sync.requests
      }
      ActorState(
        ..actor_state,
        sync: Some(
          SyncState(
            ..sync,
            requests: requests,
            owners: dict.insert(
              sync.owners,
              base,
              ReplicaOwner(replica, pid, Available(monitor), round),
            ),
          ),
        ),
      )
    }
  }
}

fn schedule_retirement_tick(subject: Subject(Message)) -> Nil {
  let _timer =
    process.send_after(subject, retirement_check_interval_ms, RetirementTick)
  Nil
}

fn retire_unavailable(
  actor_state: ActorState,
) -> Result(ActorState, SyncServiceError) {
  use members <- result.try(
    case actor_state.pubsub {
      Some(pubsub_instance) -> pubsub.subscribers(pubsub_instance, sync_topic)
      None -> Ok([])
    }
    |> result.map_error(SyncPubsubFailed),
  )
  let members = set.from_list(members)
  use actor_state <- result.try(
    reconcile_membership(actor_state, members)
    |> result.map_error(SyncReadPublicationFailed),
  )
  Ok(retire_replicas(actor_state, members))
}

fn retire_replicas(
  actor_state: ActorState,
  members: Set(process.Pid),
) -> ActorState {
  case actor_state.sync {
    None -> actor_state
    Some(sync) -> {
      let now = monotonic_time_ms()
      let sync =
        SyncState(
          ..sync,
          requests: dict.filter(sync.requests, fn(pid, pending) {
            set.contains(members, pid)
            || now - pending.requested_at < replica_retention_ms
          }),
        )
      let actor_state = ActorState(..actor_state, sync: Some(sync))
      let retired =
        dict.filter(sync.owners, fn(_base, owner) {
          case owner.availability {
            Available(_) -> False
            Unavailable(since) -> now - since >= replica_retention_ms
          }
        })
      use <- bool.guard(when: dict.is_empty(retired), return: actor_state)
      let crdt =
        dict.fold(retired, actor_state.crdt, fn(crdt, _base, owner) {
          compact_replica(crdt, owner.replica)
        })
      let owners =
        dict.fold(retired, sync.owners, fn(owners, base, _) {
          dict.delete(owners, base)
        })
      // Dropping a base's freshness record is safe only after revoking every
      // pre-compaction reply, including requests to unconfirmed old owners.
      ActorState(
        ..actor_state,
        crdt: crdt,
        sync: Some(SyncState(..sync, owners: owners, requests: dict.new())),
      )
    }
  }
}

fn request_snapshot(
  sync: SyncState,
  pubsub_instance: Pubsub(SyncPayload),
  member: process.Pid,
  request_back: Bool,
) -> SyncState {
  let round = sync.round + 1
  let pending =
    dict.get(sync.requests, member)
    |> result.lazy_unwrap(fn() {
      PendingSync(reference.new(), round, monotonic_time_ms())
    })
  pubsub.send_to(
    pubsub_instance,
    member,
    sync_topic,
    sync_event,
    SyncPayload(
      version: 2,
      request: pending.request,
      reply: sync.reply,
      request_back: request_back,
    ),
  )
  SyncState(
    ..sync,
    requests: dict.insert(sync.requests, member, pending),
    round: round,
  )
}

/// Schedule the next broadcast tick if the interval is positive
fn schedule_broadcast_tick(subject: Subject(Message), interval_ms: Int) -> Nil {
  use <- bool.guard(when: interval_ms <= 0, return: Nil)
  let _timer = process.send_after(subject, interval_ms, BroadcastTick)
  Nil
}

/// Generate a unique, opaque tracking reference for a presence.
///
/// Uses 16 bytes of cryptographically strong randomness (base16-encoded), which
/// makes collisions between references negligibly unlikely and keeps them unguessable.
fn generate_ref() -> String {
  crypto.strong_random_bytes(16)
  |> bit_array.base16_encode()
}

fn compact_replica(crdt: State, replica: String) -> State {
  let #(crdt, _diff) = state.replica_down(crdt, replica)
  state.remove_down_replica(crdt, replica)
}

/// Reduce a state to the data its own replica owns.
///
/// beryl replicates one full state per owner. The dependency's lifecycle API
/// keeps a high-water clock for every replica it removes, which is correct for
/// local state but wrong to relay: a receiver that adopted a peer's clocks for
/// a third replica would treat that replica's later entries as already seen.
@external(erlang, "beryl_presence_state_ffi", "owner_snapshot")
fn owner_snapshot(crdt: State) -> State

/// Restore only an accepted full owner's values after merging its history.
///
/// Upstream merge suppresses tags covered by retirement watermarks. Keep those
/// watermarks and all local liveness, but let a fresh authoritative reply
/// restore unchanged entries. Never call this for stale replies or relayed data.
@external(erlang, "beryl_presence_state_ffi", "restore_owner_values")
fn restore_owner_values(crdt: State, snapshot: State) -> State

/// Merge the server-generated tracking reference into the tracked metadata as
/// `phx_ref`, matching Phoenix behaviour. Phoenix client `Presence` helpers
/// identify individual metas by `phx_ref` when applying diffs; without it a
/// single leave would remove every metadata stored under the same key. Any
/// client-supplied `phx_ref` is replaced. Non-object metas are stored
/// unchanged (Phoenix requires object metas for its Presence helpers).
fn meta_with_phx_ref(
  metadata: json.Json,
  reference: String,
) -> Result(json.Json, Nil) {
  use normalized <- result.try(normalize_metadata(
    json.to_string(metadata),
    reference,
  ))
  case normalized {
    None -> Ok(metadata)
    Some(object) -> Ok(object)
  }
}

// Json is encoded iodata on BEAM, not a decoded map. Parsing and canonical
// re-encoding are necessary; the native helper avoids rebuilding a Gleam Dict
// and dynamically decoding every field again. None preserves the exact original
// non-object Json, without imposing the object-field depth limit on it.
@external(erlang, "beryl_presence_metadata_ffi", "normalize")
fn normalize_metadata(
  encoded: String,
  reference: String,
) -> Result(Option(json.Json), Nil)

/// Track a presence in a topic.
///
/// `session_id` identifies the session, such as a socket, that owns this
/// presence. `untrack_all` matches this value when the session disconnects.
///
/// Returns a server-generated tracking reference. It is an opaque, unique handle for
/// this presence. Pass it to `untrack` to remove this entry. The reference is not
/// the session ID. The presence actor creates it, and it is meaningful only
/// to that actor. The reference is also merged into object metas as `phx_ref` for
/// Phoenix client compatibility.
///
/// Returns `TrackRequestFailed` with `RequestInvalidTimeout`, `AdmissionRejected`,
/// `OwnerUnavailable`, or `RequestTimedOut`. See **Mutation errors** on `Presence` for details.
/// The timeout is 5 seconds by default. A timeout cancels pending work, but a
/// running mutation may still complete.
///
/// `TrackInvalidCrdtState` means the CRDT local-clock lookup failed; no entry,
/// diff, or read-model change was made.
/// `TrackInvalidMetadata` means an object field exceeds 64 nested containers.
/// The mutation is rejected before publishing any entry or diff.
///
/// ## Examples
///
/// ```gleam
/// import beryl/presence
/// import gleam/json
///
/// let assert Ok(ref) =
///   presence.track(
///     presence_handle,
///     "room:lobby",
///     "user:42",
///     "session-1",
///     json.object([#("status", json.string("online"))]),
///   )
/// ```
pub fn track(
  presence: Presence,
  topic: String,
  key: String,
  session_id: String,
  metadata: json.Json,
) -> Result(String, PresenceTrackError) {
  call(presence, fn(reply) { Track(topic, key, session_id, metadata, reply) })
  |> result.map_error(TrackRequestFailed)
  |> result.flatten
}

/// Replace the metadata of a presence created by `track`.
///
/// One diff contains the old reference's leave and the new reference's join. Subscribers
/// do not observe an intermediate state without the presence key. Other
/// tracked references for the same key do not change.
///
/// Returns the replacement reference, which must be used for subsequent `update`
/// or `untrack` calls. Returns `Error(UnknownReference(reference))` when `reference` is
/// unknown, already removed, or belongs to the internal runtime.
///
/// `RequestFailed` wraps `RequestInvalidTimeout`, `AdmissionRejected`, `OwnerUnavailable`, or
/// `RequestTimedOut`. See **Mutation errors** on `Presence` for details.
/// A timeout cancels pending work, but a running mutation may still complete.
/// `UpdateInvalidCrdtState` means the CRDT local-clock lookup failed. The old
/// entry and reference remain unchanged, and no diff is emitted.
/// `UpdateInvalidMetadata` means an object field exceeds 64 nested containers.
/// The old entry and reference remain unchanged, and no diff is emitted.
///
/// ## Examples
///
/// ```gleam
/// import beryl/presence
/// import gleam/json
///
/// let assert Ok(_updated_ref) =
///   presence.update(
///     presence_handle,
///     ref,
///     json.object([#("status", json.string("away"))]),
///   )
/// ```
pub fn update(
  presence: Presence,
  reference: String,
  metadata: json.Json,
) -> Result(String, PresenceUpdateError) {
  call(presence, fn(reply) { Update(reference, metadata, reply) })
  |> result.map_error(RequestFailed)
  |> result.flatten
}

/// Untrack a specific presence using the reference returned by `track`.
///
/// Only entries created by public `track` or `update` can be removed here.
/// An unknown, already-removed, or runtime-owned reference is a no-op that returns
/// `Ok(Nil)`. Use runtime presence effects to remove runtime-owned entries.
///
/// Returns `RequestInvalidTimeout`, `AdmissionRejected`, `OwnerUnavailable`, or `RequestTimedOut`
/// directly. See **Mutation errors** on `Presence` for details.
/// A timeout cancels pending work, but a running mutation may still complete.
pub fn untrack(
  presence: Presence,
  reference: String,
) -> Result(Nil, overload.CallError) {
  call(presence, fn(reply) { Untrack(reference, reply) })
}

/// Untrack all presences locally tracked for a session, such as when a socket
/// disconnects.
///
/// Replicated entries owned by another presence actor are not removed, even
/// when they use the same session ID.
///
/// Returns `RequestInvalidTimeout`, `AdmissionRejected`, `OwnerUnavailable`, or `RequestTimedOut`
/// directly. See **Mutation errors** on `Presence` for details.
/// A timeout cancels pending work, but a running mutation may still complete.
pub fn untrack_all(
  presence: Presence,
  session_id: String,
) -> Result(Nil, overload.CallError) {
  call(presence, fn(reply) { UntrackAll(session_id, reply) })
}

// ── Asynchronous mutation protocol (package-internal) ───────────────────────
//
// The runtime interprets presence effects from its single actor turn and
// must never block that actor on a `process.call`. These functions send the
// mutation and return immediately; the presence actor replies with a
// `MutationAck` to `reply` once the CRDT *and* the ETS read-model snapshot
// for every touched topic have been updated. They share the exact mutation
// logic used by the synchronous `track`/`untrack` above, so both entry
// points produce identical CRDT state, diffs, and read-model publications.

/// Track a presence asynchronously. The new entry supersedes, atomically in
/// the same actor turn, both `replace` (a runtime reference from a previous track
/// of this key, when the caller still knows it) and any other runtime-owned
/// reference for the same `(session_id, topic, key)`. Public synchronous references for
/// that tuple remain independent. The owner is monitored and all its runtime
/// references are removed after it exits. The acknowledgement carries the generated
/// reference and the stored metadata.
@internal
pub fn track_async(
  presence presence: Presence,
  topic topic: String,
  key key: String,
  session_id session_id: String,
  metadata metadata: json.Json,
  replace replace: Option(String),
  owner owner: process.Pid,
  tag tag: String,
  operation_id operation_id: Int,
  reply reply: Subject(MutationAck),
) -> Result(Nil, overload.AdmissionError) {
  use queue <- result.try(lookup_queue(presence))
  work_queue.publish_with_cleanup(
    queue,
    owner,
    TrackAsync(
      topic: topic,
      key: key,
      session_id: session_id,
      metadata: metadata,
      replace: replace,
      owner: owner,
      tag: tag,
      operation_id: operation_id,
      reply: reply,
    ),
    UntrackRuntimeOwner(owner),
  )
  |> result.map(fn(_) { Nil })
}

/// Untrack a batch of references asynchronously. Unknown or already-removed references
/// are skipped; the whole batch is one actor turn, one `on_diff`, and one
/// read-model publication per touched topic.
@internal
pub fn untrack_async(
  presence presence: Presence,
  references references: List(String),
  tag tag: String,
  operation_id operation_id: Int,
  reply reply: Subject(MutationAck),
) -> Result(Nil, overload.AdmissionError) {
  use queue <- result.try(lookup_queue(presence))
  work_queue.send(
    queue,
    UntrackAsync(
      references: references,
      tag: tag,
      operation_id: operation_id,
      reply: reply,
    ),
  )
}

/// Sweep every presence a socket owner still holds, without
/// acknowledgement. Used while the runtime is shutting down, when it can no
/// longer wait. Public references and replacement socket owners are untouched.
@internal
pub fn untrack_runtime_owner_async(
  presence: Presence,
  owner: process.Pid,
) -> Nil {
  let result = {
    use queue <- result.try(lookup_queue(presence))
    work_queue.activate_cleanup(queue, owner)
  }
  case result {
    Ok(Nil) -> Nil
    Error(error) ->
      log.warn(
        internal.logger("beryl.presence"),
        "Presence cleanup owner unavailable",
        [
          #("reason", overload.describe(error)),
        ],
      )
  }
}

/// Whether the presence actor is still running.
///
/// The asynchronous protocol above cannot detect a dead actor (a send to a
/// dead process is silently dropped), so callers probe first rather than
/// waiting out an acknowledgement that can never arrive.
@internal
pub fn is_running(presence: Presence) -> Bool {
  use <- bool.guard(
    when: !pubsub_native.is_local_pid(presence.origin),
    return: False,
  )
  case process.subject_owner(presence.subject) {
    Ok(pid) -> process.is_alive(pid)
    Error(Nil) -> False
  }
}

/// List all presences for a topic.
///
/// This function reads the actor-owned read model directly. The read model is
/// an ETS snapshot created after each mutation, merge, or prune. This function
/// does not wait on the actor mailbox. See the module's **Read consistency**
/// section for ordering guarantees.
///
/// Returns `Error(Nil)` when the presence read model is unavailable. This can
/// occur when the presence actor is not running or when this handle is used
/// from a process on another BEAM node than the one it was started on (see
/// the node affinity note on `Presence`).
///
/// ## Examples
///
/// ```gleam
/// import beryl/presence
/// import beryl/presence/wire as presence_wire
///
/// let assert Ok(entries) = presence.list(presence_handle, "room:lobby")
/// let _payload = presence_wire.encode_state(entries)
/// ```
pub fn list(
  presence: Presence,
  topic: String,
) -> Result(List(PresenceEntry), Nil) {
  read_entries(presence, topic)
}

/// Get presences for a specific key within a topic.
///
/// This function reads the actor-owned read model directly. The read model is
/// an ETS snapshot created after each mutation, merge, or prune. This function
/// does not wait on the actor mailbox. See the module's **Read consistency**
/// section for ordering guarantees.
///
/// Returns `Error(Nil)` when the presence read model is unavailable. This can
/// occur when the presence actor is not running or when this handle is used
/// from a process on another BEAM node than the one it was started on (see
/// the node affinity note on `Presence`).
pub fn get_by_key(
  presence: Presence,
  topic: String,
  key: String,
) -> Result(List(#(String, json.Json)), Nil) {
  read_entries(presence, topic)
  |> result.map(fn(entries) {
    entries
    |> list.filter(fn(entry) { entry.key == key })
    |> list.map(fn(entry) { #(entry.session_id, entry.metadata) })
  })
}

/// Count presences in a topic.
///
/// This is equivalent to `list(presence, topic) |> list.length`, but O(1). It
/// reads the materialized count directly from the read model via
/// `ets:lookup_element/4` instead of building (and copying) the entry list
/// just to measure it.
///
/// This function reads the actor-owned read model directly. The read model is
/// an ETS snapshot created after each mutation, merge, or prune. This function
/// does not wait on the actor mailbox. See the module's **Read consistency**
/// section for ordering guarantees.
///
/// Returns `Error(Nil)` when the presence read model is unavailable. This can
/// occur when the presence actor is not running or when this handle is used
/// from a process on another BEAM node than the one it was started on (see
/// the node affinity note on `Presence`).
pub fn count(presence: Presence, topic: String) -> Result(Int, Nil) {
  use <- bool.guard(
    when: !pubsub_native.is_local_pid(presence.origin),
    return: internal.result_error(Nil),
  )
  case ffi_get_count(presence.read_name, topic) {
    CountFound(count) -> Ok(count)
    CountTableGone -> Error(Nil)
  }
}

// ── Actor loop ──────────────────────────────────────────────────────────────

fn lookup_queue(
  presence: Presence,
) -> Result(work_queue.Queue(Message), overload.AdmissionError) {
  use <- bool.guard(
    when: !pubsub_native.is_local_pid(presence.origin),
    return: internal.result_error(overload.Unavailable),
  )
  work_queue.lookup(presence.read_name)
}

fn call(
  presence: Presence,
  request: fn(fn(reply) -> Nil) -> Message,
) -> Result(reply, overload.CallError) {
  use <- bool.guard(
    when: presence.call_timeout_ms <= 0
      || presence.call_timeout_ms > 4_294_967_295,
    return: internal.result_error(overload.RequestInvalidTimeout(
      presence.call_timeout_ms,
    )),
  )
  use queue <- result.try(
    lookup_queue(presence)
    |> result.map_error(overload.AdmissionRejected),
  )
  work_queue.call(queue, presence.call_timeout_ms, request)
}

fn schedule_work_recovery(subject: Subject(Message)) -> Nil {
  let _timer = process.send_after(subject, 100, WorkRecoveryTick)
  Nil
}

fn handle_available_work(state: ActorState) -> actor.Next(ActorState, Message) {
  case work_queue.take(state.inbox) {
    Error(work_queue.Empty) -> actor.continue(state)
    Error(work_queue.Yielded) -> {
      case state.self_subject {
        Some(subject) -> process.send(subject, WorkAvailable)
        None -> Nil
      }
      actor.continue(state)
    }
    Ok(#(reservation, message)) -> {
      case state.self_subject {
        Some(subject) -> process.send(subject, WorkAvailable)
        None -> Nil
      }
      let next = handle_message(state, message)
      work_queue.release(state.inbox, reservation)
      next
    }
  }
}

fn handle_message(
  actor_state: ActorState,
  message: Message,
) -> actor.Next(ActorState, Message) {
  let logger = internal.logger("beryl.presence")
  case message {
    WorkAvailable -> handle_available_work(actor_state)
    WorkRecoveryTick -> {
      schedule_work_recovery(actor_state.timer_subject)
      handle_available_work(actor_state)
    }
    Observe(id, owner, worker, topic, events, failures, failure) -> {
      case owner == process.self() {
        False -> {
          process.send(failures, failure)
          actor.continue(actor_state)
        }
        True ->
          actor.continue(register_observer(
            actor_state,
            id,
            worker,
            topic,
            events,
            failures,
            failure,
          ))
      }
    }
    ObserverCredit(id, sequence) ->
      actor.continue(observer_credit(actor_state, id, sequence))
    Unobserve(id) -> actor.continue(remove_observer(actor_state, id))
    Track(topic, key, session_id, metadata, reply) -> {
      use #(new_state, reference, _metadata) <- continue_with_track(
        actor_state,
        do_track(
          actor_state,
          topic,
          key,
          session_id,
          metadata,
          SupersedeNothing,
        ),
        fn(reason) {
          reply(
            Error(case reason {
              InvalidMetadata(_) -> TrackInvalidMetadata
              InvalidCrdtState(_) -> TrackInvalidCrdtState
            }),
          )
        },
      )
      log_tracked(logger, topic, key, session_id, reference)
      // The read model was published inside `do_track`, before this reply,
      // so a `track(); list()` caller always observes the entry it just
      // tracked.
      reply(Ok(reference))
      actor.continue(new_state)
    }

    Update(reference, metadata, reply) ->
      handle_update(actor_state, reference, metadata, reply, logger)

    TrackAsync(
      topic,
      key,
      session_id,
      metadata,
      replace,
      owner,
      tag,
      operation_id,
      reply,
    ) ->
      case process.is_alive(owner) {
        False ->
          handle_dead_track_owner(
            actor_state,
            owner,
            tag,
            operation_id,
            reply,
            logger,
          )
        True -> {
          // A rejected mutation still owns its reserved cleanup capacity.
          let actor_state = monitor_runtime_owner(actor_state, owner)
          use #(new_state, reference, stored_metadata) <- continue_with_track(
            actor_state,
            do_track(
              actor_state,
              topic,
              key,
              session_id,
              metadata,
              SupersedeSameKey(explicit: replace, owner: owner),
            ),
            fn(_reason) {
              process.send(
                reply,
                MutationAck(tag, operation_id, TrackFailed(replace)),
              )
            },
          )
          log_tracked(logger, topic, key, session_id, reference)
          process.send(
            reply,
            MutationAck(tag, operation_id, Tracked(reference, stored_metadata)),
          )
          actor.continue(new_state)
        }
      }

    Untrack(reference, reply) -> {
      let references = case dict.get(actor_state.references, reference) {
        Ok(TrackedPresence(_, _, _, _, _, PublicOwner)) -> [reference]
        Ok(TrackedPresence(_, _, _, _, _, RuntimeOwner(_))) | Error(Nil) -> []
      }
      case do_untrack_refs(actor_state, references) {
        Ok(new_state) -> {
          reply(Nil)
          actor.continue(new_state)
        }
        Error(ReadTableUnavailable) -> actor.stop()
      }
    }

    UntrackAsync(references, tag, operation_id, reply) -> {
      case do_untrack_refs(actor_state, references) {
        Ok(new_state) -> {
          process.send(reply, MutationAck(tag, operation_id, Untracked))
          actor.continue(new_state)
        }
        Error(ReadTableUnavailable) -> actor.stop()
      }
    }

    UntrackAll(session_id, reply) -> {
      case do_untrack_all(actor_state, session_id) {
        Ok(new_state) -> {
          reply(Nil)
          actor.continue(new_state)
        }
        Error(ReadTableUnavailable) -> actor.stop()
      }
    }

    UntrackRuntimeOwner(owner) ->
      case do_untrack_runtime_owner(actor_state, owner) {
        Ok(state) ->
          actor.continue(
            ActorState(
              ..state,
              runtime_owners: set.delete(state.runtime_owners, owner),
            ),
          )
        Error(ReadTableUnavailable) -> actor.stop()
      }

    BroadcastTick -> {
      case actor_state.pubsub {
        Some(pubsub_instance) -> {
          let new_state = request_snapshots(actor_state, pubsub_instance)
          schedule_broadcast_tick(
            actor_state.timer_subject,
            actor_state.config.broadcast_interval_ms,
          )
          continue_pubsub(new_state, actor_state, defer_snapshot_round)
        }
        None -> actor.continue(actor_state)
      }
    }

    RemoteSync(pubsub_message) -> {
      // Only process presence sync messages on the expected topic/event
      case
        pubsub_message.topic == sync_topic && pubsub_message.event == sync_event
      {
        False -> actor.continue(actor_state)
        True -> handle_sync_payload(actor_state, pubsub_message)
      }
    }

    RemoteSnapshot(reply) -> handle_snapshot(actor_state, reply)
    RemoteReplicaDown(process.PortDown(..)) -> actor.continue(actor_state)
    RemoteReplicaDown(process.ProcessDown(monitor:, ..) as down) -> {
      let actor_state = case dict.get(actor_state.observer_monitors, monitor) {
        Ok(id) -> remove_observer(actor_state, id)
        Error(Nil) -> actor_state
      }
      case handle_replica_down(actor_state, down) {
        Ok(state) -> actor.continue(state)
        Error(ReadTableUnavailable) -> actor.stop()
      }
    }
    RetirementTick -> {
      schedule_retirement_tick(actor_state.timer_subject)
      continue_pubsub(retire_unavailable(actor_state), actor_state, fn(state) {
        state
        |> reconcile_membership(set.new())
        |> result.map(fn(state) { retire_replicas(state, set.new()) })
      })
    }
  }
}

fn handle_update(
  actor_state: ActorState,
  reference: String,
  metadata: json.Json,
  reply: fn(Result(String, PresenceUpdateError)) -> Nil,
  logger: log.Logger,
) -> actor.Next(ActorState, Message) {
  case dict.get(actor_state.references, reference) {
    Ok(TrackedPresence(topic, key, session_id, _, _, PublicOwner)) -> {
      use #(new_state, new_ref, _metadata) <- continue_with_track(
        actor_state,
        do_track(
          actor_state,
          topic,
          key,
          session_id,
          metadata,
          SupersedePublicRef(reference),
        ),
        fn(reason) {
          reply(
            Error(case reason {
              InvalidMetadata(_) -> UpdateInvalidMetadata
              InvalidCrdtState(_) -> UpdateInvalidCrdtState
            }),
          )
        },
      )
      log_tracked(logger, topic, key, session_id, new_ref)
      reply(Ok(new_ref))
      actor.continue(new_state)
    }
    Ok(TrackedPresence(_, _, _, _, _, RuntimeOwner(_))) | Error(Nil) -> {
      reply(Error(UnknownReference(reference)))
      actor.continue(actor_state)
    }
  }
}

fn handle_dead_track_owner(
  actor_state: ActorState,
  owner: process.Pid,
  tag: String,
  operation_id: Int,
  reply: Subject(MutationAck),
  logger: log.Logger,
) -> actor.Next(ActorState, Message) {
  let cleanup = case work_queue.activate_cleanup(actor_state.inbox, owner) {
    Ok(Nil) -> Ok(actor_state)
    Error(error) -> {
      log.warn(logger, "Presence cleanup activation failed", [
        #("reason", overload.describe(error)),
      ])
      // This actor owns the state, so direct cleanup is the safe fallback
      // when its queue cannot schedule the obligation.
      do_untrack_runtime_owner(actor_state, owner)
    }
  }
  case cleanup {
    Ok(actor_state) -> {
      process.send(reply, MutationAck(tag, operation_id, Untracked))
      actor.continue(actor_state)
    }
    Error(ReadTableUnavailable) -> actor.stop()
  }
}

type TrackRejection {
  InvalidMetadata(Nil)
  InvalidCrdtState(Nil)
}

type TrackMutationError {
  Rejected(TrackRejection)
  PublicationFailed(ReadTableWriteError)
}

fn continue_with_track(
  actor_state: ActorState,
  tracked: Result(value, TrackMutationError),
  failed: fn(TrackRejection) -> Nil,
  next: fn(value) -> actor.Next(ActorState, Message),
) -> actor.Next(ActorState, Message) {
  case tracked {
    Ok(value) -> next(value)
    Error(Rejected(reason)) -> {
      failed(reason)
      actor.continue(actor_state)
    }
    Error(PublicationFailed(_)) -> actor.stop()
  }
}

fn monitor_runtime_owner(
  actor_state: ActorState,
  owner: process.Pid,
) -> ActorState {
  use <- bool.guard(
    when: set.contains(actor_state.runtime_owners, owner),
    return: actor_state,
  )
  let inbox = actor_state.inbox
  let presence_actor = process.self()
  let _watcher =
    process.spawn_unlinked(fn() {
      let owner_monitor = process.monitor(owner)
      let presence_monitor = process.monitor(presence_actor)
      let exited =
        process.new_selector()
        |> process.select_specific_monitor(owner_monitor, fn(_) {
          RuntimeOwnerExited
        })
        |> process.select_specific_monitor(presence_monitor, fn(_) {
          PresenceExited
        })
        |> process.selector_receive_forever
      case exited {
        RuntimeOwnerExited -> {
          // The obligation was reserved with the track, so saturation cannot
          // prevent cleanup or add an unaccounted message to the actor mailbox.
          case work_queue.activate_cleanup(inbox, owner) {
            Ok(Nil) | Error(overload.Unavailable) -> Nil
            Error(error) ->
              log.warn(
                internal.logger("beryl.presence"),
                "Presence owner cleanup failed",
                [#("reason", overload.describe(error))],
              )
          }
        }
        PresenceExited -> Nil
      }
    })
  ActorState(
    ..actor_state,
    runtime_owners: set.insert(actor_state.runtime_owners, owner),
  )
}

fn log_tracked(
  logger: log.Logger,
  topic: String,
  key: String,
  session_id: String,
  reference: String,
) -> Nil {
  logger
  |> log.debug("Presence tracked", [
    #("topic", topic),
    #("key", key),
    #("session_id", session_id),
    #("ref", reference),
  ])
}

// ── Shared mutation core ────────────────────────────────────────────────────
//
// Every mutation entry point (synchronous call or asynchronous message)
// funnels through these functions, so the CRDT update, the `on_diff`
// invocation, and the read-model publication happen in exactly one order:
// mutate, invoke `on_diff`, publish every touched topic, and only then
// reply/acknowledge.
//
// Ref selection visits only the indexed owner, session, or logical key's
// members. Read-model publication visits only the affected topic projection.

/// The result of removing a batch of references from the CRDT.
type RemovedRefs {
  RemovedRefs(
    actor_state: ActorState,
    /// Entries actually removed, grouped by topic — the leave side of the
    /// diff, captured before each removal so metas are the stored ones.
    leaves: Dict(String, List(PresenceEntry)),
    /// Topics touched by the removals (with duplicates).
    topics: List(String),
  )
}

@external(erlang, "beryl_presence_state_ffi", "remove_tag")
fn remove_tag(crdt: State, tag: state.Tag) -> #(State, Bool)

fn remove_refs(actor_state: ActorState, removing: List(String)) -> RemovedRefs {
  let removed =
    list.fold(
      removing,
      RemovedRefs(actor_state: actor_state, leaves: dict.new(), topics: []),
      fn(removed_refs, reference) {
        case dict.get(removed_refs.actor_state.references, reference) {
          Error(Nil) -> removed_refs
          Ok(
            TrackedPresence(topic, key, session_id, metadata, tag, _) as tracked,
          ) -> {
            let #(crdt, removed) =
              remove_tag(removed_refs.actor_state.crdt, tag)
            let existing =
              dict.get(removed_refs.leaves, topic)
              |> result.unwrap([])
            RemovedRefs(
              actor_state: ActorState(
                ..delete_ref(removed_refs.actor_state, reference, tracked),
                crdt: crdt,
              ),
              leaves: case removed {
                False -> removed_refs.leaves
                True ->
                  dict.insert(removed_refs.leaves, topic, [
                    PresenceEntry(
                      session_id: session_id,
                      key: key,
                      metadata: metadata,
                    ),
                    ..existing
                  ])
              },
              topics: case removed {
                True -> [topic, ..removed_refs.topics]
                False -> removed_refs.topics
              },
            )
          }
        }
      },
    )
  RemovedRefs(
    ..removed,
    leaves: dict.map_values(removed.leaves, fn(_topic, entries) {
      list.reverse(entries)
    }),
  )
}

fn insert_index_ref(
  index: Dict(key, Set(String)),
  key: key,
  reference: String,
) -> Dict(key, Set(String)) {
  let references =
    dict.get(index, key) |> result.unwrap(set.new()) |> set.insert(reference)
  dict.insert(index, key, references)
}

fn delete_index_ref(
  index: Dict(key, Set(String)),
  key: key,
  reference: String,
) -> Dict(key, Set(String)) {
  case dict.get(index, key) {
    Error(Nil) -> index
    Ok(references) -> {
      let references = set.delete(references, reference)
      case set.size(references) {
        0 -> dict.delete(index, key)
        _ -> dict.insert(index, key, references)
      }
    }
  }
}

fn insert_ref(
  actor_state: ActorState,
  reference: String,
  tracked: TrackedPresence,
) -> ActorState {
  let actor_state =
    ActorState(
      ..actor_state,
      references: dict.insert(actor_state.references, reference, tracked),
      session_refs: insert_index_ref(
        actor_state.session_refs,
        tracked.session_id,
        reference,
      ),
    )
  case tracked.owner {
    PublicOwner -> actor_state
    RuntimeOwner(owner) ->
      ActorState(
        ..actor_state,
        owner_refs: insert_index_ref(actor_state.owner_refs, owner, reference),
        runtime_key_refs: insert_index_ref(
          actor_state.runtime_key_refs,
          #(tracked.topic, tracked.key, tracked.session_id),
          reference,
        ),
      )
  }
}

fn delete_ref(
  actor_state: ActorState,
  reference: String,
  tracked: TrackedPresence,
) -> ActorState {
  let actor_state =
    ActorState(
      ..actor_state,
      references: dict.delete(actor_state.references, reference),
      session_refs: delete_index_ref(
        actor_state.session_refs,
        tracked.session_id,
        reference,
      ),
    )
  // A missing CRDT tag still owns index memberships until its reference is removed.
  case tracked.owner {
    PublicOwner -> actor_state
    RuntimeOwner(owner) ->
      ActorState(
        ..actor_state,
        owner_refs: delete_index_ref(actor_state.owner_refs, owner, reference),
        runtime_key_refs: delete_index_ref(
          actor_state.runtime_key_refs,
          #(tracked.topic, tracked.key, tracked.session_id),
          reference,
        ),
      )
  }
}

/// Which references a track supersedes in its own turn.
type Supersede {
  /// The public synchronous `track`: supersede nothing. Callers of the
  /// public API own their references and remove them explicitly with `untrack`,
  /// and several references for one key (each with its own `phx_ref` metadata) is a
  /// meaningful, supported case there.
  SupersedeNothing
  /// The public synchronous `update`: supersede exactly the reference supplied by
  /// its owner, leaving every other public reference for the same key unchanged.
  SupersedePublicRef(String)
  /// The runtime's asynchronous track: supersede `explicit` (the previous
  /// runtime reference, when the caller still knows it) and every other
  /// runtime-owned reference this actor holds for the same `(session_id, topic, key)`.
  ///
  /// The sweep is what keeps runtime-owned presence single-valued when the
  /// caller has lost a reference — an operation it timed out on and gave up,
  /// whose acknowledgement is still in flight. Public references are deliberately
  /// excluded: exact tag removal keeps their independently owned entries
  /// safe from runtime replacement and compensation.
  SupersedeSameKey(explicit: Option(String), owner: process.Pid)
}

/// The references a track must remove before joining: none for the public API,
/// and for the runtime the explicit replacement plus every runtime-owned reference
/// still held for the same logical `(session_id, topic, key)`, deduplicated.
fn superseded_refs(
  actor_state: ActorState,
  topic: String,
  key: String,
  session_id: String,
  supersede: Supersede,
) -> List(String) {
  case supersede {
    SupersedeNothing -> []
    SupersedePublicRef(reference) -> [reference]
    SupersedeSameKey(explicit:, owner: _) -> {
      let same_key =
        dict.get(actor_state.runtime_key_refs, #(topic, key, session_id))
        |> result.unwrap(set.new())
      case explicit {
        // An explicit reference the map no longer holds is kept in the list and
        // skipped by `remove_refs`; dropping it here would be equivalent.
        Some(old_ref) -> set.insert(same_key, old_ref) |> set.to_list
        None -> set.to_list(same_key)
      }
    }
  }
}

/// Track one key, superseding previous references for it (see `Supersede`) in the
/// same turn. Returns the new actor state, the generated reference, and the metadata
/// as stored (the caller's metadata with `phx_ref` merged in). Returns an error
/// if the CRDT does not expose the local clock that `state.join` must create.
fn do_track(
  actor_state: ActorState,
  topic: String,
  key: String,
  session_id: String,
  metadata: json.Json,
  supersede: Supersede,
) -> Result(#(ActorState, String, json.Json), TrackMutationError) {
  let reference = generate_ref()
  use stored_metadata <- result.try(
    meta_with_phx_ref(metadata, reference)
    |> result.map_error(fn(error) { Rejected(InvalidMetadata(error)) }),
  )
  // Superseding removes the old entries and adds the new one before
  // anything is published, so the topic's snapshot moves straight from the
  // old metadata to the new one — never through an intermediate state without
  // the key — and one `on_diff` carries the whole leave-plus-join
  // transition.
  let removed =
    remove_refs(
      actor_state,
      superseded_refs(actor_state, topic, key, session_id, supersede),
    )
  let new_crdt =
    state.join(
      removed.actor_state.crdt,
      session_id,
      topic,
      key,
      stored_metadata,
    )
  let owner = case supersede {
    SupersedeNothing | SupersedePublicRef(_) -> PublicOwner
    SupersedeSameKey(owner:, ..) -> RuntimeOwner(owner)
  }
  let replica = state.replica(new_crdt)
  // state.join inserts this clock. Keep the lookup fallible so a dependency
  // contract regression rejects the mutation instead of crashing the library.
  use clock <- result.try(
    actor_state.config.local_clock(state.compacted_clocks(new_crdt), replica)
    |> result.map_error(fn(error) {
      log.error(internal.logger("beryl.presence"), "Local CRDT clock missing", [
        #("replica", replica),
      ])
      Rejected(InvalidCrdtState(error))
    }),
  )
  let change =
    Diff(
      joins: dict.from_list([
        #(topic, [
          PresenceEntry(
            session_id: session_id,
            key: key,
            metadata: stored_metadata,
          ),
        ]),
      ]),
      leaves: removed.leaves,
      scope: Cluster,
    )
  maybe_invoke_on_diff(actor_state.config, change)
  let projection = apply_projection(actor_state.projection, change)
  let new_state =
    insert_ref(
      ActorState(..removed.actor_state, crdt: new_crdt, projection: projection),
      reference,
      TrackedPresence(
        topic: topic,
        key: key,
        session_id: session_id,
        metadata: stored_metadata,
        tag: state.Tag(replica: replica, clock: clock),
        owner: owner,
      ),
    )
  use _ <- result.try(
    publish_topics(
      actor_state.read_table,
      projection,
      list.unique([topic, ..removed.topics]),
    )
    |> publication_result
    |> result.map_error(fn(error) { PublicationFailed(error) }),
  )
  Ok(#(notify_observers(new_state, change), reference, stored_metadata))
}

/// Remove every named reference in one turn. Unknown or already-removed references are
/// skipped; a batch that removes no live CRDT entry invokes no callback, but
/// still prunes any dangling references it named.
fn do_untrack_refs(
  actor_state: ActorState,
  references: List(String),
) -> Result(ActorState, ReadTableWriteError) {
  let removed = remove_refs(actor_state, references)
  use <- bool.guard(when: removed.topics == [], return: Ok(removed.actor_state))
  let change = Diff(joins: dict.new(), leaves: removed.leaves, scope: Cluster)
  let new_state =
    ActorState(
      ..removed.actor_state,
      projection: apply_projection(actor_state.projection, change),
    )
  maybe_invoke_on_diff(actor_state.config, change)
  internal.logger("beryl.presence")
  |> log.debug("Presence untracked", [
    #("ref_count", int.to_string(list.length(references))),
    #("topics", string.join(dict.keys(removed.leaves), ",")),
  ])
  use _ <- result.try(
    publish_topics(
      actor_state.read_table,
      new_state.projection,
      list.unique(removed.topics),
    )
    |> publication_result,
  )
  Ok(notify_observers(new_state, change))
}

fn do_untrack_all(
  actor_state: ActorState,
  session_id: String,
) -> Result(ActorState, ReadTableWriteError) {
  dict.get(actor_state.session_refs, session_id)
  |> result.unwrap(set.new())
  |> set.to_list
  |> do_untrack_refs(actor_state, _)
}

fn do_untrack_runtime_owner(
  actor_state: ActorState,
  owner: process.Pid,
) -> Result(ActorState, ReadTableWriteError) {
  dict.get(actor_state.owner_refs, owner)
  |> result.unwrap(set.new())
  |> set.to_list
  |> do_untrack_refs(actor_state, _)
}

/// Invoke the on_diff callback if configured and the diff is non-empty.
fn maybe_invoke_on_diff(config: Config, diff: Diff) -> Nil {
  case config.on_diff {
    None -> Nil
    Some(callback) -> invoke_on_diff(callback, diff)
  }
}

fn invoke_on_diff(callback: fn(Diff) -> Nil, diff: Diff) -> Nil {
  use <- bool.guard(
    when: dict.is_empty(diff.joins) && dict.is_empty(diff.leaves),
    return: Nil,
  )
  case internal.rescue(fn() { callback(diff) }) {
    Ok(Nil) -> Nil
    Error(crash) ->
      internal.logger("beryl.presence")
      |> log.error("Presence on_diff callback failed", [
        #("crash", crash),
      ])
  }
}

/// Check the envelope version before accessing its version-specific fields.
fn handle_sync_payload(
  actor_state: ActorState,
  message: pubsub.Message(SyncPayload),
) -> actor.Next(ActorState, Message) {
  let payload = message.payload
  case payload.version {
    2 -> {
      process.send(
        payload.reply,
        SyncReply(
          request: payload.request,
          owner: process.self(),
          state: owner_snapshot(actor_state.crdt),
        ),
      )
      case payload.request_back {
        True ->
          continue_pubsub(
            request_snapshot_back(actor_state, message.from),
            actor_state,
            fn(state) { Ok(state) },
          )
        False -> actor.continue(actor_state)
      }
    }
    version -> {
      let logger = internal.logger("beryl.presence")
      logger
      |> log.warn(
        "Ignored presence sync message with unknown envelope version",
        [#("version", int.to_string(version))],
      )
      actor.continue(actor_state)
    }
  }
}

/// One reciprocal request keeps replicas with periodic repair disabled able to
/// receive updates. Reciprocal requests never trigger another request back.
fn request_snapshot_back(
  actor_state: ActorState,
  from: pubsub.PubsubFrom,
) -> Result(ActorState, SyncServiceError) {
  case actor_state.pubsub, actor_state.sync, from {
    Some(pubsub_instance), Some(sync), pubsub.FromPid(owner) -> {
      use members <- result.try(
        pubsub.subscribers(pubsub_instance, sync_topic)
        |> result.map_error(SyncPubsubFailed),
      )
      Ok(case owner != process.self() && list.contains(members, owner) {
        True ->
          ActorState(
            ..actor_state,
            sync: Some(request_snapshot(sync, pubsub_instance, owner, False)),
          )
        False -> actor_state
      })
    }
    None, _, _
    | _, None, _
    | _, _, pubsub.System
    | _, _, pubsub.FromSocket(_, _)
    -> Ok(actor_state)
  }
}

type SyncServiceError {
  SyncPubsubFailed(pubsub.PubsubError)
  SyncReadPublicationFailed(ReadTableWriteError)
}

fn continue_pubsub(
  outcome: Result(ActorState, SyncServiceError),
  actor_state: ActorState,
  on_recovery: fn(ActorState) -> Result(ActorState, ReadTableWriteError),
) -> actor.Next(ActorState, Message) {
  case outcome {
    Ok(state) -> actor.continue(state)
    Error(SyncReadPublicationFailed(ReadTableUnavailable)) -> actor.stop()
    Error(SyncPubsubFailed(pubsub.ScopeRecovering)) -> {
      log.warn(
        internal.logger("beryl.presence"),
        "Presence PubSub recovery pending",
        [#("reason", pubsub.describe_error(pubsub.ScopeRecovering))],
      )
      case on_recovery(actor_state) {
        Ok(state) -> actor.continue(state)
        Error(ReadTableUnavailable) -> actor.stop()
      }
    }
    Error(SyncPubsubFailed(error)) -> {
      log.error(
        internal.logger("beryl.presence"),
        "Presence PubSub service unavailable",
        [#("reason", pubsub.describe_error(error))],
      )
      actor.stop()
    }
  }
}

fn handle_snapshot(
  actor_state: ActorState,
  reply: SyncReply,
) -> actor.Next(ActorState, Message) {
  case actor_state.sync {
    None -> actor.continue(actor_state)
    Some(sync) ->
      case dict.get(sync.requests, reply.owner) {
        Ok(pending) if pending.request == reply.request ->
          merge_remote_sync(
            ActorState(
              ..actor_state,
              sync: Some(
                SyncState(
                  ..sync,
                  requests: dict.delete(sync.requests, reply.owner),
                ),
              ),
            ),
            reply.owner,
            pending.round,
            reply.state,
          )
        // Duplicates and replies to requests cancelled by membership loss.
        Ok(_) | Error(Nil) -> actor.continue(actor_state)
      }
  }
}

fn merge_remote_sync(
  actor_state: ActorState,
  owner: process.Pid,
  round: Int,
  remote_state: State,
) -> actor.Next(ActorState, Message) {
  // Crash boundary — see internal.rescue. Version skew or bugs can produce
  // malformed sync state; Erlang distribution peers are fully trusted (see
  // the production-hardening guide). Preserve the previous actor state unless
  // merge, prune, and read-model publication all complete. `on_diff` has its
  // own callback-only boundary, so its failure cannot discard a valid merge.
  let processed =
    internal.rescue(fn() {
      let sender = state.replica(remote_state)
      case accepts_snapshot(actor_state, sender, owner, round) {
        False -> {
          log.debug(
            internal.logger("beryl.presence"),
            "Ignored stale presence incarnation",
            [
              #("replica", sender),
            ],
          )
          Error(SyncRejected)
        }
        True -> merged_snapshot(actor_state, sender, remote_state)
      }
    })
  case processed {
    Ok(Ok(#(next_state, sender))) ->
      actor.continue(watch_replica(next_state, sender, owner, round))
    Ok(Error(SyncRejected)) -> actor.continue(actor_state)
    Ok(Error(SyncPublicationFailed(ReadTableUnavailable))) -> actor.stop()
    Error(crash) -> {
      let logger = internal.logger("beryl.presence")
      logger
      |> log.error("Remote presence sync dropped: processing failed", [
        #("crash", crash),
      ])
      actor.continue(actor_state)
    }
  }
}

fn accepts_snapshot(
  actor_state: ActorState,
  sender: String,
  owner: process.Pid,
  round: Int,
) -> Bool {
  let base = state.base_replica(sender)
  !state.same_base(sender, state.replica(actor_state.crdt))
  && case actor_state.sync {
    None -> False
    Some(sync) ->
      case dict.get(sync.owners, base) {
        Error(Nil) -> True
        Ok(current) ->
          { current.replica == sender && current.pid == owner }
          || round > current.confirmed_round
      }
  }
}

/// Merge an accepted snapshot after retiring the sender's predecessors.
///
/// Returns an error when the sender conflicts with this replica's identity.
/// Dropping the round keeps local state authoritative.
type SyncProcessingError {
  SyncRejected
  SyncPublicationFailed(ReadTableWriteError)
}

fn merged_snapshot(
  actor_state: ActorState,
  sender: String,
  remote_state: State,
) -> Result(#(ActorState, String), SyncProcessingError) {
  // accepts_snapshot rejects local-base senders first. Match the dependency
  // error too, so this library remains total if either contract changes.
  use #(crdt, _diff) <- result.try(
    state.supersede(actor_state.crdt, sender)
    |> result.map_error(fn(error) {
      let state.CannotSupersedeLocalReplica(local_replica, remote_replica) =
        error
      internal.logger("beryl.presence")
      |> log.error("Refused to retire the local presence replica", [
        #("local_replica", local_replica),
        #("remote_replica", remote_replica),
      ])
      SyncRejected
    }),
  )
  let snapshot = owner_snapshot(remote_state)
  case state.merge(crdt, snapshot) {
    Ok(crdt) -> {
      let crdt = restore_owner_values(crdt, snapshot)
      let #(crdt, _diff) = state.replica_up(crdt, sender)
      use actor_state <- result.try(
        commit_replication(actor_state, crdt)
        |> result.map_error(fn(error) { SyncPublicationFailed(error) }),
      )
      Ok(#(actor_state, sender))
    }
    Error(state.SameReplica(replica)) -> {
      telemetry.emit(
        actor_state.config.telemetry,
        telemetry.PresenceSyncRejected,
      )
      internal.logger("beryl.presence")
      |> log.error("Dropped presence sync that claims this replica identity", [
        #("local_replica", state.replica(actor_state.crdt)),
        #("remote_replica", sender),
        #("conflicting_replica", replica),
      ])
      Error(SyncRejected)
    }
  }
}

fn register_observer(
  actor_state: ActorState,
  id: Reference,
  worker: process.Pid,
  topic: String,
  events: Subject(Delivery),
  failures: Subject(ObservationFailure),
  failure: ObservationFailure,
) -> ActorState {
  let monitor = process.monitor(worker)
  let observer =
    Observer(topic, events, failures, failure, monitor, 0, True, [], 0)
  let entries = projected_entries(actor_state.projection, topic)
  process.send(events, Delivery(0, Snapshot(entries)))
  let ids =
    dict.get(actor_state.observer_topics, topic)
    |> result.unwrap(set.new())
    |> set.insert(id)
  ActorState(
    ..actor_state,
    observers: dict.insert(actor_state.observers, id, observer),
    observer_topics: dict.insert(actor_state.observer_topics, topic, ids),
    observer_monitors: dict.insert(actor_state.observer_monitors, monitor, id),
  )
}

fn remove_observer(actor_state: ActorState, id: Reference) -> ActorState {
  case dict.get(actor_state.observers, id) {
    Error(Nil) -> actor_state
    Ok(observer) -> {
      process.demonitor_process(observer.monitor)
      let ids =
        dict.get(actor_state.observer_topics, observer.topic)
        |> result.unwrap(set.new())
        |> set.delete(id)
      let topics = case set.size(ids) {
        0 -> dict.delete(actor_state.observer_topics, observer.topic)
        _ -> dict.insert(actor_state.observer_topics, observer.topic, ids)
      }
      ActorState(
        ..actor_state,
        observers: dict.delete(actor_state.observers, id),
        observer_topics: topics,
        observer_monitors: dict.delete(
          actor_state.observer_monitors,
          observer.monitor,
        ),
      )
    }
  }
}

fn commit_replication(
  actor_state: ActorState,
  crdt: State,
) -> Result(ActorState, ReadTableWriteError) {
  use <- bool.guard(when: actor_state.crdt == crdt, return: Ok(actor_state))
  // Merge diffs include hidden entries and omit authoritative restoration.
  // Rebuild only after a real state change, then compare visible multisets.
  let projection = project_visible(crdt)
  let diff = visible_diff(actor_state.projection, projection)
  use _ <- result.try(
    publish_topics(actor_state.read_table, projection, diff_topics(diff))
    |> publication_result,
  )
  maybe_invoke_on_diff(actor_state.config, diff)
  Ok(
    ActorState(..actor_state, crdt: crdt, projection: projection)
    |> notify_observers(diff),
  )
}

fn observer_credit(
  actor_state: ActorState,
  id: Reference,
  sequence: Int,
) -> ActorState {
  case dict.get(actor_state.observers, id) {
    Ok(observer) if observer.in_flight && observer.sequence == sequence -> {
      let next = case observer.pending {
        [] -> Observer(..observer, in_flight: False)
        [event, ..rest] -> {
          process.send(observer.events, Delivery(sequence + 1, event))
          Observer(
            ..observer,
            sequence: sequence + 1,
            pending: rest,
            pending_count: observer.pending_count - 1,
          )
        }
      }
      ActorState(
        ..actor_state,
        observers: dict.insert(actor_state.observers, id, next),
      )
    }
    Ok(_) | Error(Nil) -> actor_state
  }
}

fn notify_observers(actor_state: ActorState, diff: Diff) -> ActorState {
  list.fold(diff_topics(diff), actor_state, fn(actor_state, topic) {
    let joins = diff_joins(diff, topic)
    let leaves = diff_leaves(diff, topic)
    case joins, leaves {
      [], [] -> actor_state
      _, _ -> {
        let ids =
          dict.get(actor_state.observer_topics, topic)
          |> result.unwrap(set.new())
          |> set.to_list
        list.fold(ids, actor_state, fn(actor_state, id) {
          queue_observer(actor_state, id, Changed(joins, leaves))
        })
      }
    }
  })
}

fn queue_observer(
  actor_state: ActorState,
  id: Reference,
  event: Event,
) -> ActorState {
  case dict.get(actor_state.observers, id) {
    Error(Nil) -> actor_state
    Ok(observer) if !observer.in_flight -> {
      process.send(observer.events, Delivery(observer.sequence + 1, event))
      ActorState(
        ..actor_state,
        observers: dict.insert(
          actor_state.observers,
          id,
          Observer(..observer, sequence: observer.sequence + 1, in_flight: True),
        ),
      )
    }
    Ok(observer) if observer.pending_count >= 64 -> {
      process.send(
        observer.failures,
        ObservationFailure(..observer.failure, reason: ObserverOverflow),
      )
      remove_observer(actor_state, id)
    }
    Ok(observer) ->
      ActorState(
        ..actor_state,
        observers: dict.insert(
          actor_state.observers,
          id,
          Observer(
            ..observer,
            pending: list.append(observer.pending, [event]),
            pending_count: observer.pending_count + 1,
          ),
        ),
      )
  }
}
