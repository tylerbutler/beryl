//// Core app-dispatch runtime implementing a three-tier actor topology:
////
//// 1. **Router actor (`start_named`)**: owns the named `RouterQueue`, admits
////    sockets in phase one (`AdmitSocket`), maintains the socket-to-topic
////    index, fans out local and cluster PubSub broadcasts, answers
////    `StatsSnapshot` queries, and orchestrates two-phase graceful `Stop`.
//// 2. **Socket actors (`socket_factory_child`, `start_socket_child`)**: one
////    `Temporary` supervised actor per connection. Each socket actor runs
////    `beryl_protocol`, per-socket and per-topic rate limiters, heartbeat
////    checks, application `init`/`update` callbacks, and a step-stack
////    interpreter (`run`) that suspends around asynchronous presence
////    mutations and topic worker teardown without blocking other work.
//// 3. **Topic workers (`WorkerOpener`)**: optional per-topic `Temporary`
////    actors spawned under a socket-local `factory_supervisor` (used by
////    `beryl/channel`). Workers run `open` during actor initialization,
////    backpressure results through paired input/output `work_queue`
////    reservations (`ReportReservation`), and observe presence updates.
////
//// ## Concurrency and shutdown invariants
////
//// - **Non-blocking router**: the router never calls a socket actor
////   synchronously; admission phase two (`init`) runs inside the socket actor
////   and replies directly to the transport.
//// - **Owner guardian**: `guard_socket_owner` spawns an unlinked watchdog so
////   a socket actor blocked inside an application callback still terminates
////   100 ms after its router exits.
//// - **Two-phase `Stop`**: `begin_router_stop` sends `FinalizeForStop` to
////   every socket actor (finishing active suspensions and sweeping
////   unacknowledged presence tracks), waits for `StopPhaseDone`, then sends
////   `StopSocketActor` for final teardown within `stop_drain_timeout_ms`.

import beryl/app_supervisor
import beryl/atomic_token
import beryl/endpoint
import beryl/error as beryl_error
import beryl/internal
import beryl/log.{type Logger}
import beryl/overload
import beryl/presence
import beryl/presence/wire as presence_wire
import beryl/pubsub.{type Pubsub}
import beryl/rate_limit.{type RateLimitConfig}
import beryl/socket.{
  type ConnectInfo, type ConnectSeed, type Effect, type Input,
  type JoinReference, type Mail, type Next, type ReplyReference, type StopReason,
  type Worker, type WorkerContext, type WorkerOutcome,
}
import beryl/telemetry
import beryl/topic.{type TopicPattern}
import beryl/wire/codec.{type Codec}
import beryl/work_queue
import beryl_protocol as protocol
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/set.{type Set}
import gleam/string
import rasa/monotonic

/// Internal runtime configuration unpacked from `beryl.Config` and shared
/// between the router actor and all socket actors it supervises.
pub type Config {
  Config(
    /// Default wire codec used when a transport does not override per socket.
    codec: Codec,
    /// Maximum idle interval in milliseconds before `CheckHeartbeats` closes
    /// a socket; checks run at half this period.
    heartbeat_timeout_ms: Int,
    /// Optional per-socket inbound message token bucket.
    message_limits: Option(RateLimitConfig),
    /// Optional per-socket `phx_join` token bucket.
    join_limits: Option(RateLimitConfig),
    /// Optional default per-(socket, topic) token bucket when no `topic_rates`
    /// pattern matches.
    channel_limits: Option(RateLimitConfig),
    /// Cap on distinct per-topic rate-limit buckets tracked per socket.
    channel_limiter_max_keys_per_socket: Int,
    /// Ordered `#(TopicPattern, Option(RateLimitConfig))` overrides checked
    /// before falling back to `channel_limits`; `None` exempts matching topics.
    topic_rates: List(#(TopicPattern, Option(RateLimitConfig))),
    /// Maximum byte length allowed for topic names.
    max_topic_length: Int,
    /// Maximum byte length allowed for event names.
    max_event_length: Int,
    /// Maximum concurrent joined topics per socket (`<= 0` disables the cap).
    max_joined_topics_per_socket: Int,
    /// Enables `:telemetry` event emission and duration timing when `True`.
    telemetry: Bool,
    /// Structured logger configuration for `beryl.runtime`.
    logging: internal.LoggingConfig,
    /// Optional presence handle for `PresenceTrack`/`PresenceUntrack`,
    /// snapshots, and worker presence observation.
    presence: Option(presence.Presence),
    /// Millisecond deadline before a suspended presence mutation times out.
    presence_op_timeout_ms: Int,
    /// Capacity limits for the router actor's `RouterQueue`.
    router_queue_limits: overload.Limits,
    /// Capacity limits for each socket actor's `SocketQueue`.
    socket_queue_limits: overload.Limits,
    /// Capacity limits for each topic worker's `WorkerQueue`.
    worker_queue_limits: overload.Limits,
    /// Item count and byte limits validated against each callback effect list.
    effect_limits: overload.Limits,
  )
}

/// Drains coalesced `WorkAvailable` messages tagged with `subject` from the
/// current actor mailbox before running `handle_available_work`.
@external(erlang, "beryl_ffi", "consume_work_available")
fn consume_work_available(subject: Subject(Message(message))) -> Nil

/// Internal message protocol shared by the router actor and per-connection
/// socket actors.
pub type Message(message) {
  /// Wakeup sent by `work_queue` when pending work transitions from empty.
  WorkAvailable
  /// Periodic 100 ms recovery tick reclaiming dead producers' retained leases.
  WorkRecoveryTick
  /// Socket admission request pairing transport callbacks, `ConnectSeed`,
  /// one-shot `atomic_token.Token`, and the spawned socket actor's `Inbox`.
  AdmitSocket(
    owner: process.Pid,
    socket_id: String,
    send: fn(String) -> Result(Nil, Nil),
    send_binary: fn(BitArray) -> Result(Nil, Nil),
    codec: Option(Codec),
    seed: ConnectSeed,
    close: fn() -> Nil,
    admission: atomic_token.Token,
    reply: fn(Bool) -> Nil,
    actor: Subject(Message(message)),
    actor_pid: process.Pid,
    actor_queue: work_queue.Queue(Message(message)),
  )
  /// Disconnect notification from the transport layer for `socket_id`.
  SocketDisconnected(socket_id: String)
  /// Decoded text wire message routed to `socket_id`.
  RouteDecoded(socket_id: String, message: codec.Inbound)
  /// Decoded binary wire message (e.g. Phoenix V2 binary push) routed to `socket_id`.
  RouteDecodedBinary(socket_id: String, message: codec.Inbound)
  /// Raw binary frame routed to all joined topics on `socket_id` (when codec
  /// returns `RawBinary`).
  HandleBinary(socket_id: String, data: BitArray)
  /// Typed application message sent to `socket_id` via `socket.Sender`.
  AppInfo(socket_id: String, message: message)
  /// Local + cluster PubSub broadcast request (optionally excluding `except`).
  Broadcast(topic: String, event: String, payload: Json, except: Option(String))
  /// Broadcast emitted by a socket actor after inline delivery to
  /// `inline_recipients` local targets.
  SocketBroadcast(
    topic: String,
    event: String,
    payload: Json,
    except: Option(String),
    inline_recipients: Int,
  )
  /// Local-only broadcast request that skips cluster PubSub publication.
  LocalBroadcast(topic: String, event: String, payload: Json)
  /// Cluster broadcast received from `beryl/pubsub`.
  RemoteBroadcast(pubsub.Message(Json))
  /// Periodic per-socket heartbeat timeout check.
  CheckHeartbeats
  /// Point-in-time router occupancy query backing `beryl/snapshot`.
  GetStats(reply: fn(StatsSnapshot) -> Nil)
  /// Asynchronous presence mutation acknowledgment matching a suspended step.
  PresenceAcknowledged(acknowledgement: presence.MutationAck)
  /// Timeout firing if a suspended presence mutation does not acknowledge in time.
  PresenceOperationTimedOut(socket_id: String, operation_id: Int)
  /// Graceful shutdown request from `app_supervisor`.
  Stop(reply: Subject(app_supervisor.StopCompletion))
  /// Socket-to-router notification indexing `socket_id` on `topic`.
  IndexJoin(socket_id: String, actor: Pid, topic: String)
  /// Socket-to-router notification removing `socket_id` from `topic`.
  IndexLeave(socket_id: String, actor: Pid, topic: String)
  /// Socket-to-router notification emitted after `init` completes admission.
  SocketConnected(socket_id: String, actor: Pid, connected_at: Int)
  /// Socket-to-router terminal telemetry summary emitted on socket teardown.
  SocketTerminated(
    socket_id: String,
    actor: Pid,
    duration: Int,
    joined_channels: Int,
    reason: telemetry.DisconnectReason,
  )
  /// Socket-to-router cleanup notification once teardown finishes.
  SocketClosed(socket_id: String, actor: Pid)
  /// Monitor notification received by a socket actor when its router exits.
  RouterDown
  /// Monitor notification received by the router when a socket actor exits.
  SocketActorDown(down: process.Down)
  /// Internal stop signal cancelling an unadmitted or orphaned socket actor.
  StopSocketActor
  /// Router shutdown deadline timer when socket actors fail to drain in time.
  StopTimedOut
  /// Router-to-socket command initiating graceful teardown during `Stop`.
  FinalizeForStop
  /// Socket-to-router acknowledgment that graceful stop completed.
  StopPhaseDone(actor: Pid)
  /// Result batch reported by a topic worker to its owning socket actor.
  WorkerReport(
    socket_id: String,
    topic: String,
    worker: Pid,
    report: WorkerReport,
    reservation: Option(ReportReservation),
  )
  /// Monitor notification received by a socket actor when a topic worker exits.
  WorkerDown(down: process.Down)
  /// Timeout firing if a topic worker fails to terminate within its deadline.
  WorkerTerminateTimedOut(socket_id: String, worker: Pid)
  /// Timeout firing if a newly spawned socket actor is never admitted.
  BootTimedOut
}

/// Outcome reported by a topic worker to its owning socket actor.
pub type WorkerReport {
  /// Worker step completed normally with `effects`, optional `closing` flag,
  /// telemetry `source`, and optional presence subscription flow-control credit.
  WorkerRan(
    effects: List(Effect),
    closing: Bool,
    source: Source,
    credit: Option(#(presence.Subscription, Int)),
  )
  /// Worker processed its initial presence snapshot and is ready to unhold
  /// queued messages.
  WorkerPresenceReady
  /// Worker's presence observation stream terminated with `reason`.
  WorkerObservationFailed(reason: presence.ObservationError)
  /// Worker callback raised an exception rescued as `crash`.
  WorkerCrashed(crash: String, source: Source)
  /// Worker input/output queue or effect batch admission failed.
  WorkerAdmissionFailed(error: overload.AdmissionError, source: Source)
  /// Worker finished `on_terminate` and is exiting.
  WorkerTerminated(outcome: Result(List(Effect), WorkerTerminationError))
}

/// Failure encountered while running a topic worker's `on_terminate` callback.
pub type WorkerTerminationError {
  /// `on_terminate` raised an exception rescued as `crash`.
  TerminationCrashed(crash: String)
  /// Termination effects exceeded `effect_limits` or socket output capacity.
  TerminationOutputRejected(error: overload.AdmissionError)
}

/// Paired queue reservations tracking a worker step's optional `input` lease
/// (on the worker queue) and `output` lease (on the socket queue) until the
/// socket actor applies the report.
pub type ReportReservation {
  ReportReservation(
    input: Option(work_queue.Reservation),
    output: work_queue.Reservation,
  )
}

/// Point-in-time router counts returned by `GetStats`.
pub type StatsSnapshot {
  StatsSnapshot(
    /// Number of socket actors indexed by the router.
    connected_sockets: Int,
    /// Total `#(socket_id, topic)` memberships across all active topics.
    joined_socket_topic_pairs: Int,
    /// Number of topics with at least one joined socket.
    active_topics: Int,
  )
}

/// Returns Erlang monotonic time in milliseconds for protocol deadlines and
/// worker shutdown budgets.
fn monotonic_time_ms() -> Int {
  monotonic.time(monotonic.Millisecond)
}

/// Shared actor state for both the router actor (`RouterRole`) and each
/// per-connection socket actor (`SocketActorRole`).
///
/// The router populates `topics`, `pubsub`, `subscriber`, and
/// `RouterRole.socket_actors`. Each socket actor holds at most one entry in
/// `sockets`, its own per-socket rate buckets, `suspended`/`queued` stacks,
/// `presence_acknowledgement`, and optional `TopicWorkers`.
type State(model, message) {
  State(
    sockets: Dict(String, SocketState(model, message)),
    topics: Dict(String, Set(String)),
    config: Config,
    pubsub: Option(Pubsub(Json)),
    subscriber: Option(pubsub.AsyncSubscriber(Json)),
    logger: Logger,
    self_subject: Subject(Message(message)),
    inbox: work_queue.Queue(Message(message)),
    current_work: Option(work_queue.Reservation),
    router_inbox: Option(work_queue.Queue(Message(message))),
    init: fn(ConnectInfo(message)) -> #(model, List(Effect)),
    update: fn(model, Input(message)) -> Next(model),
    message_buckets: Dict(String, rate_limit.Bucket),
    join_buckets: Dict(String, rate_limit.Bucket),
    channel_buckets: Dict(String, Dict(String, rate_limit.Bucket)),
    presence_acknowledgement: Subject(presence.MutationAck),
    presence_failures: Subject(presence.ObservationFailure),
    next_operation_id: Int,
    suspended: Dict(String, Suspension(message)),
    queued: Dict(String, List(Message(message))),
    unacknowledged_tracks: Dict(String, Int),
    stopping: Bool,
    worker_reports: Subject(Message(message)),
    role: RuntimeRole(message),
    timer_subject: Subject(Message(message)),
  )
}

/// Router-side record of one admitted socket actor, pairing its transport
/// `close` callback, `SocketQueue`, joined `topics` mirror, admission token,
/// and monitors for both the socket actor (`monitor`) and the transport
/// process (`admission_monitor`).
type SocketActorRef(message) {
  SocketActorRef(
    subject: Subject(Message(message)),
    pid: process.Pid,
    monitor: process.Monitor,
    admission_monitor: process.Monitor,
    admission: atomic_token.Token,
    close: fn() -> Nil,
    queue: work_queue.Queue(Message(message)),
    topics: Set(String),
    connected_at: Option(Int),
  )
}

/// Discriminates whether a `State` belongs to the singleton router actor or a
/// per-connection socket actor.
type RuntimeRole(message) {
  /// Singleton router role indexing all admitted socket actors and tracking
  /// two-phase graceful shutdown (`stop_reply`, `stop_outstanding`).
  RouterRole(
    socket_actors: Dict(String, SocketActorRef(message)),
    socket_monitors: Dict(process.Monitor, String),
    stop_reply: Option(Subject(app_supervisor.StopCompletion)),
    stop_outstanding: Option(Set(Pid)),
  )
  /// Per-connection socket actor role holding a direct `router` subject,
  /// lifecycle `phase`, and optional `TopicWorkers` factory.
  SocketActorRole(
    router: Subject(Message(message)),
    phase: SocketPhase,
    workers: Option(TopicWorkers),
  )
}

/// Lifecycle phase of a per-connection socket actor.
type SocketPhase {
  /// Spawned and waiting for phase-two `AdmitSocket` (timed out by
  /// `BootTimedOut` after `socket_boot_timeout_ms`).
  Booting
  /// Admitted and dispatching inbound frames, `AppInfo`, and broadcasts.
  Active
  /// Tearing down after disconnect, overload rejection, encoding failure, or
  /// router stop; rejects late admissions.
  Closing
}

/// Socket-side handle for one running topic worker actor, including its
/// monitor, `WorkerQueue`, and optional presence `WorkerObserver`.
type WorkerRef {
  WorkerRef(
    subject: Subject(WorkerMessage),
    pid: Pid,
    monitor: process.Monitor,
    queue: work_queue.Queue(WorkerMessage),
    observer: Option(WorkerObserver),
  )
}

/// Presence observation attachment owned by a `WorkerRef` while the topic
/// worker subscribes to `presence.Delivery` events.
type WorkerObserver {
  WorkerObserver(
    events: Subject(presence.Delivery),
    subscription: Option(presence.Subscription),
    timer: Option(process.Timer),
  )
}

// ── Suspended per-socket work ───────────────────────────────────────────────
//
// Presence mutations are asynchronous. The runtime must still apply an effect
// list in order and finish topic cleanup before it sends the terminal frame.
// A stack of `Step` values stores the remaining work. The interpreter runs
// steps until the stack is empty or a step needs a presence acknowledgment.
// It then stores the remaining stack in `State.suspended`. The runtime resumes
// that stack after the acknowledgment or timeout. Other sockets, broadcasts,
// and heartbeats continue.

/// Parked execution frame saved in `State.suspended` while a socket waits on
/// an asynchronous presence mutation or topic worker termination.
type Suspension(message) {
  Suspension(
    /// Asynchronous wait condition that paused the socket's effect stack.
    waiting: Waiting,
    /// Deadline timer that resumes the stack if the wait times out.
    timer: process.Timer,
    /// Remaining steps to execute once the wait resolves.
    stack: List(Step(message)),
  )
}

/// Asynchronous wait condition blocking a socket's suspended step stack.
type Waiting {
  /// Waiting for `PresenceAcknowledged` matching `operation_id` (or
  /// `PresenceOperationTimedOut`).
  PresenceWait(operation_id: Int, operation: PresenceOperation)
  /// Waiting for `worker` to finish `on_terminate` and exit (or
  /// `WorkerTerminateTimedOut`), while still applying in-flight reports
  /// emitted before close.
  WorkerWait(
    topic: String,
    worker: WorkerRef,
    close_join_ref: Option(String),
    reason: StopReason,
    continuation: Continuation,
  )
}

/// Metadata retained across a `PresenceWait` so `finish_presence_operation`
/// can store the ref, broadcast `presence_diff`, or restore state on failure.
type PresenceOperation {
  /// Pending `PresenceTrack` for `#(topic, key)`, recording any `replaced`
  /// entries and `previous_ref` to restore if the track fails.
  TrackOperation(
    topic: String,
    key: String,
    replaced: List(presence.PresenceEntry),
    previous_ref: Option(String),
  )
  /// Pending `PresenceUntrack` or automatic topic-close cleanup for `leaves`.
  UntrackOperation(
    topic: String,
    leaves: List(presence.PresenceEntry),
    automatic: Bool,
  )
}

/// Reified execution step evaluated in LIFO order by the `run` interpreter so
/// effect lists, protocol actions, and topic closes can pause and resume
/// without blocking the actor.
type Step(message) {
  /// Executes one `beryl_protocol.Action` produced by `advance_protocol`.
  StepProtocol(
    action: protocol.Action,
    started_at: Int,
    kind: telemetry.MessageKind,
  )
  /// Applies a remaining `Effect` list in order, tracking any unanswered
  /// `pending` `JoinReference` and accumulated `kicks`.
  StepEffects(
    effects: List(Effect),
    pending: Option(JoinReference),
    kicks: List(String),
    continuation: Continuation,
  )
  /// Invokes `state.update` with `input` (or routes to a topic worker) and
  /// feeds the resulting effects into `continuation`.
  StepInput(input: Input(message), source: Source, continuation: Continuation)
  /// Delivers a protocol-admitted `phx_join` to the app callback or spawns
  /// its topic worker.
  StepDeliverJoin(
    topic: String,
    payload: Dynamic,
    join_reference: Option(String),
    ref: Option(String),
    started_at: Int,
  )
  /// Fans out a raw binary frame across the socket's joined `topics` in order.
  StepBinaryTopics(topics: List(String), data: BitArray, started_at: Int)
  /// Closes one joined `topic` (stopping its worker or invoking `Closed`),
  /// untracks its presence entries, and advances protocol cleanup.
  StepCloseTopic(topic: String, reason: StopReason, continuation: Continuation)
  /// Runs post-callback presence untracking for a closing `topic` before
  /// `StepCloseFinish`.
  StepCloseCleanup(
    topic: String,
    close_join_ref: Option(String),
    reason: StopReason,
    kicks: List(String),
    stop: Option(StopReason),
    continuation: Continuation,
  )
  /// Completes topic drain, informs `beryl_protocol` (`CleanupFinished`),
  /// removes `topic` from `closing_topics`, and schedules any replacement
  /// join.
  StepCloseFinish(
    topic: String,
    close_join_ref: Option(String),
    reason: StopReason,
    kicks: List(String),
    stop: Option(StopReason),
    continuation: Continuation,
  )
  /// Executes deferred `KickTopic` closes and optional connection `stop`
  /// after an effect batch finishes.
  StepDrive(kicks: List(String), stop: Option(StopReason))
  /// Initiates connection teardown by feeding `protocol.Disconnect` into
  /// `beryl_protocol`.
  StepTeardown(reason: StopReason)
  /// Closes the transport, clears rate limits, notifies the router with
  /// `SocketTerminated`, and removes the socket from `State.sockets`.
  StepTeardownFinish(
    reason: StopReason,
    connected_at: Int,
    joined_channels: Int,
  )
  /// Emits message/join stop telemetry once an update's effect batch finishes.
  StepFinishUpdate(source: Source, effects: List(Effect))
  /// Applies one `WorkerReport` received from a topic worker.
  StepWorkerReport(
    topic: String,
    report: WorkerReport,
    continuation: Continuation,
  )
  /// Releases the socket-queue output reservation and sends
  /// `WorkerReportApplied` to release the worker's input reservation.
  StepAcknowledgeWorker(
    worker: Subject(WorkerMessage),
    reservation: ReportReservation,
  )
  /// Releases a retained `work_queue.Reservation` on `state.inbox`.
  StepReleaseWork(reservation: work_queue.Reservation)
  /// Restores a parked `WorkerWait` suspension after applying an in-flight
  /// worker report that arrived during worker close.
  StepRestoreWorkerWait(suspension: Suspension(message))
  /// Acknowledges `sequence` on a presence `subscription` (releasing an
  /// initialized worker when `sequence == 0`).
  StepObserverCredit(subscription: presence.Subscription, sequence: Int)
}

/// Control-flow continuation describing what `StepEffects` or
/// `StepCloseFinish` schedules after finishing its current stage.
type Continuation {
  /// Acknowledges a worker report reservation before running `outer`.
  ContinueAcknowledgingWorker(
    worker: Subject(WorkerMessage),
    reservation: ReportReservation,
    outer: Continuation,
  )
  /// Hands accumulated `kicks` and `stop` to `StepDrive`.
  ContinueDriving
  /// Sends presence observer credit for `sequence` before running `outer`.
  ContinueObserverCredit(
    subscription: presence.Subscription,
    sequence: Int,
    outer: Continuation,
  )
  /// Prepends remaining queued `rest` kicks ahead of any newly produced kicks.
  ContinueKicks(rest: List(String))
  /// Proceeds from a topic close's callback/worker phase into
  /// `StepCloseCleanup` and then `outer`.
  ContinueClosingTopic(
    topic: String,
    close_join_ref: Option(String),
    reason: StopReason,
    outer: Continuation,
  )
  /// Emits `StepFinishUpdate` telemetry before continuing with `outer`.
  ContinueFinishingUpdate(
    source: Source,
    effects: List(Effect),
    outer: Continuation,
  )
}

/// Result of executing one `Step` in `execute_step`.
type Execution(model, message) {
  /// Step finished synchronously; prepend `steps` onto the remaining stack.
  Continue(state: State(model, message), steps: List(Step(message)))
  /// Step requires an asynchronous reply; park `steps ++ rest` in
  /// `State.suspended` until `waiting` resolves or `timer` fires.
  Await(
    state: State(model, message),
    waiting: Waiting,
    timer: process.Timer,
    steps: List(Step(message)),
  )
}

/// Complete per-connection state held inside a socket actor's `State.sockets`.
///
/// Couples the pure `beryl_protocol.State`, transport send/close callbacks,
/// application `model`, in-flight `join_operations` and `pending_replies`,
/// tracked `presence_refs`, and active topic `workers`.
type SocketState(model, message) {
  SocketState(
    id: String,
    send: fn(String) -> Result(Nil, Nil),
    send_binary: fn(BitArray) -> Result(Nil, Nil),
    close: fn() -> Nil,
    codec: Codec,
    seed: ConnectSeed,
    model: model,
    subscribed_topics: Set(String),
    protocol: protocol.State,
    join_operations: Dict(JoinReference, protocol.Operation(protocol.JoinKind)),
    pending_replies: Dict(
      ReplyReference,
      #(protocol.Operation(protocol.ReplyKind), work_queue.Reservation),
    ),
    join_started_at: Dict(String, Int),
    closing_topics: Set(String),
    teardown_reason: Option(StopReason),
    teardown_joined_channels: Int,
    presence_refs: Dict(String, Dict(String, #(String, Json))),
    workers: Dict(String, WorkerRef),
    connected_at: Int,
  )
}

/// Telemetry origin describing which callback turn produced a set of effects.
pub type Source {
  /// Originated from a `phx_join` callback for `reference`.
  JoinSource(reference: JoinReference, started_at: Int)
  /// Originated from an inbound client message, binary frame, or worker info/presence event.
  MessageSource(topic: String, kind: telemetry.MessageKind, started_at: Int)
  /// Originated from an `AppInfo` callback on the socket model.
  InfoSource(started_at: Int)
  /// Originated from a topic `Closed` callback (emits no message/join stop telemetry).
  ClosedSource
}

fn telemetry_start(state: State(model, message)) -> Int {
  start_time_if(state.config.telemetry)
}

fn start_time_if(enabled: Bool) -> Int {
  use <- bool.guard(when: !enabled, return: 0)
  telemetry.start_time()
}

fn emit_join_stop(
  state: State(model, message),
  started_at: Int,
  outcome: telemetry.JoinOutcome,
) -> Nil {
  use <- bool.guard(when: !state.config.telemetry, return: Nil)
  telemetry.emit(
    True,
    telemetry.ChannelJoinStop(
      duration: telemetry.duration_since(started_at),
      outcome: outcome,
    ),
  )
}

fn emit_message_stop(
  state: State(model, message),
  started_at: Int,
  kind: telemetry.MessageKind,
  outcome: telemetry.MessageOutcome,
  callback_result: telemetry.CallbackResult,
) -> Nil {
  use <- bool.guard(when: !state.config.telemetry, return: Nil)
  telemetry.emit(
    True,
    telemetry.ChannelMessageStop(
      duration: telemetry.duration_since(started_at),
      kind: kind,
      outcome: outcome,
      callback_result: callback_result,
    ),
  )
}

fn stop_reason_to_disconnect_reason(
  reason: StopReason,
) -> telemetry.DisconnectReason {
  case reason {
    socket.Normal -> telemetry.NormalDisconnect
    socket.Shutdown -> telemetry.ShutdownDisconnect
    socket.HeartbeatTimeout -> telemetry.HeartbeatTimeout
    socket.Errored(_) -> telemetry.CallbackDisconnect
    socket.AdmissionRejected(_) -> telemetry.AdmissionDisconnect
    socket.EncodingFailed(_) -> telemetry.EncodingDisconnect
  }
}

/// Starts the named router actor for an application instance.
///
/// Publishes its endpoint and `RouterQueue` under `name`, attaches an
/// `AsyncSubscriber` when `pubsub_option` is `Some(_)`, and monitors every
/// admitted socket actor via `SocketActorDown`.
pub fn start_named(
  config: Config,
  name name: process.Name(Message(message)),
  pubsub pubsub_option: Option(Pubsub(Json)),
  init init: fn(ConnectInfo(message)) -> #(model, List(Effect)),
  update update: fn(model, Input(message)) -> Next(model),
) -> Result(actor.Started(Subject(Message(message))), actor.StartError) {
  actor.new_with_initialiser(5000, fn(named_subject) {
    let subject = endpoint.publish(name)
    let timer_subject = subject
    // Presence acknowledgements arrive on their own subject (the presence
    // actor knows nothing about `Message(message)`) and are folded into the
    // actor's selector.
    let acknowledgement_subject = process.new_subject()
    let inbox =
      work_queue.new_with_recovery(
        config.router_queue_limits,
        overload.RouterQueue,
        config.telemetry,
        fn() { process.send(timer_subject, WorkAvailable) },
        fn() { schedule_work_recovery(timer_subject) },
      )
    work_queue.name(inbox, name)
    let base =
      State(
        sockets: dict.new(),
        topics: dict.new(),
        config: config,
        pubsub: pubsub_option,
        subscriber: None,
        logger: internal.configured_logger("beryl.runtime", config.logging),
        self_subject: subject,
        timer_subject: timer_subject,
        inbox: inbox,
        current_work: None,
        router_inbox: None,
        init: init,
        update: update,
        message_buckets: dict.new(),
        join_buckets: dict.new(),
        channel_buckets: dict.new(),
        presence_acknowledgement: acknowledgement_subject,
        presence_failures: process.new_subject(),
        next_operation_id: 1,
        suspended: dict.new(),
        queued: dict.new(),
        unacknowledged_tracks: dict.new(),
        stopping: False,
        worker_reports: process.new_subject(),
        role: RouterRole(
          socket_actors: dict.new(),
          socket_monitors: dict.new(),
          stop_reply: None,
          stop_outstanding: Some(set.new()),
        ),
      )
    // Heartbeats are per-socket timers, so the router runs no sweep and
    // schedules nothing.
    //
    // `select_monitors` claims every monitor `Down` this process receives,
    // so the router turn must never create a monitor for anything but a
    // socket actor — which the no-blocking-call rule (no `process.call`
    // from the router) already guarantees.
    let selector =
      process.new_selector()
      |> process.select(named_subject)
      |> process.select(subject)
      |> process.select_map(acknowledgement_subject, PresenceAcknowledged)
      |> process.select_monitors(SocketActorDown)
    case pubsub_option {
      Some(pubsub_instance) -> {
        let subscriber = pubsub.async_subscriber(pubsub_instance)
        let state = State(..base, subscriber: Some(subscriber))
        actor.initialised(state)
        |> actor.returning(subject)
        |> actor.selecting(pubsub.selecting_async(
          selector,
          subscriber,
          RemoteBroadcast,
        ))
        |> Ok
      }
      None ->
        actor.initialised(base)
        |> actor.returning(subject)
        |> actor.selecting(selector)
        |> Ok
    }
  })
  |> actor.on_message(handle_message)
  |> actor.named(name)
  |> actor.start
}

/// Message type of the per-app `factory_supervisor` that spawns `Temporary`
/// socket actors on demand.
pub type SocketFactoryMessage(message) =
  factory_supervisor.Message(SocketSpawn(message), Inbox(message))

/// Startup arguments passed to `start_socket_child` binding the new socket
/// actor to a specific `router_pid`, its `router_queue`, and the pre-retained
/// admission `reservation` (whose cleanup stops the socket actor on failure).
pub type SocketSpawn(message) {
  SocketSpawn(
    router_pid: process.Pid,
    router_queue: work_queue.Queue(Message(message)),
    reservation: work_queue.Reservation,
  )
}

/// Pair of direct `Subject` and `SocketQueue` returned by a newly spawned
/// socket actor.
pub type Inbox(message) {
  Inbox(
    subject: Subject(Message(message)),
    queue: work_queue.Queue(Message(message)),
  )
}

/// Builds the `factory_supervisor` child specification (`Temporary` restart
/// strategy) that spawns per-connection socket actors for `router`.
pub fn socket_factory_child(
  config config: Config,
  init init: fn(ConnectInfo(message)) -> #(model, List(Effect)),
  update update: fn(model, Input(message)) -> Next(model),
  open_worker open_worker: Option(WorkerOpener),
  router router: process.Name(Message(message)),
  name name: process.Name(SocketFactoryMessage(message)),
) -> supervision.ChildSpecification(
  factory_supervisor.Supervisor(SocketSpawn(message), Inbox(message)),
) {
  factory_supervisor.worker_child(fn(spawn: SocketSpawn(message)) {
    start_socket_actor(
      config:,
      init:,
      update:,
      open_worker:,
      router: process.named_subject(router),
      router_pid: spawn.router_pid,
      router_inbox: spawn.router_queue,
      admission_reservation: spawn.reservation,
    )
  })
  |> factory_supervisor.restart_strategy(supervision.Temporary)
  |> factory_supervisor.named(name)
  |> factory_supervisor.supervised
}

/// Spawns one socket actor child under `factory` with `spawn`, rescuing
/// lookup/supervisor exits into `Error(actor.InitFailed(crash))`.
pub fn start_socket_child(
  factory factory: process.Name(SocketFactoryMessage(message)),
  spawn spawn: SocketSpawn(message),
) -> Result(actor.Started(Inbox(message)), actor.StartError) {
  case
    internal.rescue(fn() {
      factory_supervisor.start_child(
        factory_supervisor.get_by_name(factory),
        spawn,
      )
    })
  {
    Ok(result) -> result
    Error(crash) -> Error(actor.InitFailed(crash))
  }
}

/// Starts a per-connection socket actor under the socket factory supervisor.
///
/// Spawns `guard_socket_owner` for `router_pid`, attaches `StopSocketActor`
/// cleanup to `admission_reservation`, optionally starts the per-socket
/// `TopicWorkers` factory supervisor linked to this actor, schedules heartbeat
/// and `BootTimedOut` timers, and monitors `router_pid` ahead of general
/// worker monitors.
fn start_socket_actor(
  config config: Config,
  init init: fn(ConnectInfo(message)) -> #(model, List(Effect)),
  update update: fn(model, Input(message)) -> Next(model),
  open_worker open_worker: Option(WorkerOpener),
  router router: Subject(Message(message)),
  router_pid router_pid: process.Pid,
  router_inbox router_inbox: work_queue.Queue(Message(message)),
  admission_reservation admission_reservation: work_queue.Reservation,
) -> Result(actor.Started(Inbox(message)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(subject) {
    guard_socket_owner(router_pid, process.self())
    use _ <- result.try(
      work_queue.attach_cleanup(router_inbox, admission_reservation, fn() {
        process.send(subject, StopSocketActor)
      })
      |> result.map_error(overload.describe),
    )
    let acknowledgement_subject = process.new_subject()
    let worker_reports = process.new_subject()
    let inbox =
      work_queue.new_with_recovery(
        config.socket_queue_limits,
        overload.SocketQueue,
        config.telemetry,
        fn() { process.send(subject, WorkAvailable) },
        fn() { schedule_work_recovery(subject) },
      )
    // Start topic workers under a factory supervisor that links to this
    // actor. A worker crash does not stop the socket, but all workers stop
    // with the socket.
    use workers <- result.try(case open_worker {
      None -> Ok(None)
      Some(opener) ->
        factory_supervisor.worker_child(fn(spawn) {
          start_worker(
            opener.open,
            worker_reports,
            inbox,
            config.worker_queue_limits,
            config.effect_limits,
            config.telemetry,
            option.is_some(config.presence),
            spawn,
          )
        })
        |> factory_supervisor.restart_strategy(supervision.Temporary)
        |> factory_supervisor.start
        |> result.map(fn(started) {
          Some(TopicWorkers(accepts: opener.accepts, factory: started.data))
        })
        |> result.map_error(fn(error) {
          error
          |> beryl_error.actor_start_error_to_start_failure
          |> beryl_error.describe_start_failure
        })
    })
    let failures = process.new_subject()
    let state =
      State(
        sockets: dict.new(),
        topics: dict.new(),
        config: config,
        pubsub: None,
        subscriber: None,
        logger: internal.configured_logger("beryl.runtime", config.logging),
        self_subject: subject,
        timer_subject: subject,
        inbox: inbox,
        current_work: None,
        router_inbox: Some(router_inbox),
        init: init,
        update: update,
        message_buckets: dict.new(),
        join_buckets: dict.new(),
        channel_buckets: dict.new(),
        presence_acknowledgement: acknowledgement_subject,
        presence_failures: failures,
        next_operation_id: 1,
        suspended: dict.new(),
        queued: dict.new(),
        unacknowledged_tracks: dict.new(),
        stopping: False,
        worker_reports: worker_reports,
        role: SocketActorRole(router:, phase: Booting, workers:),
      )
    // Keep cooperative cleanup between turns; the guardian can kill this
    // actor even while an application callback blocks.
    let monitor = process.monitor(router_pid)
    schedule_heartbeat_check(subject, config)
    schedule_boot_check(subject)
    // Match the router monitor before the general monitor handler. Each other
    // `Down` message belongs to a topic worker for this socket.
    process.new_selector()
    |> process.select(subject)
    |> process.select(worker_reports)
    |> process.select_map(acknowledgement_subject, PresenceAcknowledged)
    |> process.select_map(failures, observation_failure_message)
    |> process.select_specific_monitor(monitor, fn(_) { RouterDown })
    |> process.select_monitors(WorkerDown)
    |> actor.selecting(
      actor.returning(actor.initialised(state), Inbox(subject, inbox)),
      _,
    )
    |> Ok
  })
  |> actor.on_message(handle_message)
  |> actor.start
}

/// Exit order observed by `guard_socket_owner` between a socket actor and its
/// owning router process.
type SocketOwnerExit {
  /// The router process exited first; allow 100 ms for `RouterDown` cleanup
  /// before force-killing `socket_pid`.
  SocketOwnerRouterExited
  /// The socket actor exited first; no guardian action is needed.
  SocketOwnerActorExited
}

/// Spawns an unlinked watchdog process that monitors both `router_pid` and
/// `socket_pid`.
///
/// If the router exits first, the watchdog waits 100 ms so cooperative
/// `RouterDown` handling can sweep presence before invoking `process.kill` on
/// a socket actor blocked in an application callback.
fn guard_socket_owner(router_pid: Pid, socket_pid: Pid) -> Nil {
  let _guardian =
    process.spawn_unlinked(fn() {
      let router_monitor = process.monitor(router_pid)
      let socket_monitor = process.monitor(socket_pid)
      let exited =
        process.new_selector()
        |> process.select_specific_monitor(router_monitor, fn(_) {
          SocketOwnerRouterExited
        })
        |> process.select_specific_monitor(socket_monitor, fn(_) {
          SocketOwnerActorExited
        })
        |> process.selector_receive_forever
      case exited {
        SocketOwnerRouterExited -> {
          // Let RouterDown sweep presence before killing a blocked callback.
          let stopped =
            process.new_selector()
            |> process.select_specific_monitor(socket_monitor, fn(_) { Nil })
            |> process.selector_receive(100)
          case stopped {
            Ok(Nil) -> Nil
            Error(Nil) -> process.kill(socket_pid)
          }
        }
        SocketOwnerActorExited -> Nil
      }
    })
  Nil
}

fn schedule_heartbeat_check(
  subject: Subject(Message(message)),
  config: Config,
) -> Nil {
  let _timer =
    process.send_after(
      subject,
      config.heartbeat_timeout_ms / 2,
      CheckHeartbeats,
    )
  Nil
}

/// Milliseconds a newly spawned socket actor waits in `Booting` before
/// `BootTimedOut` stops it as unadmitted.
const socket_boot_timeout_ms = 5000

fn schedule_boot_check(subject: Subject(Message(message))) -> Nil {
  let _timer = process.send_after(subject, socket_boot_timeout_ms, BootTimedOut)
  Nil
}

fn schedule_work_recovery(subject: Subject(Message(message))) -> process.Timer {
  process.send_after(subject, 100, WorkRecoveryTick)
}

/// Handles a `WorkAvailable` wakeup by checking whether an active socket's
/// `SocketQueue` was closed with an admission error, stopping an unadmitted
/// booting actor on close, or draining the next item via `handle_queued_work`.
fn handle_available_work(
  state: State(model, message),
) -> actor.Next(State(model, message), Message(message)) {
  case state.role, work_queue.is_open(state.inbox) {
    SocketActorRole(phase: Active, ..), False ->
      case work_queue.close_reason(state.inbox) {
        Some(_) -> disconnect_socket_actor(state)
        None -> handle_queued_work(state)
      }
    SocketActorRole(phase: Booting, ..), False -> actor.stop()
    SocketActorRole(phase: Active, ..), True
    | SocketActorRole(phase: Booting, ..), True
    | SocketActorRole(phase: Closing, ..), _
    | RouterRole(..), _
    -> handle_queued_work(state)
  }
}

fn disconnect_socket_actor(
  state: State(model, message),
) -> actor.Next(State(model, message), Message(message)) {
  case state.role, dict.keys(state.sockets) {
    SocketActorRole(router:, workers:, ..), [socket_id] ->
      socket_turn(
        State(..state, role: SocketActorRole(router:, phase: Closing, workers:)),
        socket_id,
        SocketDisconnected(socket_id),
      )
    SocketActorRole(..), []
    | SocketActorRole(..), [_, _, ..]
    | RouterRole(..), _
    -> actor.stop()
  }
}

/// Dequeues and dispatches one item from `state.inbox` when no socket is
/// suspended and no stop is draining.
///
/// Releases the previous turn's `current_work` reservation first, re-queues a
/// `WorkAvailable` signal after each taken item or `Yielded` turn, and
/// delegates to `handle_suspended_work` while a socket is parked or stopping.
fn handle_queued_work(
  state: State(model, message),
) -> actor.Next(State(model, message), Message(message)) {
  let stopping_socket = case state.role {
    SocketActorRole(..) -> state.stopping
    RouterRole(..) -> False
  }
  use <- bool.lazy_guard(
    when: stopping_socket || dict.size(state.suspended) > 0,
    return: fn() { handle_suspended_work(state) },
  )
  case state.current_work {
    Some(reservation) -> work_queue.release(state.inbox, reservation)
    None -> Nil
  }
  let state = State(..state, current_work: None)
  case work_queue.take(state.inbox) {
    Error(work_queue.Yielded) -> {
      process.send(state.self_subject, WorkAvailable)
      actor.continue(state)
    }
    Error(work_queue.Empty) ->
      case state.role, work_queue.is_open(state.inbox) {
        RouterRole(socket_actors:, stop_reply: Some(reply), ..), _ ->
          case dict.is_empty(socket_actors) {
            True -> {
              process.send(reply, app_supervisor.StopCompleted)
              actor.stop()
            }
            False -> actor.continue(state)
          }
        SocketActorRole(phase: Active, ..), False ->
          disconnect_socket_actor(state)
        RouterRole(stop_reply: None, ..), _
        | SocketActorRole(phase: Active, ..), True
        | SocketActorRole(phase: Booting, ..), _
        | SocketActorRole(phase: Closing, ..), _
        -> actor.continue(state)
      }
    Ok(#(reservation, message)) -> {
      process.send(state.self_subject, WorkAvailable)
      let current = case is_worker_report(message) {
        True -> None
        False -> Some(reservation)
      }
      handle_message(State(..state, current_work: current), message)
    }
  }
}

/// Selectively pulls only broadcasts and `WorkerReport` items targeting a
/// currently awaited `WorkerWait` from `state.inbox` while the socket actor is
/// suspended or stopping, leaving all other work queued in FIFO order.
fn handle_suspended_work(
  state: State(model, message),
) -> actor.Next(State(model, message), Message(message)) {
  let waiting_workers =
    state.suspended
    |> dict.to_list
    |> list.filter_map(fn(entry) {
      case entry.1.waiting {
        WorkerWait(worker:, ..) -> Ok(#(entry.0, worker.pid))
        PresenceWait(..) -> Error(Nil)
      }
    })
  let next =
    work_queue.take_matching_for(state.inbox, waiting_workers, fn(message) {
      case message {
        Broadcast(..) | LocalBroadcast(..) -> True
        WorkerReport(socket_id, _, pid, _, _) ->
          list.contains(waiting_workers, #(socket_id, pid))
        AdmitSocket(..)
        | SocketDisconnected(..)
        | RouteDecoded(..)
        | RouteDecodedBinary(..)
        | HandleBinary(..)
        | AppInfo(..)
        | SocketBroadcast(..)
        | RemoteBroadcast(..)
        | CheckHeartbeats
        | GetStats(..)
        | PresenceAcknowledged(..)
        | PresenceOperationTimedOut(..)
        | Stop(..)
        | IndexJoin(..)
        | IndexLeave(..)
        | SocketConnected(..)
        | SocketTerminated(..)
        | SocketClosed(..)
        | RouterDown
        | SocketActorDown(..)
        | StopSocketActor
        | StopTimedOut
        | FinalizeForStop
        | StopPhaseDone(..)
        | WorkerDown(..)
        | WorkerTerminateTimedOut(..)
        | BootTimedOut
        | WorkAvailable
        | WorkRecoveryTick -> False
      }
    })
  case next {
    Error(Nil) -> actor.continue(state)
    Ok(#(reservation, message)) -> {
      let next = handle_message(state, message)
      case is_worker_report(message) {
        True -> Nil
        False -> work_queue.release(state.inbox, reservation)
      }
      process.send(state.self_subject, WorkAvailable)
      next
    }
  }
}

/// Top-level OTP actor message handler shared by the router (`RouterRole`) and
/// per-connection socket actors (`SocketActorRole`).
fn handle_message(
  state: State(model, message),
  message: Message(message),
) -> actor.Next(State(model, message), Message(message)) {
  case message {
    WorkAvailable -> handle_available_work(state)
    WorkRecoveryTick -> {
      work_queue.recover_active(state.inbox)
      consume_work_available(state.self_subject)
      handle_available_work(state)
    }
    AdmitSocket(
      owner,
      socket_id,
      send,
      send_binary,
      socket_codec,
      seed,
      close,
      admission,
      reply,
      actor_subject,
      actor_pid,
      actor_queue,
    ) ->
      handle_admit_socket(
        state,
        owner,
        socket_id,
        send,
        send_binary,
        socket_codec,
        seed,
        close,
        admission,
        reply,
        actor_subject,
        actor_pid,
        actor_queue,
      )
    // Socket-scoped work. A socket parked on a presence acknowledgement
    // queues its own messages instead of dispatching them, so its inbound
    // order survives the suspension; every other socket is unaffected.
    SocketDisconnected(socket_id)
    | RouteDecoded(socket_id, _)
    | RouteDecodedBinary(socket_id, _)
    | HandleBinary(socket_id, _)
    | AppInfo(socket_id, _)
    | WorkerReport(socket_id, _, _, _, _)
    | WorkerTerminateTimedOut(socket_id, _) ->
      case state.role {
        // The router stays on the inbound path, one send per message: its
        // turn is a match-and-forward, never an app callback.
        RouterRole(socket_actors:, ..) -> {
          forward_socket_work(state, socket_actors, socket_id, message)
          actor.continue(state)
        }
        SocketActorRole(..) -> socket_turn(state, socket_id, message)
      }
    // Only socket actors monitor workers, and each owns exactly one socket.
    WorkerDown(_) ->
      case state.role {
        RouterRole(..) -> actor.continue(state)
        SocketActorRole(..) ->
          case dict.keys(state.sockets) {
            [socket_id] -> socket_turn(state, socket_id, message)
            _ -> actor.continue(state)
          }
      }
    Broadcast(topic_name, event_name, payload, except) -> {
      let after = case state.role {
        // In a socket actor this is a delivery, not an origination: the
        // router already resolved the recipients (decision 1's hop) and
        // this actor encodes and sends for its own socket.
        SocketActorRole(..) -> {
          let #(state, _recipient_count) =
            local_broadcast(state, topic_name, event_name, payload, except)
          state
        }
        RouterRole(..) ->
          broadcast_with_pubsub(state, topic_name, event_name, payload, except)
      }
      after_socket_turn(state, after)
    }
    SocketBroadcast(topic_name, event_name, payload, except, inline_recipients) -> {
      let state =
        broadcast_from_router(
          state,
          topic_name,
          event_name,
          payload,
          except,
          inline_recipients,
        )
      actor.continue(state)
    }
    LocalBroadcast(topic_name, event_name, payload) -> {
      let state = broadcast_locally(state, topic_name, event_name, payload)
      actor.continue(state)
    }
    RemoteBroadcast(pubsub_message) ->
      // Crash boundary for processing exceptions, not payload validation or
      // protection against hostile peers. The payload relies on a shared wire
      // contract between trusted peers. See internal.rescue.
      case
        internal.rescue(fn() { handle_remote_broadcast(state, pubsub_message) })
      {
        Ok(next) -> actor.continue(next)
        Error(crash) -> {
          state.logger
          |> log.error("Remote broadcast dropped: malformed message", [
            #("crash", crash),
          ])
          actor.continue(state)
        }
      }
    CheckHeartbeats -> after_socket_turn(state, handle_check_heartbeats(state))
    PresenceAcknowledged(acknowledgement) ->
      after_socket_turn(
        state,
        handle_presence_acknowledgement(state, acknowledgement),
      )
    PresenceOperationTimedOut(socket_id, operation_id) ->
      after_socket_turn(
        state,
        handle_presence_timeout(state, socket_id, operation_id),
      )
    GetStats(reply) -> {
      // Answered entirely from the router's index; no socket actor is
      // polled, so counts may lag in-flight socket lifecycle messages —
      // the eventual consistency the stats API documents.
      let connected_sockets = case state.role {
        RouterRole(socket_actors:, ..) -> dict.size(socket_actors)
        SocketActorRole(..) -> 0
      }
      reply(StatsSnapshot(
        connected_sockets: connected_sockets,
        joined_socket_topic_pairs: state.topics
          |> dict.values
          |> list.fold(0, fn(total, ids) { total + set.size(ids) }),
        active_topics: dict.size(state.topics),
      ))
      actor.continue(state)
    }
    Stop(reply) ->
      case state.role {
        SocketActorRole(..) -> handle_stop(state, Some(reply))
        RouterRole(..) -> begin_router_stop(state, reply)
      }
    FinalizeForStop -> {
      let after = finalize_for_stop(state)
      case state.role, dict.keys(state.sockets), dict.is_empty(after.sockets) {
        // Cancelling a presence wait can finish a disconnect before phase two.
        SocketActorRole(router:, ..), [socket_id], True -> {
          process.send(router, SocketClosed(socket_id, process.self()))
          actor.stop()
        }
        SocketActorRole(router:, ..), _, _ -> {
          process.send(router, StopPhaseDone(process.self()))
          actor.continue(after)
        }
        RouterRole(..), _, _ -> actor.continue(after)
      }
    }
    StopPhaseDone(pid) ->
      case state.role {
        RouterRole(stop_outstanding: Some(outstanding), ..) as role -> {
          use <- bool.guard(
            when: !state.stopping || !set.contains(outstanding, pid),
            return: actor.continue(state),
          )
          let state =
            State(
              ..state,
              role: RouterRole(
                ..role,
                stop_outstanding: Some(set.delete(outstanding, pid)),
              ),
            )
          actor.continue(begin_stop_phase_two_if_ready(state))
        }
        RouterRole(stop_outstanding: None, ..) -> actor.continue(state)
        SocketActorRole(..) -> actor.continue(state)
      }
    StopSocketActor -> {
      // The router is waiting on `SocketClosed`, not on a reply, so the
      // teardown's own broadcasts reach it before the actor goes away.
      let socket_ids = dict.keys(state.sockets)
      let next = handle_stop(state, None)
      case state.role {
        RouterRole(..) -> Nil
        SocketActorRole(router:, ..) ->
          case socket_ids {
            [socket_id] ->
              process.send(router, SocketClosed(socket_id, process.self()))
            _ -> Nil
          }
      }
      next
    }
    StopTimedOut ->
      case state.role {
        RouterRole(stop_reply: None, ..) | SocketActorRole(..) ->
          actor.continue(state)
        RouterRole(socket_actors:, stop_reply: Some(reply), ..) -> {
          // Escalate rather than abandon: a teardown stuck in a
          // pathological app callback is killed so shutdown stays inside
          // `beryl.stop`'s budget without leaking the process.
          state.logger
          |> log.warn("Runtime stop: killing unresponsive socket actors", [
            #("socket_count", int.to_string(dict.size(socket_actors))),
          ])
          dict.values(socket_actors)
          |> list.each(fn(ref) {
            process.kill(ref.pid)
            let _closer = process.spawn_unlinked(ref.close)
            emit_abnormal_disconnect(state, ref, telemetry.ShutdownDisconnect)
          })
          process.send(reply, app_supervisor.StopIncomplete)
          actor.stop()
        }
      }
    IndexJoin(socket_id, pid, topic_name) -> {
      // Only index sockets this router admitted: a cast from an actor that
      // outlived a router restart must not plant a phantom entry. A
      // legitimate join is always preceded by the router's own insert, so
      // this never drops a real one.
      use <- bool.guard(
        when: !owns_socket(state, socket_id, pid),
        return: actor.continue(state),
      )
      actor.continue(add_topic_subscriber(state, socket_id, topic_name))
    }
    IndexLeave(socket_id, pid, topic_name) -> {
      use <- bool.guard(
        when: !owns_socket(state, socket_id, pid),
        return: actor.continue(state),
      )
      actor.continue(remove_topic_subscriber(state, socket_id, topic_name))
    }
    SocketConnected(socket_id, pid, connected_at) ->
      case state.role {
        SocketActorRole(..) -> actor.continue(state)
        RouterRole(socket_actors:, ..) as role ->
          case dict.get(socket_actors, socket_id) {
            Ok(ref) if ref.pid == pid && ref.connected_at == None -> {
              telemetry.emit(state.config.telemetry, telemetry.SocketConnected)
              actor.continue(
                State(
                  ..state,
                  role: RouterRole(
                    ..role,
                    socket_actors: dict.insert(
                      socket_actors,
                      socket_id,
                      SocketActorRef(..ref, connected_at: Some(connected_at)),
                    ),
                  ),
                ),
              )
            }
            Ok(_) | Error(Nil) -> actor.continue(state)
          }
      }
    SocketTerminated(socket_id, pid, duration, joined_channels, reason) ->
      case state.role {
        SocketActorRole(..) -> actor.continue(state)
        RouterRole(socket_actors:, ..) as role ->
          case dict.get(socket_actors, socket_id) {
            Ok(ref) if ref.pid == pid && ref.connected_at != None -> {
              telemetry.emit(
                state.config.telemetry,
                telemetry.SocketDisconnected(duration, joined_channels, reason),
              )
              actor.continue(
                State(
                  ..state,
                  role: RouterRole(
                    ..role,
                    socket_actors: dict.insert(
                      socket_actors,
                      socket_id,
                      SocketActorRef(..ref, connected_at: None),
                    ),
                  ),
                ),
              )
            }
            Ok(_) | Error(Nil) -> actor.continue(state)
          }
      }
    SocketClosed(socket_id, pid) -> {
      use <- bool.guard(
        when: !owns_socket(state, socket_id, pid),
        return: actor.continue(state),
      )
      remove_socket_actor(state, socket_id)
    }
    SocketActorDown(down) ->
      case state.role {
        SocketActorRole(..) -> actor.continue(state)
        RouterRole(socket_actors:, socket_monitors:, ..) ->
          handle_router_socket_actor_down(
            state,
            down,
            socket_actors,
            socket_monitors,
          )
      }
    RouterDown -> {
      sweep_runtime_presence(state.config.presence, process.self())
      actor.stop()
    }
    BootTimedOut ->
      case state.role {
        SocketActorRole(phase: Booting, ..) -> {
          state.logger
          |> log.warn("Socket actor stopping: never admitted", [])
          actor.stop()
        }
        SocketActorRole(phase: Active, ..)
        | SocketActorRole(phase: Closing, ..)
        | RouterRole(..) -> actor.continue(state)
      }
  }
}

fn owns_socket(
  state: State(model, message),
  socket_id: String,
  pid: Pid,
) -> Bool {
  case state.role {
    SocketActorRole(..) -> False
    RouterRole(socket_actors:, ..) ->
      case dict.get(socket_actors, socket_id) {
        Ok(ref) -> ref.pid == pid
        Error(Nil) -> False
      }
  }
}

fn handle_router_socket_actor_down(
  state: State(model, message),
  down: process.Down,
  socket_actors: Dict(String, SocketActorRef(message)),
  socket_monitors: Dict(process.Monitor, String),
) -> actor.Next(State(model, message), Message(message)) {
  case down {
    process.ProcessDown(monitor: monitor, ..) ->
      case
        {
          use socket_id <- result.try(dict.get(socket_monitors, monitor))
          use ref <- result.map(dict.get(socket_actors, socket_id))
          #(socket_id, ref)
        }
      {
        Ok(#(socket_id, ref)) if ref.admission_monitor == monitor -> {
          case atomic_token.cancel(ref.admission) {
            True -> process.kill(ref.pid)
            // Claimed admissions drain through the same coalesced close as
            // normal transport disconnects; cancelled ones can also close.
            False -> work_queue.close_target(state.inbox, socket_id)
          }
          actor.continue(state)
        }
        Ok(#(socket_id, ref)) -> {
          state.logger
          |> log.warn("Socket actor exited without reporting; sweeping", [
            #("socket_id", socket_id),
          ])
          let _closer = process.spawn_unlinked(ref.close)
          sweep_runtime_presence(state.config.presence, ref.pid)
          emit_abnormal_disconnect(state, ref, telemetry.SocketProcessDown)
          remove_socket_actor(state, socket_id)
        }
        // Already removed via `SocketClosed`, or never admitted.
        Error(Nil) -> actor.continue(state)
      }
    process.PortDown(..) -> actor.continue(state)
  }
}

fn emit_abnormal_disconnect(
  state: State(model, message),
  ref: SocketActorRef(message),
  reason: telemetry.DisconnectReason,
) -> Nil {
  use <- bool.guard(when: !state.config.telemetry, return: Nil)
  // A dead actor cannot report teardown measurements; use the router's
  // observation time and index, as documented in the observability guide.
  case ref.connected_at {
    None -> Nil
    Some(connected_at) ->
      telemetry.emit(
        True,
        telemetry.SocketDisconnected(
          duration: telemetry.duration_since(connected_at),
          joined_channels: set.size(ref.topics),
          reason: reason,
        ),
      )
  }
}

/// Unregisters `socket_id` from the router's `socket_actors`, `socket_monitors`,
/// `work_queue` target map, and `topics` index, sweeps any runtime-owned
/// presence entries for the socket actor PID, and advances shutdown phase two
/// (or completes `Stop` when no sockets remain).
fn remove_socket_actor(
  state: State(model, message),
  socket_id: String,
) -> actor.Next(State(model, message), Message(message)) {
  case state.role {
    SocketActorRole(..) -> actor.continue(state)
    RouterRole(socket_actors:, socket_monitors:, stop_reply:, stop_outstanding:) as role -> {
      work_queue.remove_target(state.inbox, socket_id)
      let #(topics, socket_monitors, stop_outstanding) = case
        dict.get(socket_actors, socket_id)
      {
        // Demonitoring flushes a `Down` already in the mailbox, so a normal
        // close can never be swept a second time as a crash.
        Ok(ref) -> {
          process.demonitor_process(ref.monitor)
          process.demonitor_process(ref.admission_monitor)
          sweep_runtime_presence(state.config.presence, ref.pid)
          #(
            ref.topics,
            socket_monitors
              |> dict.delete(ref.monitor)
              |> dict.delete(ref.admission_monitor),
            option.map(stop_outstanding, set.delete(_, ref.pid)),
          )
        }
        Error(Nil) -> #(set.new(), socket_monitors, stop_outstanding)
      }
      // Missing leaves remain here; late joins cannot pass owns_socket
      // after removal. Both indexes change together in each router turn.
      let state =
        set.to_list(topics)
        |> list.fold(state, fn(state, topic_name) {
          remove_topic_subscriber(state, socket_id, topic_name)
        })
      let socket_actors = dict.delete(socket_actors, socket_id)
      let state =
        State(
          ..state,
          role: RouterRole(
            ..role,
            socket_actors: socket_actors,
            socket_monitors: socket_monitors,
            stop_outstanding: stop_outstanding,
          ),
        )
      case stop_reply, dict.is_empty(socket_actors) {
        None, True | None, False -> actor.continue(state)
        Some(_), True -> handle_queued_work(state)
        Some(_), False -> {
          // A crash during drain phase one would otherwise leave the router
          // waiting on a `StopPhaseDone` that never arrives.
          actor.continue(begin_stop_phase_two_if_ready(state))
        }
      }
    }
  }
}

/// Transitions router shutdown from phase one (`FinalizeForStop`) to phase two
/// (`StopSocketActor`) once `stop_outstanding` empties.
fn begin_stop_phase_two_if_ready(
  state: State(model, message),
) -> State(model, message) {
  case state.role {
    SocketActorRole(..) | RouterRole(stop_outstanding: None, ..) -> state
    RouterRole(socket_actors:, stop_outstanding: Some(outstanding), ..) as role -> {
      use <- bool.guard(when: !set.is_empty(outstanding), return: state)
      dict.values(socket_actors)
      |> list.each(fn(ref) { process.send(ref.subject, StopSocketActor) })
      State(..state, role: RouterRole(..role, stop_outstanding: None))
    }
  }
}

/// Dispatches one socket-scoped message inside a socket actor, respecting any
/// active `Suspension`.
///
/// When `socket_id` is parked in `WorkerWait`, matching in-flight
/// `WorkerReport` items apply immediately (preserving close-time effects and
/// upgrading the close reason on crash/admission failure), and a `WorkerDown`
/// drains committed worker reports from `state.inbox` before resolving the
/// close. All other messages while parked are buffered in `State.queued`.
fn socket_turn(
  state: State(model, message),
  socket_id: String,
  message: Message(message),
) -> actor.Next(State(model, message), Message(message)) {
  case dict.get(state.suspended, socket_id) {
    Error(Nil) ->
      after_socket_turn(state, dispatch_socket_msg(state, socket_id, message))
    Ok(suspension) ->
      case suspension.waiting, message {
        WorkerWait(worker:, ..), WorkerDown(process.ProcessDown(pid:, ..))
          if worker.pid == pid
        -> {
          case take_worker_report(state.inbox, pid) {
            Ok(#(_, report)) ->
              socket_turn(
                enqueue_socket_msg(state, socket_id, message),
                socket_id,
                report,
              )
            Error(Nil) -> resume_or_queue(state, socket_id, suspension, message)
          }
        }
        WorkerWait(worker:, ..),
          WorkerReport(
            _,
            topic,
            pid,
            WorkerRan(effects, _, source, credit),
            reservation,
          )
          if worker.pid == pid
        ->
          apply_report_during_close(
            state,
            socket_id,
            suspension,
            topic,
            worker,
            Some(WorkerRan(effects, False, source, credit)),
            reservation,
          )
        WorkerWait(topic, worker, join_reference, _, continuation),
          WorkerReport(_, _, pid, WorkerCrashed(crash, _), reservation)
          if worker.pid == pid
        -> {
          state.logger
          |> log.error("Worker callback failed during close", [
            #("topic", topic),
            #("crash", crash),
          ])
          let suspension =
            Suspension(
              ..suspension,
              waiting: WorkerWait(
                topic,
                worker,
                join_reference,
                socket.Errored(crash),
                continuation,
              ),
            )
          apply_report_during_close(
            state,
            socket_id,
            suspension,
            topic,
            worker,
            None,
            reservation,
          )
        }
        WorkerWait(topic, worker, join_reference, _, continuation),
          WorkerReport(_, _, pid, WorkerAdmissionFailed(error, _), reservation)
          if worker.pid == pid
        -> {
          state.logger
          |> log.warn("Worker result rejected during close", [
            #("topic", topic),
            #("reason", overload.describe(error)),
          ])
          let suspension =
            Suspension(
              ..suspension,
              waiting: WorkerWait(
                topic,
                worker,
                join_reference,
                socket.AdmissionRejected(error),
                continuation,
              ),
            )
          apply_report_during_close(
            state,
            socket_id,
            suspension,
            topic,
            worker,
            None,
            reservation,
          )
        }
        PresenceWait(..), _
        | WorkerWait(..), WorkerReport(..)
        | WorkerWait(..), WorkerDown(..)
        | WorkerWait(..), AdmitSocket(..)
        | WorkerWait(..), SocketDisconnected(..)
        | WorkerWait(..), RouteDecoded(..)
        | WorkerWait(..), RouteDecodedBinary(..)
        | WorkerWait(..), HandleBinary(..)
        | WorkerWait(..), AppInfo(..)
        | WorkerWait(..), Broadcast(..)
        | WorkerWait(..), SocketBroadcast(..)
        | WorkerWait(..), LocalBroadcast(..)
        | WorkerWait(..), RemoteBroadcast(..)
        | WorkerWait(..), CheckHeartbeats
        | WorkerWait(..), GetStats(..)
        | WorkerWait(..), PresenceAcknowledged(..)
        | WorkerWait(..), PresenceOperationTimedOut(..)
        | WorkerWait(..), Stop(..)
        | WorkerWait(..), IndexJoin(..)
        | WorkerWait(..), IndexLeave(..)
        | WorkerWait(..), SocketConnected(..)
        | WorkerWait(..), SocketTerminated(..)
        | WorkerWait(..), SocketClosed(..)
        | WorkerWait(..), RouterDown
        | WorkerWait(..), SocketActorDown(..)
        | WorkerWait(..), StopSocketActor
        | WorkerWait(..), StopTimedOut
        | WorkerWait(..), FinalizeForStop
        | WorkerWait(..), StopPhaseDone(..)
        | WorkerWait(..), WorkerTerminateTimedOut(..)
        | WorkerWait(..), BootTimedOut
        | WorkerWait(..), WorkAvailable
        | WorkerWait(..), WorkRecoveryTick
        -> resume_or_queue(state, socket_id, suspension, message)
      }
  }
}

fn resume_or_queue(
  state: State(model, message),
  socket_id: String,
  suspension: Suspension(message),
  message: Message(message),
) -> actor.Next(State(model, message), Message(message)) {
  case resume_worker_close(state, socket_id, suspension, message) {
    Some(after) -> after_socket_turn(state, after)
    None -> actor.continue(enqueue_socket_msg(state, socket_id, message))
  }
}

fn apply_report_during_close(
  state: State(model, message),
  socket_id: String,
  suspension: Suspension(message),
  topic: String,
  worker: WorkerRef,
  report: Option(WorkerReport),
  reservation: Option(ReportReservation),
) -> actor.Next(State(model, message), Message(message)) {
  let reports = case report {
    Some(report) -> [StepWorkerReport(topic, report, ContinueDriving)]
    None -> []
  }
  let acknowledgements = case reservation {
    Some(reservation) -> [StepAcknowledgeWorker(worker.subject, reservation)]
    None -> []
  }
  let after =
    run(
      State(..state, suspended: dict.delete(state.suspended, socket_id)),
      socket_id,
      list.append(
        reports,
        list.append(acknowledgements, [
          StepRestoreWorkerWait(suspension),
        ]),
      ),
    )
  after_socket_turn(state, after)
}

fn after_socket_turn(
  before: State(model, message),
  after: State(model, message),
) -> actor.Next(State(model, message), Message(message)) {
  // Nested protocol runs share one suspension slot; finish their cleanup
  // before starting an encoding-failure teardown.
  let after =
    list.fold(dict.keys(after.sockets), after, fn(state, socket_id) {
      use <- bool.guard(
        when: dict.has_key(state.suspended, socket_id),
        return: state,
      )
      case encoding_failure(state, socket_id), state.role {
        Some(error), SocketActorRole(phase: Active, ..)
        | Some(error), SocketActorRole(phase: Booting, ..)
        -> run(state, socket_id, [StepTeardown(socket.EncodingFailed(error))])
        None, _
        | Some(_), SocketActorRole(phase: Closing, ..)
        | Some(_), RouterRole(..)
        -> state
      }
    })
  case dict.size(before.suspended) > 0 && dict.size(after.suspended) == 0 {
    True -> process.send(after.self_subject, WorkAvailable)
    False -> Nil
  }
  case after.role {
    RouterRole(..) -> actor.continue(after)
    SocketActorRole(router:, ..) ->
      case dict.keys(before.sockets) {
        [socket_id] ->
          case dict.has_key(after.sockets, socket_id) {
            True -> actor.continue(after)
            False -> {
              process.send(router, SocketClosed(socket_id, process.self()))
              actor.stop()
            }
          }
        _ -> actor.continue(after)
      }
  }
}

fn dispatch_socket_msg(
  state: State(model, message),
  socket_id: String,
  message: Message(message),
) -> State(model, message) {
  case message {
    SocketDisconnected(socket_id) ->
      handle_socket_disconnected(state, socket_id)
    RouteDecoded(socket_id, message) ->
      dispatch_inbound(state, socket_id, message, telemetry.TextMessage)
    RouteDecodedBinary(socket_id, message) ->
      dispatch_inbound(state, socket_id, message, telemetry.BinaryMessage)
    HandleBinary(socket_id, data) -> handle_binary_in(state, socket_id, data)
    AppInfo(socket_id, app_message) ->
      handle_app_info(state, socket_id, app_message)
    WorkerReport(socket_id, topic_name, pid, report, reservation) ->
      handle_worker_report(
        state,
        socket_id,
        topic_name,
        pid,
        report,
        reservation,
      )
    WorkerDown(down) -> handle_worker_down(state, socket_id, down)
    // Only meaningful while its socket is parked on that worker, which
    // `socket_turn` handles before dispatch; anything else is a late timer.
    WorkerTerminateTimedOut(..) -> state
    // Not socket-scoped, so never deferred to this dispatcher.
    AdmitSocket(..)
    | Broadcast(..)
    | SocketBroadcast(..)
    | LocalBroadcast(..)
    | RemoteBroadcast(..)
    | CheckHeartbeats
    | GetStats(..)
    | PresenceAcknowledged(..)
    | PresenceOperationTimedOut(..)
    | Stop(..)
    | StopSocketActor
    | StopTimedOut
    | FinalizeForStop
    | StopPhaseDone(..)
    | IndexJoin(..)
    | IndexLeave(..)
    | SocketConnected(..)
    | SocketTerminated(..)
    | SocketClosed(..)
    | SocketActorDown(..)
    | RouterDown
    | BootTimedOut
    | WorkAvailable
    | WorkRecoveryTick -> state
  }
}

fn enqueue_socket_msg(
  state: State(model, message),
  socket_id: String,
  message: Message(message),
) -> State(model, message) {
  let queue =
    dict.get(state.queued, socket_id)
    |> result.unwrap([])
  state.logger
  |> log.debug("Socket message queued: socket parked", [
    #("socket_id", socket_id),
  ])
  State(
    ..state,
    queued: dict.insert(state.queued, socket_id, [message, ..queue]),
  )
}

fn drain_queue(
  state: State(model, message),
  socket_id: String,
) -> State(model, message) {
  // Resuming one mutation can immediately park the socket on the next one;
  // its queue then has to keep waiting rather than jump the suspension.
  use <- bool.guard(
    when: dict.has_key(state.suspended, socket_id),
    return: state,
  )
  case dict.get(state.queued, socket_id) {
    Error(Nil) -> state
    Ok(queue) ->
      drain_messages(
        State(..state, queued: dict.delete(state.queued, socket_id)),
        socket_id,
        list.reverse(queue),
      )
  }
}

fn drain_messages(
  state: State(model, message),
  socket_id: String,
  messages: List(Message(message)),
) -> State(model, message) {
  case messages {
    [] -> state
    [message, ..rest] -> {
      let state = dispatch_socket_msg(state, socket_id, message)
      case dict.has_key(state.suspended, socket_id) {
        True -> {
          // Dispatch can defer WorkerDown behind a committed report. It must
          // resume before the remaining messages, stored newest first.
          let deferred = dict.get(state.queued, socket_id) |> result.unwrap([])
          let queue = list.fold(rest, deferred, list.prepend)
          State(..state, queued: dict.insert(state.queued, socket_id, queue))
        }
        False -> drain_messages(state, socket_id, rest)
      }
    }
  }
}

// ── Socket lifecycle ────────────────────────────────────────────────────────

fn reject_socket_work(
  state: State(model, message),
  ref: SocketActorRef(message),
  socket_id: String,
  error: overload.AdmissionError,
) -> Nil {
  use <- bool.guard(
    when: !work_queue.close_with_error(ref.queue, error),
    return: Nil,
  )
  state.logger
  |> log.warn("Socket closing: work admission rejected", [
    #("socket_id", socket_id),
    #("reason", overload.describe(error)),
  ])
  process.send(ref.subject, WorkAvailable)
  let _closer = process.spawn_unlinked(ref.close)
  Nil
}

fn forward_socket_work(
  state: State(model, message),
  sockets: Dict(String, SocketActorRef(message)),
  socket_id: String,
  message: Message(message),
) -> Nil {
  case dict.get(sockets, socket_id) {
    Error(Nil) -> Nil
    Ok(ref) ->
      case work_queue.send(ref.queue, message) {
        Ok(Nil) -> Nil
        Error(error) -> reject_socket_work(state, ref, socket_id, error)
      }
  }
}

fn sweep_runtime_presence(
  handle: Option(presence.Presence),
  owner: process.Pid,
) -> Nil {
  case handle {
    Some(handle) -> presence.untrack_runtime_owner_async(handle, owner)
    None -> Nil
  }
}

/// Executes phase one (in `RouterRole`) or phase two (in `SocketActorRole`) of
/// two-phase socket admission.
///
/// - **Router phase one**: verifies `owner`, `stopping`, token liveness, and
///   duplicate `socket_id`, monitors both `actor_pid` and the transport owner,
///   registers `actor_queue` as a queue target, and forwards `AdmitSocket`
///   without blocking.
/// - **Socket actor phase two**: runs `register_socket` (application `init`
///   plus atomic token claim), replies directly to the transport, transitions
///   `Booting -> Active` on success, or sends `SocketClosed` and stops on
///   failure.
fn handle_admit_socket(
  state: State(model, message),
  owner: process.Pid,
  socket_id: String,
  send: fn(String) -> Result(Nil, Nil),
  send_binary: fn(BitArray) -> Result(Nil, Nil),
  socket_codec: Option(Codec),
  seed: ConnectSeed,
  close: fn() -> Nil,
  admission: atomic_token.Token,
  reply: fn(Bool) -> Nil,
  actor_subject: Subject(Message(message)),
  actor_pid: process.Pid,
  actor_queue: work_queue.Queue(Message(message)),
) -> actor.Next(State(model, message), Message(message)) {
  case state.role {
    // Phase two of admission (ADR 0005). The router has already admitted
    // this socket atomically in its own turn; this actor runs the app
    // `init` and answers the transport directly.
    SocketActorRole(router:, phase: Booting, workers:) -> {
      let #(state, admitted) =
        register_socket(
          state,
          socket_id,
          send,
          send_binary,
          socket_codec,
          seed,
          close,
          admission,
        )
      reply(admitted)
      case admitted {
        True ->
          actor.continue(
            State(
              ..state,
              role: SocketActorRole(router:, phase: Active, workers:),
            ),
          )
        // Refused: the app `init` crashed, or the transport's wait timed
        // out and cancelled the token. The router already indexed this
        // actor, so unwind that entry on the way out.
        False -> {
          process.send(router, SocketClosed(socket_id, process.self()))
          actor.stop()
        }
      }
    }
    // A second admission for an actor that is already admitted or already
    // tearing down. Only one socket may ever register per actor, so this
    // is refused without running `init` again.
    SocketActorRole(phase: Active, ..) | SocketActorRole(phase: Closing, ..) -> {
      reply(False)
      actor.continue(state)
    }
    // The router's whole admission turn: the checks that must be atomic
    // with each other, one monitor-free insert, and a forward. It never
    // waits on the socket actor — the actor answers the transport itself,
    // so a slow or crashing `init` cannot block admission of other
    // sockets (and the router must never block on a socket actor).
    RouterRole(socket_actors:, socket_monitors:, ..) as role -> {
      use <- bool.lazy_guard(
        when: state.stopping
          || process.self() != owner
          || !atomic_token.pending_if_owner_alive(admission)
          || dict.has_key(socket_actors, socket_id),
        return: fn() {
          reply(False)
          process.send(actor_subject, StopSocketActor)
          actor.continue(state)
        },
      )
      // Monitor before forwarding: an actor that dies mid-registration
      // is swept by `SocketActorDown` instead of leaking its entry.
      let monitor = process.monitor(actor_pid)
      let admission_monitor = process.monitor(atomic_token.owner(admission))
      work_queue.register_target(state.inbox, socket_id, actor_queue)
      case
        work_queue.send(
          actor_queue,
          AdmitSocket(
            owner,
            socket_id,
            send,
            send_binary,
            socket_codec,
            seed,
            close,
            admission,
            reply,
            actor_subject,
            actor_pid,
            actor_queue,
          ),
        )
      {
        Error(error) -> {
          work_queue.remove_target(state.inbox, socket_id)
          state.logger
          |> log.warn("Socket registration rejected", [
            #("reason", overload.describe(error)),
          ])
          process.demonitor_process(monitor)
          process.demonitor_process(admission_monitor)
          reply(False)
          process.send(actor_subject, StopSocketActor)
          actor.continue(state)
        }
        Ok(Nil) -> {
          actor.continue(
            State(
              ..state,
              role: RouterRole(
                ..role,
                socket_actors: dict.insert(
                  socket_actors,
                  socket_id,
                  SocketActorRef(
                    actor_subject,
                    actor_pid,
                    monitor,
                    admission_monitor,
                    admission,
                    close,
                    actor_queue,
                    set.new(),
                    None,
                  ),
                ),
                socket_monitors: socket_monitors
                  |> dict.insert(monitor, socket_id)
                  |> dict.insert(admission_monitor, socket_id),
              ),
            ),
          )
        }
      }
    }
  }
}

fn initialize_socket(
  state: State(model, message),
  info: ConnectInfo(message),
) -> Result(#(model, List(Effect), work_queue.Reservation), Nil) {
  let init = state.init
  use #(model, effects) <- result.try(
    internal.rescue(fn() { init(info) })
    |> result.map_error(fn(crash) {
      state.logger
      |> log.error("Socket init crashed; socket not registered", [
        #("socket_id", info.socket_id),
        #("crash", crash),
      ])
    }),
  )
  use reservation <- result.map(
    admit_effects(state, effects, False, None)
    |> result.map_error(fn(error) {
      state.logger
      |> log.warn("Socket init result rejected", [
        #("reason", overload.describe(error)),
      ])
    }),
  )
  #(model, effects, reservation)
}

/// Runs application `init`, initializes `beryl_protocol.State`, claims
/// `admission` atomically if the transport owner is still alive, stores
/// `SocketState`, notifies the router with `SocketConnected`, and schedules
/// initial effects via `run`.
fn register_socket(
  state: State(model, message),
  socket_id: String,
  send: fn(String) -> Result(Nil, Nil),
  send_binary: fn(BitArray) -> Result(Nil, Nil),
  socket_codec: Option(Codec),
  seed: ConnectSeed,
  close: fn() -> Nil,
  admission: atomic_token.Token,
) -> #(State(model, message), Bool) {
  use <- bool.guard(
    when: !atomic_token.pending_if_owner_alive(admission),
    return: #(state, False),
  )
  let sender = make_socket_sender(state, socket_id)
  let info = socket.ConnectInfo(socket_id: socket_id, seed: seed, self: sender)
  let active_codec = option.unwrap(socket_codec, state.config.codec)
  case
    initialize_socket(state, info),
    new_protocol(state.config, active_codec)
  {
    Error(Nil), _ -> #(state, False)
    Ok(#(_, _, reservation)), Error(error) -> {
      work_queue.release(state.inbox, reservation)
      state.logger
      |> log.error("Socket protocol configuration rejected", [
        #("socket_id", socket_id),
        #("reason", protocol.describe_error(error)),
      ])
      #(state, False)
    }
    Ok(#(model, effects, reservation)), Ok(protocol) -> {
      use <- bool.lazy_guard(
        when: !atomic_token.claim_if_owner_alive(admission),
        return: fn() {
          work_queue.release(state.inbox, reservation)
          #(state, False)
        },
      )
      let socket =
        SocketState(
          id: socket_id,
          send: send,
          send_binary: send_binary,
          close: close,
          codec: active_codec,
          seed: case state.role {
            SocketActorRole(workers: Some(_), ..) -> seed
            SocketActorRole(workers: None, ..) | RouterRole(..) ->
              socket.empty_seed()
          },
          model: model,
          subscribed_topics: set.new(),
          protocol: protocol,
          join_operations: dict.new(),
          pending_replies: dict.new(),
          join_started_at: dict.new(),
          closing_topics: set.new(),
          teardown_reason: None,
          teardown_joined_channels: 0,
          presence_refs: dict.new(),
          workers: dict.new(),
          connected_at: telemetry_start(state),
        )
      state.logger
      |> log.info("Socket connected", [#("socket_id", socket_id)])
      let state =
        State(..state, sockets: dict.insert(state.sockets, socket_id, socket))
      case state.role {
        SocketActorRole(router:, ..) ->
          process.send(
            router,
            SocketConnected(socket_id, process.self(), socket.connected_at),
          )
        RouterRole(..) -> Nil
      }
      // Nothing is joined yet, so kicks cannot arise and pushes to
      // unjoined topics are dropped by the interpreter.
      let state =
        run(state, socket_id, [
          StepEffects(effects, None, [], ContinueDriving),
          StepReleaseWork(reservation),
        ])
      #(
        state,
        dict.has_key(state.sockets, socket_id)
          && work_queue.close_reason(state.inbox) == None,
      )
    }
  }
}

fn new_protocol(
  config: Config,
  active_codec: Codec,
) -> Result(protocol.State, protocol.Error) {
  use limits <- result.try(protocol_config(config))
  let limits =
    protocol.with_topicless_events(limits, codec.topicless_events(active_codec))
  let epoch =
    crypto.strong_random_bytes(24) |> bit_array.base64_url_encode(False)
  protocol.new(limits, epoch, monotonic_time_ms())
}

/// Translates `runtime.Config` limits into a validated `beryl_protocol.Config`.
///
/// Maps non-positive `max_joined_topics_per_socket` to `2^53 - 1` (unlimited)
/// and sets `max_pending` to `overload.max_items(config.socket_queue_limits)`.
@internal
pub fn protocol_config(
  config: Config,
) -> Result(protocol.Config, protocol.Error) {
  protocol.with_limits(
    protocol.config(),
    max_topic_bytes: int.max(0, config.max_topic_length),
    max_event_bytes: int.max(0, config.max_event_length),
    max_channels: case config.max_joined_topics_per_socket <= 0 {
      True -> 9_007_199_254_740_991
      False -> config.max_joined_topics_per_socket
    },
    max_pending: overload.max_items(config.socket_queue_limits),
    heartbeat_timeout_milliseconds: config.heartbeat_timeout_ms,
  )
}

fn protocol_reason(reason: StopReason) -> protocol.CloseReason {
  case reason {
    socket.Normal -> protocol.Normal
    socket.Shutdown -> protocol.Shutdown
    socket.HeartbeatTimeout -> protocol.HeartbeatTimeout
    socket.Errored(reason) -> protocol.Fault(reason)
    socket.AdmissionRejected(_) -> protocol.Fault("admission_rejected")
    socket.EncodingFailed(_) -> protocol.Fault("encoding_failed")
  }
}

fn host_reason(reason: protocol.CloseReason) -> StopReason {
  case reason {
    protocol.Normal -> socket.Normal
    protocol.Shutdown -> socket.Shutdown
    protocol.HeartbeatTimeout -> socket.HeartbeatTimeout
    protocol.Fault("pending_capacity") ->
      socket.AdmissionRejected(overload.Overloaded(overload.SocketQueue))
    protocol.Fault("admission_rejected") ->
      socket.AdmissionRejected(overload.Unavailable)
    protocol.Fault(reason) -> socket.Errored(reason)
  }
}

fn reject_protocol_transition(
  state: State(model, message),
  socket_id: String,
  error: protocol.Error,
) -> Nil {
  state.logger
  |> log.error("Protocol transition rejected; closing connection", [
    #("socket_id", socket_id),
    #("reason", protocol.describe_error(error)),
  ])
  close_socket_for_admission(state, socket_id, overload.Unavailable)
}

fn advance_protocol(
  state: State(model, message),
  socket_id: String,
  input: protocol.Input,
) -> #(State(model, message), List(protocol.Action)) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> #(state, [])
    Ok(socket) ->
      case protocol.step(socket.protocol, input, monotonic_time_ms()) {
        Error(error) -> {
          reject_protocol_transition(state, socket_id, error)
          #(state, [])
        }
        Ok(#(next, actions)) -> {
          let socket = SocketState(..socket, protocol: next)
          let #(socket, closing) = case
            protocol.close_reason(next),
            socket.teardown_reason
          {
            Some(reason), None -> #(
              SocketState(
                ..socket,
                teardown_reason: Some(host_reason(reason)),
                teardown_joined_channels: set.size(socket.subscribed_topics),
              ),
              True,
            )
            Some(_), Some(_) -> #(socket, True)
            None, Some(_) | None, None -> #(socket, False)
          }
          let state = store_socket(state, socket)
          let state = case closing, state.role {
            True, SocketActorRole(router:, workers:, ..) ->
              State(
                ..state,
                role: SocketActorRole(router:, phase: Closing, workers:),
              )
            True, RouterRole(..)
            | False, RouterRole(..)
            | False, SocketActorRole(..)
            -> state
          }
          #(state, actions)
        }
      }
  }
}

fn protocol_steps(
  actions: List(protocol.Action),
  started_at: Int,
  kind: telemetry.MessageKind,
) -> List(Step(message)) {
  list.map(actions, StepProtocol(_, started_at, kind))
}

fn apply_protocol_actions(
  state: State(model, message),
  socket_id: String,
  actions: List(protocol.Action),
) -> State(model, message) {
  run(state, socket_id, protocol_steps(actions, 0, telemetry.TextMessage))
}

fn execute_protocol_action(
  state: State(model, message),
  socket_id: String,
  action: protocol.Action,
  started_at: Int,
  kind: telemetry.MessageKind,
) -> Execution(model, message) {
  let skip = case action {
    protocol.CloseChannel(..) | protocol.CloseConnection(_) -> False
    protocol.DeliverJoin(..)
    | protocol.AdmitJoin(..)
    | protocol.Joined(..)
    | protocol.DeliverMessage(..)
    | protocol.Send(_)
    | protocol.Deadline(_) -> encoding_failure(state, socket_id) != None
  }
  use <- bool.guard(when: skip, return: Continue(state, []))
  case action {
    protocol.DeliverJoin(_, operation, topic_name, payload) -> {
      let metadata = {
        use socket <- result.try(dict.get(state.sockets, socket_id))
        use #(_, join_reference, ref) <- result.map(protocol.join_wire_key(
          socket.protocol,
          operation,
        ))
        #(
          join_reference,
          ref,
          dict.get(socket.join_started_at, topic_name)
            |> result.unwrap(started_at),
        )
      }
      case metadata {
        Error(Nil) -> Continue(state, [])
        Ok(#(join_reference, ref, started_at)) ->
          Continue(state, [
            StepDeliverJoin(
              topic_name,
              payload,
              join_reference,
              ref,
              started_at,
            ),
          ])
      }
    }
    protocol.AdmitJoin(_, operation, topic_name) -> {
      let #(state, accepted) = case
        admit_index(state, IndexJoin(socket_id, process.self(), topic_name))
      {
        Ok(Nil) -> #(state, True)
        Error(error) -> {
          close_socket_for_admission(state, socket_id, error)
          let state = halt_pending_worker(state, socket_id, topic_name)
          let state =
            remember_teardown(state, socket_id, socket.AdmissionRejected(error))
          #(state, False)
        }
      }
      let #(state, actions) =
        advance_protocol(
          state,
          socket_id,
          protocol.AdmissionFinished(operation, accepted),
        )
      Continue(state, protocol_steps(actions, started_at, kind))
    }
    protocol.Joined(_, topic_name) ->
      Continue(
        subscribe_socket(state, socket_id, topic_name)
          |> release_worker(socket_id, topic_name),
        [],
      )
    protocol.DeliverMessage(_, topic_name, event_name, payload, operation) ->
      deliver_client_message(
        state,
        socket_id,
        topic_name,
        event_name,
        payload,
        operation,
        started_at,
        kind,
      )
    protocol.CloseChannel(_, _, topic_name, reason) -> {
      let reason = case dict.get(state.sockets, socket_id) {
        Ok(socket) -> option.unwrap(socket.teardown_reason, host_reason(reason))
        Error(Nil) -> host_reason(reason)
      }
      execute_close_topic(state, socket_id, topic_name, reason, ContinueDriving)
    }
    protocol.Send(outbound) -> {
      let state = send_protocol_frame(state, socket_id, outbound)
      Continue(state, [])
    }
    protocol.CloseConnection(reason) ->
      case dict.get(state.sockets, socket_id) {
        Error(Nil) -> Continue(state, [])
        Ok(socket) ->
          Continue(state, [
            StepTeardownFinish(
              option.unwrap(socket.teardown_reason, host_reason(reason)),
              socket.connected_at,
              socket.teardown_joined_channels,
            ),
          ])
      }
    protocol.Deadline(_) -> Continue(state, [])
  }
}

fn send_protocol_frame(
  state: State(model, message),
  socket_id: String,
  outbound: protocol.Outbound,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) ->
      case outbound {
        protocol.ReplyMessage(join_reference, ref, topic_name, status, payload) -> {
          let status = case status {
            protocol.StatusOk -> codec.StatusOk
            protocol.StatusError -> codec.StatusError
          }
          send_status_reply(
            state,
            socket_id,
            topic_name,
            join_reference,
            ref,
            status,
            payload,
          )
        }
        protocol.PushMessage(topic_name, event_name, payload) ->
          send_push_frame(state, socket, topic_name, event_name, payload)
        protocol.TerminalMessage(join_reference, topic_name, reason) ->
          send_terminal_frame(
            state,
            socket_id,
            topic_name,
            join_reference,
            host_reason(reason),
          )
        protocol.HeartbeatReply(ref) -> {
          send_encoded_frame(state, socket, "__heartbeat__", "heartbeat", fn() {
            codec.encode_heartbeat_reply(socket.codec)(ref)
          })
        }
      }
  }
}

fn remember_teardown(
  state: State(model, message),
  socket_id: String,
  reason: StopReason,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) ->
      case socket.teardown_reason {
        Some(_) -> state
        None ->
          store_socket(
            state,
            SocketState(
              ..socket,
              teardown_reason: Some(reason),
              teardown_joined_channels: set.size(socket.subscribed_topics),
            ),
          )
      }
  }
}

fn validate_effects(
  effects: List(Effect),
  limits: overload.Limits,
) -> Result(Nil, overload.AdmissionError) {
  case list.drop(effects, overload.max_items(limits)) {
    [_, ..] -> Error(overload.ItemTooLarge(overload.CallbackBatch))
    [] ->
      work_queue.validate(
        effects,
        overload.max_bytes(limits),
        overload.CallbackBatch,
      )
  }
}

fn admit_effects(
  state: State(model, message),
  effects: List(Effect),
  generated_join: Bool,
  credit: Option(work_queue.Reservation),
) -> Result(work_queue.Reservation, overload.AdmissionError) {
  let counted = case generated_join {
    True -> list.drop(effects, 1)
    False -> effects
  }
  use _ <- result.try(validate_effects(counted, state.config.effect_limits))
  case credit {
    None -> work_queue.retain_output(state.inbox, effects)
    Some(reservation) ->
      work_queue.resize(state.inbox, reservation, effects)
      |> result.map(fn(_) { reservation })
  }
}

fn release_optional_work(
  queue: work_queue.Queue(message),
  credit: Option(work_queue.Reservation),
) -> Nil {
  case credit {
    Some(reservation) -> work_queue.release(queue, reservation)
    None -> Nil
  }
}

fn make_socket_sender(
  state: State(model, message),
  socket_id: String,
) -> socket.Sender(message) {
  let inbox = state.inbox
  socket.make_sender(
    fn(message) { work_queue.send(inbox, AppInfo(socket_id, message)) },
    fn() { work_queue.snapshot(inbox) },
  )
}

fn handle_socket_disconnected(
  state: State(model, message),
  socket_id: String,
) -> State(model, message) {
  let metadata = case dict.get(state.sockets, socket_id) {
    Ok(socket) ->
      list.append([#("socket_id", socket_id)], joined_topics_metadata(socket))
    Error(Nil) -> [#("socket_id", socket_id)]
  }
  state.logger |> log.info("Socket disconnected", metadata)
  run(state, socket_id, [StepTeardown(queue_close_reason(state))])
}

fn queue_close_reason(state: State(model, message)) -> StopReason {
  case work_queue.close_reason(state.inbox) {
    Some(error) -> socket.AdmissionRejected(error)
    None -> socket.Normal
  }
}

/// Maximum milliseconds the router waits for all socket actors to drain during
/// `Stop` before `StopTimedOut` force-kills stragglers and replies.
const stop_drain_timeout_ms = 2000

/// Initiates two-phase graceful shutdown on the router: broadcasts
/// `FinalizeForStop` to every indexed socket actor, arms `StopTimedOut` for
/// `stop_drain_timeout_ms`, and records `stop_outstanding` PIDs.
fn begin_router_stop(
  state: State(model, message),
  reply: Subject(app_supervisor.StopCompletion),
) -> actor.Next(State(model, message), Message(message)) {
  case state.role {
    SocketActorRole(..) -> handle_stop(state, Some(reply))
    RouterRole(socket_actors:, ..) as role -> {
      state.logger
      |> log.info("Runtime stopping", [
        #("socket_count", int.to_string(dict.size(socket_actors))),
      ])
      let refs = dict.values(socket_actors)
      refs
      |> list.each(fn(ref) { process.send(ref.subject, FinalizeForStop) })
      let _timer =
        process.send_after(
          state.timer_subject,
          stop_drain_timeout_ms,
          StopTimedOut,
        )
      let state =
        State(
          ..state,
          stopping: True,
          role: RouterRole(
            ..role,
            stop_reply: Some(reply),
            stop_outstanding: Some(
              refs |> list.map(fn(ref) { ref.pid }) |> set.from_list,
            ),
          ),
        )
      case dict.is_empty(socket_actors) {
        True -> handle_queued_work(state)
        False -> actor.continue(state)
      }
    }
  }
}

/// Finalizes active suspensions, runs `StepTeardown(socket.Shutdown)` for each
/// local socket, replies `StopCompleted` if requested, and stops the actor.
fn handle_stop(
  state: State(model, message),
  reply: Option(Subject(app_supervisor.StopCompletion)),
) -> actor.Next(State(model, message), Message(message)) {
  state.logger
  |> log.info("Runtime stopping", [
    #("socket_count", int.to_string(dict.size(state.sockets))),
  ])
  let state = finalize_for_stop(state)
  dict.keys(state.sockets)
  |> list.fold(state, fn(st, socket_id) {
    run(st, socket_id, [StepTeardown(socket.Shutdown)])
  })
  case reply {
    Some(reply) -> process.send(reply, app_supervisor.StopCompleted)
    None -> Nil
  }
  actor.stop()
}

/// Executes shutdown phase one inside a socket actor: marks `stopping = True`
/// and `phase = Closing`, resolves every parked `Suspension` without waiting
/// for new presence acknowledgments, releases `current_work`, and sweeps
/// `unacknowledged_tracks` in mailbox order.
fn finalize_for_stop(state: State(model, message)) -> State(model, message) {
  // From here on there is no runtime left to receive an acknowledgement,
  // so presence mutations are sent fire-and-forget and never suspend.
  let state = State(..state, stopping: True)
  // A socket actor is closing from here on, so a late `AdmitSocket` must
  // not run the application `init` behind the teardown.
  let state = case state.role {
    RouterRole(..) -> state
    SocketActorRole(router:, workers:, ..) ->
      State(..state, role: SocketActorRole(router:, phase: Closing, workers:))
  }
  let state =
    dict.keys(state.suspended)
    |> list.fold(state, fn(state, socket_id) {
      finalize_suspension(state, socket_id, None)
    })
  release_optional_work(state.inbox, state.current_work)
  let state = State(..state, current_work: None)
  // Tracks this runtime already gave up on can still be applied by the
  // presence actor, and their acknowledgements can no longer be
  // compensated once this actor stops — so their runtime-owned refs are
  // swept now, while there is still something to sweep them with. The sweep is
  // ordered behind the in-flight tracks themselves (same sender, same
  // mailbox), so it removes them rather than racing them.
  dict.keys(state.unacknowledged_tracks)
  |> list.fold(state, sweep_unacknowledged_track)
}

/// Resolves a parked `PresenceWait` (with `PresenceStopping`) or `WorkerWait`
/// (giving `on_terminate` up to `stop_worker_terminate_timeout_ms`) for
/// `socket_id`, then queues an async runtime-owner presence sweep.
fn finalize_suspension(
  state: State(model, message),
  socket_id: String,
  close_reason: Option(StopReason),
) -> State(model, message) {
  case dict.get(state.suspended, socket_id) {
    Error(Nil) -> state
    Ok(suspension) -> {
      let cancelled = process.cancel_timer(suspension.timer)
      let state =
        State(
          ..state,
          // The runtime-owned sweep below also removes anything an earlier,
          // already-timed-out track of this socket could still add.
          unacknowledged_tracks: dict.delete(
            state.unacknowledged_tracks,
            socket_id,
          ),
        )
      let state = case suspension.waiting {
        PresenceWait(operation:, ..) -> {
          state.logger
          |> log.warn("Presence operation finalized: runtime stopping", [
            #("socket_id", socket_id),
          ])
          let state =
            State(
              ..state,
              suspended: dict.delete(state.suspended, socket_id),
              queued: dict.delete(state.queued, socket_id),
            )
          finalize_cancelled_steps(
            finish_presence_operation(
              state,
              socket_id,
              operation,
              Error(PresenceStopping),
            ),
            socket_id,
            suspension.stack,
            close_reason,
          )
        }
        // The worker is already running `on_terminate`. The socket sent the
        // request when it started to wait. Give the worker the remaining
        // time, capped so the wait sits inside the stop drain. Then apply
        // its earlier results, answer the leave, and close the topic. Do
        // not handle other queued socket work because shutdown stops the
        // actor next.
        WorkerWait(worker:, ..) ->
          finalize_worker_wait(state, socket_id, suspension, worker, cancelled)
      }
      case state.config.presence {
        Some(handle) ->
          presence.untrack_runtime_owner_async(handle, process.self())
        None -> Nil
      }
      state
    }
  }
}

fn finalize_cancelled_steps(
  state: State(model, message),
  socket_id: String,
  stack: List(Step(message)),
  close_reason: Option(StopReason),
) -> State(model, message) {
  list.fold(stack, state, fn(state, step) {
    case step {
      StepAcknowledgeWorker(..) | StepReleaseWork(..) ->
        run(state, socket_id, [step])
      StepProtocol(protocol.CloseChannel(..), ..)
      | StepProtocol(protocol.CloseConnection(_), ..) ->
        run(state, socket_id, [step])
      StepEffects(continuation:, ..)
      | StepInput(continuation:, ..)
      | StepCloseTopic(continuation:, ..)
      | StepWorkerReport(continuation:, ..) ->
        finalize_cancelled_steps(
          state,
          socket_id,
          continuation_steps(continuation, [], None),
          close_reason,
        )
      StepCloseCleanup(topic, ref, reason, _, _, continuation) -> {
        let state =
          run(state, socket_id, [
            StepCloseCleanup(
              topic,
              ref,
              option.unwrap(close_reason, reason),
              [],
              None,
              ContinueDriving,
            ),
          ])
        finalize_cancelled_steps(
          state,
          socket_id,
          continuation_steps(continuation, [], None),
          close_reason,
        )
      }
      StepCloseFinish(topic, ref, reason, _, _, continuation) -> {
        let state =
          run(state, socket_id, [
            StepCloseFinish(
              topic,
              ref,
              option.unwrap(close_reason, reason),
              [],
              None,
              ContinueDriving,
            ),
          ])
        finalize_cancelled_steps(
          state,
          socket_id,
          continuation_steps(continuation, [], None),
          close_reason,
        )
      }
      StepRestoreWorkerWait(suspension) ->
        case suspension.waiting {
          WorkerWait(worker:, reason:, continuation:, ..) as waiting -> {
            let cancelled = process.cancel_timer(suspension.timer)
            let state =
              finalize_worker_wait(
                state,
                socket_id,
                Suspension(
                  ..suspension,
                  waiting: WorkerWait(
                    ..waiting,
                    reason: option.unwrap(close_reason, reason),
                    continuation: ContinueDriving,
                  ),
                  stack: [],
                ),
                worker,
                cancelled,
              )
            finalize_cancelled_steps(
              state,
              socket_id,
              list.append(
                continuation_steps(continuation, [], None),
                suspension.stack,
              ),
              close_reason,
            )
          }
          PresenceWait(..) ->
            finalize_cancelled_steps(
              state,
              socket_id,
              suspension.stack,
              close_reason,
            )
        }
      StepProtocol(..)
      | StepDeliverJoin(..)
      | StepBinaryTopics(..)
      | StepDrive(..)
      | StepTeardown(..)
      | StepTeardownFinish(..)
      | StepFinishUpdate(..)
      | StepObserverCredit(..) -> state
    }
  })
}

fn finalize_worker_wait(
  state: State(model, message),
  socket_id: String,
  suspension: Suspension(message),
  worker: WorkerRef,
  cancelled: process.Cancelled,
) -> State(model, message) {
  let budget = case cancelled {
    process.Cancelled(time_remaining:) ->
      int.min(time_remaining, stop_worker_terminate_timeout_ms)
    process.TimerNotFound -> 0
  }
  let #(state, message) =
    await_worker_terminated(
      state,
      socket_id,
      worker,
      monotonic_time_ms() + budget,
    )
  resume_worker_close(state, socket_id, suspension, message)
  |> option.unwrap(state)
}

fn exit_reason_to_string(reason: process.ExitReason) -> String {
  case reason {
    process.Normal -> "normal"
    process.Killed -> "killed"
    process.Abnormal(_) -> "abnormal"
  }
}

fn await_worker_terminated(
  state: State(model, message),
  socket_id: String,
  worker: WorkerRef,
  deadline: Int,
) -> #(State(model, message), Message(message)) {
  let #(reports, others) =
    dict.get(state.queued, socket_id)
    |> result.unwrap([])
    |> list.partition(is_worker_report_from(_, worker.pid))
  let state =
    State(..state, queued: dict.insert(state.queued, socket_id, others))
  let state =
    list.reverse(reports)
    |> list.fold(state, fn(state, message) {
      case is_worker_termination_report(message) {
        True -> state
        False -> apply_stopping_report(state, socket_id, worker, message)
      }
    })
  case list.find(reports, is_worker_termination_report) {
    Ok(message) -> #(state, message)
    Error(Nil) ->
      case take_worker_report(state.inbox, worker.pid) {
        Ok(#(_, WorkerReport(report: WorkerTerminated(..), ..) as message)) -> #(
          state,
          message,
        )
        Ok(#(_, message)) ->
          await_worker_terminated(
            apply_stopping_report(state, socket_id, worker, message),
            socket_id,
            worker,
            deadline,
          )
        Error(Nil) -> await_worker_message(state, socket_id, worker, deadline)
      }
  }
}

fn take_worker_report(
  inbox: work_queue.Queue(Message(message)),
  pid: Pid,
) -> Result(#(work_queue.Reservation, Message(message)), Nil) {
  work_queue.take_matching(inbox, is_worker_report_from(_, pid))
}

fn await_worker_message(
  state: State(model, message),
  socket_id: String,
  worker: WorkerRef,
  deadline: Int,
) -> #(State(model, message), Message(message)) {
  let awaited = worker.pid
  let received =
    process.new_selector()
    |> process.select_map(state.worker_reports, Ok)
    |> process.select_specific_monitor(worker.monitor, Error)
    |> process.selector_receive(int.max(0, deadline - monotonic_time_ms()))
  case received {
    Ok(Ok(WorkerReport(worker: pid, report:, ..) as message))
      if pid == awaited
    ->
      case report {
        WorkerTerminated(..) -> #(
          run(state, socket_id, take_committed_inbox_steps(state, worker)),
          message,
        )
        WorkerRan(..)
        | WorkerCrashed(..)
        | WorkerAdmissionFailed(..)
        | WorkerPresenceReady
        | WorkerObservationFailed(..) ->
          await_worker_terminated(
            apply_stopping_report(state, socket_id, worker, message),
            socket_id,
            worker,
            deadline,
          )
      }
    Ok(Ok(WorkerReport(..) as message)) ->
      await_worker_terminated(
        enqueue_socket_msg(state, socket_id, message),
        socket_id,
        worker,
        deadline,
      )
    Ok(Ok(AdmitSocket(..)))
    | Ok(Ok(SocketDisconnected(..)))
    | Ok(Ok(RouteDecoded(..)))
    | Ok(Ok(RouteDecodedBinary(..)))
    | Ok(Ok(HandleBinary(..)))
    | Ok(Ok(AppInfo(..)))
    | Ok(Ok(Broadcast(..)))
    | Ok(Ok(SocketBroadcast(..)))
    | Ok(Ok(LocalBroadcast(..)))
    | Ok(Ok(RemoteBroadcast(..)))
    | Ok(Ok(CheckHeartbeats))
    | Ok(Ok(GetStats(..)))
    | Ok(Ok(PresenceAcknowledged(..)))
    | Ok(Ok(PresenceOperationTimedOut(..)))
    | Ok(Ok(Stop(..)))
    | Ok(Ok(IndexJoin(..)))
    | Ok(Ok(IndexLeave(..)))
    | Ok(Ok(SocketConnected(..)))
    | Ok(Ok(SocketTerminated(..)))
    | Ok(Ok(SocketClosed(..)))
    | Ok(Ok(RouterDown))
    | Ok(Ok(SocketActorDown(..)))
    | Ok(Ok(StopSocketActor))
    | Ok(Ok(StopTimedOut))
    | Ok(Ok(FinalizeForStop))
    | Ok(Ok(StopPhaseDone(..)))
    | Ok(Ok(WorkerDown(..)))
    | Ok(Ok(WorkerTerminateTimedOut(..)))
    | Ok(Ok(BootTimedOut))
    | Ok(Ok(WorkAvailable))
    | Ok(Ok(WorkRecoveryTick)) ->
      await_worker_terminated(state, socket_id, worker, deadline)
    Ok(Error(down)) ->
      finish_dead_worker_reports(state, socket_id, worker, down)
    Error(Nil) -> #(state, WorkerTerminateTimedOut(socket_id, awaited))
  }
}

fn finish_dead_worker_reports(
  state: State(model, message),
  socket_id: String,
  worker: WorkerRef,
  down: process.Down,
) -> #(State(model, message), Message(message)) {
  case take_worker_report(state.inbox, worker.pid) {
    Error(Nil) -> #(state, WorkerDown(down))
    Ok(#(_, WorkerReport(report: WorkerTerminated(..), ..) as message)) -> #(
      state,
      message,
    )
    Ok(#(_, message)) ->
      finish_dead_worker_reports(
        apply_stopping_report(state, socket_id, worker, message),
        socket_id,
        worker,
        down,
      )
  }
}

fn apply_stopping_report(
  state: State(model, message),
  socket_id: String,
  worker: WorkerRef,
  message: Message(message),
) -> State(model, message) {
  run(state, socket_id, committed_worker_report_steps(worker, message))
}

fn committed_worker_report_steps(
  worker: WorkerRef,
  message: Message(message),
) -> List(Step(message)) {
  case message {
    WorkerReport(_, topic, _, report, reservation) -> {
      let report = case report {
        WorkerRan(effects, _, source, credit) ->
          WorkerRan(effects, False, source, credit)
        WorkerPresenceReady
        | WorkerObservationFailed(..)
        | WorkerCrashed(..)
        | WorkerAdmissionFailed(..)
        | WorkerTerminated(..) -> report
      }
      let acknowledgements = case reservation {
        Some(reservation) -> [
          StepAcknowledgeWorker(worker.subject, reservation),
        ]
        None -> []
      }
      [StepWorkerReport(topic, report, ContinueDriving), ..acknowledgements]
    }
    AdmitSocket(..)
    | SocketDisconnected(..)
    | RouteDecoded(..)
    | RouteDecodedBinary(..)
    | HandleBinary(..)
    | AppInfo(..)
    | Broadcast(..)
    | SocketBroadcast(..)
    | LocalBroadcast(..)
    | RemoteBroadcast(..)
    | CheckHeartbeats
    | GetStats(..)
    | PresenceAcknowledged(..)
    | PresenceOperationTimedOut(..)
    | Stop(..)
    | IndexJoin(..)
    | IndexLeave(..)
    | SocketConnected(..)
    | SocketTerminated(..)
    | SocketClosed(..)
    | RouterDown
    | SocketActorDown(..)
    | StopSocketActor
    | StopTimedOut
    | FinalizeForStop
    | StopPhaseDone(..)
    | WorkerDown(..)
    | WorkerTerminateTimedOut(..)
    | BootTimedOut
    | WorkAvailable
    | WorkRecoveryTick -> []
  }
}

fn take_committed_worker_report_steps(
  state: State(model, message),
  socket_id: String,
  worker: WorkerRef,
) -> #(State(model, message), List(Step(message))) {
  let #(queued, others) =
    dict.get(state.queued, socket_id)
    |> result.unwrap([])
    |> list.partition(is_worker_report_from(_, worker.pid))
  let state =
    State(..state, queued: case others {
      [] -> dict.delete(state.queued, socket_id)
      _ -> dict.insert(state.queued, socket_id, others)
    })
  let queued_steps =
    queued
    |> list.reverse
    |> list.flat_map(committed_worker_report_steps(worker, _))
  #(state, list.append(queued_steps, take_committed_inbox_steps(state, worker)))
}

fn take_committed_inbox_steps(
  state: State(model, message),
  worker: WorkerRef,
) -> List(Step(message)) {
  case take_worker_report(state.inbox, worker.pid) {
    Error(Nil) -> []
    Ok(#(_, message)) ->
      list.append(
        committed_worker_report_steps(worker, message),
        take_committed_inbox_steps(state, worker),
      )
  }
}

fn sweep_unacknowledged_track(
  state: State(model, message),
  socket_id: String,
) -> State(model, message) {
  state.logger
  |> log.warn("Presence track abandoned: runtime stopping", [
    #("socket_id", socket_id),
  ])
  case state.config.presence {
    Some(handle) -> presence.untrack_runtime_owner_async(handle, process.self())
    None -> Nil
  }
  State(
    ..state,
    unacknowledged_tracks: dict.delete(state.unacknowledged_tracks, socket_id),
  )
}

// ── Heartbeats ──────────────────────────────────────────────────────────────

fn handle_heartbeat(
  state: State(model, message),
  socket_id: String,
  ref: Option(String),
) -> State(model, message) {
  let #(state, actions) =
    advance_protocol(
      state,
      socket_id,
      protocol.Receive(protocol.Heartbeat(ref)),
    )
  state.logger
  |> log.debug("Heartbeat handled", [
    #("socket_id", socket_id),
    #("ref", option_to_log_string(ref)),
  ])
  apply_protocol_actions(state, socket_id, actions)
}

fn handle_check_heartbeats(
  state: State(model, message),
) -> State(model, message) {
  use <- bool.guard(when: state.stopping, return: state)
  let state =
    list.fold(dict.keys(state.sockets), state, fn(state, socket_id) {
      // Presence waits retain the host's time-limited deferral before eviction.
      use <- bool.guard(
        when: dict.has_key(state.suspended, socket_id),
        return: state,
      )
      let #(state, actions) =
        advance_protocol(state, socket_id, protocol.CheckDeadline)
      run(
        state,
        socket_id,
        protocol_steps(actions, 0, telemetry.HeartbeatMessage),
      )
    })
  schedule_heartbeat_check(state.self_subject, state.config)
  state
}

// ── Inbound decoding and dispatch ───────────────────────────────────────────

fn dispatch_inbound(
  state: State(model, message),
  socket_id: String,
  message: codec.Inbound,
  message_kind: telemetry.MessageKind,
) -> State(model, message) {
  let message_topic = codec.inbound_topic(message)
  let message_reference = codec.inbound_reference(message)
  case codec.inbound_kind(message) {
    codec.Join -> {
      let started_at = telemetry_start(state)
      case
        is_valid_topic(message_topic, state.config)
        && !is_reserved_topic(message_topic)
      {
        True ->
          handle_join(
            state,
            socket_id,
            message_topic,
            codec.inbound_payload(message),
            codec.inbound_join_reference(message),
            message_reference,
            started_at,
          )
        False -> reject_invalid_join(state, socket_id, message, started_at)
      }
    }
    codec.Leave -> {
      let started_at = telemetry_start(state)
      use state <- with_message_rate_limit(
        state,
        socket_id,
        fn() { [#("kind", "leave")] },
        started_at,
        message_kind,
      )
      case is_valid_topic(message_topic, state.config) {
        False -> {
          state.logger
          |> log.debug("Leave dropped: invalid topic", [
            #("socket_id", socket_id),
            #("topic", message_topic),
          ])
          state
        }
        True ->
          handle_leave(
            state,
            socket_id,
            message_topic,
            codec.inbound_join_reference(message),
            message_reference,
          )
      }
    }
    codec.Heartbeat -> {
      let started_at = telemetry_start(state)
      use state <- with_message_rate_limit(
        state,
        socket_id,
        fn() { [#("kind", "heartbeat")] },
        started_at,
        telemetry.HeartbeatMessage,
      )
      let state = handle_heartbeat(state, socket_id, message_reference)
      emit_message_stop(
        state,
        started_at,
        telemetry.HeartbeatMessage,
        telemetry.MessageHandled,
        telemetry.NotApplicable,
      )
      state
    }
    codec.Event(event_name) -> {
      let started_at = telemetry_start(state)
      use state <- with_message_rate_limit(
        state,
        socket_id,
        fn() {
          [
            #("topic", message_topic),
            #("event", event_name),
          ]
        },
        started_at,
        message_kind,
      )
      let resolved = resolve_event_topic(state, socket_id, message_topic)
      case
        is_valid_topic(resolved, state.config),
        is_valid_event(event_name, state.config)
      {
        True, True ->
          handle_in_subscribed(
            state,
            socket_id,
            resolved,
            event_name,
            codec.inbound_payload(message),
            codec.inbound_join_reference(message),
            message_reference,
            started_at,
            message_kind,
          )
        False, True | False, False -> {
          state.logger
          |> log.debug("Event dropped: invalid topic", [
            #("socket_id", socket_id),
            #("topic", message_topic),
            #("event", event_name),
          ])
          emit_message_stop(
            state,
            started_at,
            message_kind,
            telemetry.MessageInvalid,
            telemetry.NotApplicable,
          )
          state
        }
        True, False -> {
          state.logger
          |> log.debug("Event dropped: invalid event", [
            #("socket_id", socket_id),
            #("topic", message_topic),
            #("event", event_name),
          ])
          emit_message_stop(
            state,
            started_at,
            message_kind,
            telemetry.MessageInvalid,
            telemetry.NotApplicable,
          )
          state
        }
      }
    }
  }
}

fn resolve_event_topic(
  state: State(model, message),
  socket_id: String,
  requested: String,
) -> String {
  case dict.get(state.sockets, socket_id) {
    Ok(socket) -> protocol.resolve_topic(socket.protocol, requested)
    Error(Nil) -> requested
  }
}

fn is_valid_topic(topic_name: String, config: Config) -> Bool {
  protocol.topic_allowed(topic_name, config.max_topic_length)
}

fn is_reserved_topic(topic_name: String) -> Bool {
  protocol.reserved_topic(topic_name)
}

fn is_valid_event(event_name: String, config: Config) -> Bool {
  protocol.event_allowed(event_name, config.max_event_length)
}

fn with_message_rate_limit(
  state: State(model, message),
  socket_id: String,
  metadata: fn() -> List(#(String, String)),
  started_at: Int,
  kind: telemetry.MessageKind,
  next: fn(State(model, message)) -> State(model, message),
) -> State(model, message) {
  let #(state, allowed) = check_message_rate(state, socket_id)
  case allowed {
    False -> {
      state.logger
      |> log.rejection("Message rate limited", fn() {
        [#("socket_id", socket_id), ..metadata()]
      })
      emit_message_stop(
        state,
        started_at,
        kind,
        telemetry.MessageRateLimited,
        telemetry.NotApplicable,
      )
      state
    }
    True -> next(state)
  }
}

fn reject_invalid_join(
  state: State(model, message),
  socket_id: String,
  message: codec.Inbound,
  started_at: Int,
) -> State(model, message) {
  state.logger
  |> log.rejection("Join rejected: invalid topic", fn() {
    [
      #("socket_id", socket_id),
      #("topic", codec.inbound_topic(message)),
    ]
  })
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> {
      emit_join_stop(state, started_at, telemetry.JoinSocketMissing)
      state
    }
    Ok(socket) -> {
      let state =
        send_encoded_frame(
          state,
          socket,
          codec.inbound_topic(message),
          "reply",
          fn() {
            codec.encode_reply(socket.codec)(
              codec.inbound_join_reference(message),
              codec.inbound_reference(message),
              codec.inbound_topic(message),
              codec.StatusError,
              error_reason("invalid_topic"),
            )
          },
        )
      emit_join_stop(state, started_at, telemetry.JoinInvalidTopic)
      state
    }
  }
}

// ── Joins ───────────────────────────────────────────────────────────────────

fn handle_join(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  payload: Dynamic,
  join_reference: Option(String),
  ref: Option(String),
  started_at: Int,
) -> State(model, message) {
  let #(state, join_allowed) = check_join_rate(state, socket_id)
  case join_allowed {
    False -> {
      state.logger
      |> log.rejection("Join rate limited", fn() {
        [
          #("socket_id", socket_id),
          #("topic", topic_name),
        ]
      })
      let state =
        send_error_reply(
          state,
          socket_id,
          topic_name,
          join_reference,
          ref,
          error_reason("rate_limited"),
        )
      emit_join_stop(state, started_at, telemetry.JoinRateLimited)
      state
    }
    True ->
      handle_join_inner(
        state,
        socket_id,
        topic_name,
        payload,
        join_reference,
        ref,
        started_at,
      )
  }
}

fn handle_join_inner(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  payload: Dynamic,
  join_reference: Option(String),
  ref: Option(String),
  started_at: Int,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> {
      state.logger
      |> log.rejection("Join ignored", fn() {
        [
          #("socket_id", socket_id),
          #("topic", topic_name),
          #("reason", "socket_not_found"),
        ]
      })
      emit_join_stop(state, started_at, telemetry.JoinSocketMissing)
      state
    }
    Ok(socket) -> {
      let state =
        store_socket(
          state,
          SocketState(
            ..socket,
            join_started_at: dict.insert(
              socket.join_started_at,
              topic_name,
              started_at,
            ),
          ),
        )
      let limited = !protocol.can_join(socket.protocol, topic_name)
      let #(state, actions) =
        advance_protocol(
          state,
          socket_id,
          protocol.Receive(protocol.Join(
            topic_name,
            payload,
            join_reference,
            ref,
          )),
        )
      let state = discard_finished_join_timing(state, socket_id, topic_name)
      let rejection_metadata = fn() {
        [
          #("socket_id", socket_id),
          #("topic", topic_name),
        ]
      }
      case limited {
        True -> {
          state.logger
          |> log.rejection(
            "Join rejected: topic cap exceeded",
            rejection_metadata,
          )
          emit_join_stop(state, started_at, telemetry.JoinTopicLimit)
        }
        False -> Nil
      }
      run(
        state,
        socket_id,
        protocol_steps(actions, started_at, telemetry.TextMessage),
      )
    }
  }
}

fn discard_finished_join_timing(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) -> {
      use <- bool.guard(
        when: result.is_ok(protocol.pending_join(socket.protocol, topic_name))
          || result.is_ok(protocol.pending_cleanup(socket.protocol, topic_name)),
        return: state,
      )
      store_socket(
        state,
        SocketState(
          ..socket,
          join_started_at: dict.delete(socket.join_started_at, topic_name),
        ),
      )
    }
  }
}

// ── Leaves ──────────────────────────────────────────────────────────────────

fn handle_leave(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  message_join_ref: Option(String),
  ref: Option(String),
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Ok(socket) -> {
      case is_stale_join_ref(socket, topic_name, message_join_ref) {
        True ->
          state.logger
          |> log.rejection("Leave dropped: stale join_ref", fn() {
            [
              #("socket_id", socket_id),
              #("topic", topic_name),
            ]
          })
        False -> Nil
      }
    }
    Error(Nil) -> Nil
  }
  let #(state, actions) =
    advance_protocol(
      state,
      socket_id,
      protocol.Receive(protocol.Leave(topic_name, message_join_ref, ref)),
    )
  run(state, socket_id, protocol_steps(actions, 0, telemetry.TextMessage))
}

fn is_stale_join_ref(
  socket: SocketState(model, message),
  topic_name: String,
  message_join_ref: Option(String),
) -> Bool {
  protocol.stale_join_reference(socket.protocol, topic_name, message_join_ref)
}

// ── Client messages ─────────────────────────────────────────────────────────

fn handle_in_subscribed(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  event_name: String,
  payload: Dynamic,
  message_join_ref: Option(String),
  ref: Option(String),
  started_at: Int,
  kind: telemetry.MessageKind,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> {
      state.logger
      |> log.rejection("Inbound message ignored", fn() {
        [
          #("socket_id", socket_id),
          #("topic", topic_name),
          #("event", event_name),
          #("reason", "socket_not_found"),
        ]
      })
      emit_message_stop(
        state,
        started_at,
        kind,
        telemetry.MessageSocketMissing,
        telemetry.NotApplicable,
      )
      state
    }
    Ok(socket) ->
      case result.is_ok(protocol.channel(socket.protocol, topic_name)) {
        False ->
          reject_unjoined_event(
            state,
            socket,
            socket_id,
            topic_name,
            event_name,
            ref,
            started_at,
            kind,
          )
        True ->
          case is_stale_join_ref(socket, topic_name, message_join_ref) {
            True -> {
              state.logger
              |> log.debug("Inbound message dropped: stale join_ref", [
                #("socket_id", socket_id),
                #("topic", topic_name),
                #("event", event_name),
              ])
              emit_message_stop(
                state,
                started_at,
                kind,
                telemetry.MessageStale,
                telemetry.NotApplicable,
              )
              state
            }
            False ->
              handle_in_rate_limited(
                state,
                socket,
                socket_id,
                topic_name,
                event_name,
                payload,
                ref,
                started_at,
                kind,
              )
          }
      }
  }
}

fn reject_unjoined_event(
  state: State(model, message),
  _socket: SocketState(model, message),
  socket_id: String,
  topic_name: String,
  event_name: String,
  ref: Option(String),
  started_at: Int,
  kind: telemetry.MessageKind,
) -> State(model, message) {
  state.logger
  |> log.rejection("Inbound message rejected", fn() {
    [
      #("socket_id", socket_id),
      #("topic", topic_name),
      #("event", event_name),
      #("reason", "topic_not_joined"),
    ]
  })
  let #(state, actions) =
    advance_protocol(
      state,
      socket_id,
      protocol.Receive(protocol.Message(
        topic_name,
        event_name,
        dynamic.nil(),
        None,
        ref,
      )),
    )
  emit_message_stop(
    state,
    started_at,
    kind,
    telemetry.MessageUnjoined,
    telemetry.NotApplicable,
  )
  run(state, socket_id, protocol_steps(actions, started_at, kind))
}

fn handle_in_rate_limited(
  state: State(model, message),
  socket: SocketState(model, message),
  socket_id: String,
  topic_name: String,
  event_name: String,
  payload: Dynamic,
  ref: Option(String),
  started_at: Int,
  kind: telemetry.MessageKind,
) -> State(model, message) {
  let #(state, allowed) = check_channel_rate(state, socket_id, topic_name)
  case allowed {
    False -> {
      state.logger
      |> log.rejection("Channel rate limited", fn() {
        [
          #("socket_id", socket_id),
          #("topic", topic_name),
        ]
      })
      emit_message_stop(
        state,
        started_at,
        kind,
        telemetry.MessageRateLimited,
        telemetry.NotApplicable,
      )
      state
    }
    True ->
      route_inbound_message(
        state,
        socket,
        socket_id,
        topic_name,
        event_name,
        payload,
        ref,
        started_at,
        kind,
      )
  }
}

fn route_inbound_message(
  state: State(model, message),
  _socket: SocketState(model, message),
  socket_id: String,
  topic_name: String,
  event_name: String,
  payload: Dynamic,
  ref: Option(String),
  started_at: Int,
  kind: telemetry.MessageKind,
) -> State(model, message) {
  state.logger
  |> log.debug("Inbound message routed", [
    #("socket_id", socket_id),
    #("topic", topic_name),
    #("event", event_name),
    #("ref", option_to_log_string(ref)),
  ])
  let #(state, actions) =
    advance_protocol(
      state,
      socket_id,
      protocol.Receive(protocol.Message(
        topic_name,
        event_name,
        payload,
        None,
        ref,
      )),
    )
  case actions {
    [protocol.Send(protocol.ReplyMessage(_, _, _, protocol.StatusError, _)), ..] -> {
      state.logger
      |> log.rejection(
        "Inbound message rejected: reply ref already outstanding",
        fn() {
          [
            #("socket_id", socket_id),
            #("topic", topic_name),
            #("event", event_name),
          ]
        },
      )
      emit_message_stop(
        state,
        started_at,
        kind,
        telemetry.MessageInvalid,
        telemetry.NotApplicable,
      )
    }
    _ -> Nil
  }
  run(state, socket_id, protocol_steps(actions, started_at, kind))
}

fn deliver_client_message(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  event_name: String,
  payload: Dynamic,
  operation: Option(protocol.Operation(protocol.ReplyKind)),
  started_at: Int,
  kind: telemetry.MessageKind,
) -> Execution(model, message) {
  let registered = case operation {
    Some(operation) ->
      register_reply_reference(state, socket_id, topic_name, operation)
    None -> Ok(#(state, None))
  }
  case registered {
    Error(error) -> {
      state.logger
      |> log.warn("Socket closing: reply reference admission rejected", [
        #("socket_id", socket_id),
        #("reason", overload.describe(error)),
      ])
      Continue(state, [StepTeardown(socket.AdmissionRejected(error))])
    }
    Ok(#(state, reply_reference)) ->
      Continue(state, [
        StepInput(
          socket.Message(
            topic: topic_name,
            event: event_name,
            payload: payload,
            reference: reply_reference,
          ),
          MessageSource(topic_name, kind, started_at),
          ContinueDriving,
        ),
      ])
  }
}

// ── Binary frames ───────────────────────────────────────────────────────────

fn handle_binary_in(
  state: State(model, message),
  socket_id: String,
  data: BitArray,
) -> State(model, message) {
  let active_codec = case dict.get(state.sockets, socket_id) {
    Ok(socket) -> socket.codec
    Error(Nil) -> state.config.codec
  }
  case codec.decode_binary(active_codec) {
    Some(decode_binary) ->
      case decode_binary(data) {
        Error(error) -> {
          state.logger
          |> log.rejection(
            "Failed to decode binary wire protocol message",
            fn() {
              [
                #("socket_id", socket_id),
                #("error", codec.format_decode_error(error)),
              ]
            },
          )
          state
        }
        Ok(message) ->
          dispatch_inbound(state, socket_id, message, telemetry.BinaryMessage)
      }
    None -> handle_undecoded_binary_in(state, socket_id, data)
  }
}

fn handle_undecoded_binary_in(
  state: State(model, message),
  socket_id: String,
  data: BitArray,
) -> State(model, message) {
  let started_at = telemetry_start(state)
  let #(state, allowed) = check_message_rate(state, socket_id)
  case allowed, dict.get(state.sockets, socket_id) {
    False, Ok(_) | False, Error(Nil) -> {
      state.logger
      |> log.rejection("Binary message rate limited", fn() {
        [#("socket_id", socket_id)]
      })
      emit_message_stop(
        state,
        started_at,
        telemetry.BinaryMessage,
        telemetry.MessageRateLimited,
        telemetry.NotApplicable,
      )
      state
    }
    True, Error(Nil) -> {
      state.logger
      |> log.rejection("Binary message ignored", fn() {
        [
          #("socket_id", socket_id),
          #("reason", "socket_not_found"),
        ]
      })
      emit_message_stop(
        state,
        started_at,
        telemetry.BinaryMessage,
        telemetry.MessageSocketMissing,
        telemetry.NotApplicable,
      )
      state
    }
    True, Ok(socket) -> {
      // Fan the raw frame out to every joined topic, in sorted order for
      // determinism. Subscription is re-checked per topic as the fan-out
      // runs (see `StepBinaryTopics`): an earlier delivery may have closed
      // it or stopped the socket, and a presence effect in one topic's
      // handler suspends the remaining topics rather than racing ahead.
      let topics =
        set.to_list(socket.subscribed_topics)
        |> list.sort(string.compare)
      case topics {
        [] -> {
          emit_message_stop(
            state,
            started_at,
            telemetry.BinaryMessage,
            telemetry.MessageUnjoined,
            telemetry.NotApplicable,
          )
          state
        }
        _ -> run(state, socket_id, [StepBinaryTopics(topics, data, started_at)])
      }
    }
  }
}

// ── Server-side info ────────────────────────────────────────────────────────

fn handle_app_info(
  state: State(model, message),
  socket_id: String,
  message: message,
) -> State(model, message) {
  let started_at = telemetry_start(state)
  case dict.has_key(state.sockets, socket_id) {
    False -> {
      state.logger
      |> log.debug("Info dropped", [
        #("socket_id", socket_id),
        #("reason", "socket_not_found"),
      ])
      emit_message_stop(
        state,
        started_at,
        telemetry.InfoMessage,
        telemetry.MessageSocketMissing,
        telemetry.NotApplicable,
      )
      state
    }
    True ->
      run(state, socket_id, [
        StepInput(socket.Info(message), InfoSource(started_at), ContinueDriving),
      ])
  }
}

// ── The step machine ────────────────────────────────────────────────────────
//
// A socket's pending work — the rest of an effect list, the topics a
// teardown still has to close, the terminal frame a close still owes — is
// reified as a stack of `Step`s instead of living on the actor's call
// stack. That is what lets one socket park on an asynchronous presence
// mutation without parking the runtime: its remaining stack moves into
// `State.suspended` and is resumed, in the exact same order, when the
// acknowledgement arrives.

/// Evaluates `stack` in LIFO order for `socket_id`, prepending returned
/// sub-steps on `Continue` and saving the remaining stack in `State.suspended`
/// on `Await`.
fn run(
  state: State(model, message),
  socket_id: String,
  stack: List(Step(message)),
) -> State(model, message) {
  case stack {
    [] -> state
    [step, ..rest] ->
      case execute_step(state, socket_id, step) {
        Continue(state, steps) ->
          run(state, socket_id, list.append(steps, rest))
        Await(state, waiting, timer, steps) ->
          State(
            ..state,
            suspended: dict.insert(
              state.suspended,
              socket_id,
              Suspension(
                waiting: waiting,
                timer: timer,
                stack: list.append(steps, rest),
              ),
            ),
          )
      }
  }
}

/// Dispatches one `Step` for `socket_id`, returning `Continue` with follow-up
/// steps or `Await` to park the socket on an asynchronous wait condition.
fn execute_step(
  state: State(model, message),
  socket_id: String,
  step: Step(message),
) -> Execution(model, message) {
  case step {
    StepProtocol(action, started_at, kind) ->
      execute_protocol_action(state, socket_id, action, started_at, kind)
    StepEffects(effects, pending, kicks, continuation) ->
      run_effects(state, socket_id, effects, pending, kicks, continuation)
    StepInput(input, source, continuation) ->
      execute_input(state, socket_id, input, source, continuation)
    StepDeliverJoin(topic_name, payload, join_reference, ref, started_at) ->
      execute_deliver_join(
        state,
        socket_id,
        topic_name,
        payload,
        join_reference,
        ref,
        started_at,
      )
    StepBinaryTopics(topics, data, started_at) ->
      execute_binary_topics(state, socket_id, topics, data, started_at)
    StepCloseTopic(topic_name, reason, continuation) ->
      execute_close_topic(state, socket_id, topic_name, reason, continuation)
    StepCloseCleanup(
      topic_name,
      close_join_ref,
      reason,
      kicks,
      stop,
      continuation,
    ) ->
      execute_close_cleanup(
        state,
        socket_id,
        topic_name,
        CloseOutcome(
          close_join_ref: close_join_ref,
          reason: reason,
          kicks: kicks,
          stop: stop,
          continuation: continuation,
        ),
      )
    StepCloseFinish(
      topic_name,
      _close_join_ref,
      reason,
      kicks,
      stop,
      continuation,
    ) ->
      // Cleanup may still fail; consume the drain completion with its final reason.
      finish_topic_close(
        finish_topic_drain(state, socket_id, topic_name, reason),
        socket_id,
        topic_name,
        kicks,
        stop,
        continuation,
      )
    StepDrive(kicks, stop) -> execute_drive(state, socket_id, kicks, stop)
    StepTeardown(reason) -> execute_teardown(state, socket_id, reason)
    StepTeardownFinish(reason, connected_at, joined_channels) ->
      execute_teardown_finish(
        state,
        socket_id,
        reason,
        connected_at,
        joined_channels,
      )
    StepFinishUpdate(source, effects) -> {
      finish_update_telemetry(state, socket_id, source, effects)
      Continue(state, [])
    }
    StepWorkerReport(topic_name, report, continuation) ->
      execute_worker_report(state, socket_id, topic_name, report, continuation)
    StepAcknowledgeWorker(worker, reservation) -> {
      work_queue.release(state.inbox, reservation.output)
      case reservation.input {
        Some(input) -> process.send(worker, WorkerReportApplied(input))
        None -> Nil
      }
      Continue(state, [])
    }
    StepReleaseWork(reservation) -> {
      work_queue.release(state.inbox, reservation)
      Continue(state, [])
    }
    StepRestoreWorkerWait(suspension) -> {
      // A report may itself wait for presence. Replay the capped lifecycle
      // notifications accumulated during that wait, including its timeout.
      dict.get(state.queued, socket_id)
      |> result.unwrap([])
      |> list.reverse
      |> list.each(process.send(state.self_subject, _))
      Await(
        State(..state, queued: dict.delete(state.queued, socket_id)),
        suspension.waiting,
        suspension.timer,
        suspension.stack,
      )
    }
    StepObserverCredit(subscription, sequence) -> {
      case sequence {
        0 -> release_initialized_worker(state, socket_id, subscription)
        _ -> Nil
      }
      presence.acknowledge(subscription, sequence)
      Continue(state, [])
    }
  }
}

/// Parameters passed from `StepCloseCleanup` into `execute_close_cleanup` so
/// presence untracking preserves the close join ref, reason, deferred kicks,
/// stop trigger, and outer continuation.
type CloseOutcome {
  CloseOutcome(
    close_join_ref: Option(String),
    reason: StopReason,
    kicks: List(String),
    stop: Option(StopReason),
    continuation: Continuation,
  )
}

/// Completes a topic close by reporting `protocol.CleanupFinished`, removing
/// `topic_name` from `closing_topics`, executing any immediate terminal
/// protocol actions, and scheduling queued replacement joins after the
/// continuation's kicks.
fn finish_topic_close(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  kicks: List(String),
  stop: Option(StopReason),
  continuation: Continuation,
) -> Execution(model, message) {
  let #(state, stopping_actions) = case stop {
    None -> #(state, [])
    Some(reason) ->
      advance_protocol(
        remember_teardown(state, socket_id, reason),
        socket_id,
        protocol.Disconnect(protocol_reason(reason)),
      )
  }
  let completed = {
    use socket <- result.try(dict.get(state.sockets, socket_id))
    protocol.pending_cleanup(socket.protocol, topic_name)
  }
  let #(state, actions) = case completed {
    Ok(operation) ->
      advance_protocol(state, socket_id, protocol.CleanupFinished(operation))
    Error(Nil) -> #(state, [])
  }
  let state = case dict.get(state.sockets, socket_id) {
    Ok(socket) ->
      store_socket(
        state,
        SocketState(
          ..socket,
          closing_topics: set.delete(socket.closing_topics, topic_name),
        ),
      )
    Error(Nil) -> state
  }
  let #(replacements, immediate) =
    list.partition(actions, fn(action) {
      case action {
        protocol.DeliverJoin(..) -> True
        protocol.AdmitJoin(..)
        | protocol.Joined(..)
        | protocol.DeliverMessage(..)
        | protocol.CloseChannel(..)
        | protocol.Send(_)
        | protocol.CloseConnection(_)
        | protocol.Deadline(_) -> False
      }
    })
  Continue(
    state,
    list.flatten([
      protocol_steps(immediate, 0, telemetry.TextMessage),
      protocol_steps(stopping_actions, 0, telemetry.TextMessage),
      continuation_steps(continuation, kicks, None),
      protocol_steps(replacements, 0, telemetry.TextMessage),
    ]),
  )
}

fn continuation_steps(
  continuation: Continuation,
  kicks: List(String),
  stop: Option(StopReason),
) -> List(Step(message)) {
  case continuation {
    ContinueAcknowledgingWorker(worker, reservation, outer) -> [
      StepAcknowledgeWorker(worker, reservation),
      ..continuation_steps(outer, kicks, stop)
    ]
    ContinueDriving -> [StepDrive(kicks, stop)]
    ContinueObserverCredit(subscription, sequence, outer) -> [
      StepObserverCredit(subscription, sequence),
      ..continuation_steps(outer, kicks, stop)
    ]
    ContinueKicks(rest) -> [StepDrive(list.append(rest, kicks), stop)]
    ContinueClosingTopic(topic_name, close_join_ref, reason, outer) -> [
      StepCloseCleanup(topic_name, close_join_ref, reason, kicks, stop, outer),
    ]
    // A teardown is already closing this socket's topics in order; a
    // `Closed` handler cannot kick or stop its way out of it.
    ContinueFinishingUpdate(source, effects, outer) -> [
      StepFinishUpdate(source, effects),
      ..continuation_steps(outer, kicks, stop)
    ]
  }
}

fn effects_callback_result(effects: List(Effect)) -> telemetry.CallbackResult {
  case effects {
    [] -> telemetry.NoReply
    [effect, ..rest] ->
      case effect {
        socket.ReplyOk(_, _) -> telemetry.Reply
        socket.ReplyError(_, _) -> telemetry.ReplyError
        socket.Push(_, _, _)
        | socket.Broadcast(_, _, _)
        | socket.BroadcastFrom(_, _, _) -> telemetry.Push
        socket.AcceptJoin(..)
        | socket.RejectJoin(..)
        | socket.DiscardReply(..)
        | socket.PresenceTrack(..)
        | socket.PresenceUntrack(..)
        | socket.PushPresence(..)
        | socket.BroadcastPresence(..)
        | socket.KickTopic(..) -> effects_callback_result(rest)
      }
  }
}

fn emit_missing_socket_telemetry(
  state: State(model, message),
  source: Source,
) -> Nil {
  case source {
    JoinSource(_, started_at) ->
      emit_join_stop(state, started_at, telemetry.JoinSocketMissing)
    MessageSource(_, kind, started_at) ->
      emit_message_stop(
        state,
        started_at,
        kind,
        telemetry.MessageSocketMissing,
        telemetry.NotApplicable,
      )
    InfoSource(started_at) ->
      emit_message_stop(
        state,
        started_at,
        telemetry.InfoMessage,
        telemetry.MessageSocketMissing,
        telemetry.NotApplicable,
      )
    ClosedSource -> Nil
  }
}

fn emit_stopped_update_telemetry(
  state: State(model, message),
  source: Source,
) -> Nil {
  case source {
    JoinSource(_, started_at) ->
      emit_join_stop(state, started_at, telemetry.JoinHandlerRejected)
    MessageSource(_, kind, started_at) ->
      emit_message_stop(
        state,
        started_at,
        kind,
        telemetry.MessageHandled,
        telemetry.Stop,
      )
    InfoSource(started_at) ->
      emit_message_stop(
        state,
        started_at,
        telemetry.InfoMessage,
        telemetry.MessageHandled,
        telemetry.Stop,
      )
    ClosedSource -> Nil
  }
}

fn finish_update_telemetry(
  state: State(model, message),
  socket_id: String,
  source: Source,
  effects: List(Effect),
) -> Nil {
  case source {
    JoinSource(reference, started_at) -> {
      let topic_name = socket.join_reference_topic(reference)
      let outcome = case socket_subscribed(state, socket_id, topic_name) {
        True -> telemetry.JoinAccepted
        False -> telemetry.JoinHandlerRejected
      }
      emit_join_stop(state, started_at, outcome)
    }
    MessageSource(_, kind, started_at) ->
      emit_message_stop(
        state,
        started_at,
        kind,
        telemetry.MessageHandled,
        effects_callback_result(effects),
      )
    InfoSource(started_at) ->
      emit_message_stop(
        state,
        started_at,
        telemetry.InfoMessage,
        telemetry.MessageHandled,
        effects_callback_result(effects),
      )
    ClosedSource -> Nil
  }
}

fn execute_input(
  state: State(model, message),
  socket_id: String,
  input: Input(message),
  source: Source,
  continuation: Continuation,
) -> Execution(model, message) {
  use <- bool.guard(
    when: encoding_failure(state, socket_id) != None && source != ClosedSource,
    return: Continue(state, continuation_steps(continuation, [], None)),
  )
  case dict.get(state.sockets, socket_id), state.role {
    Error(Nil), SocketActorRole(..) | Error(Nil), RouterRole(..) -> {
      emit_missing_socket_telemetry(state, source)
      Continue(state, continuation_steps(continuation, [], None))
    }
    // One process per topic: a join starts that topic's worker and a
    // message is cast to it. `Binary` and `Info` are socket-scoped and
    // still reach `update`; `Closed` for a worker topic never gets
    // here, because `execute_close_topic` routes the close to the worker.
    Ok(socket), SocketActorRole(workers: Some(workers), ..) ->
      case input {
        socket.Join(topic: topic_name, payload:, reference:) ->
          execute_worker_join(
            state,
            socket_id,
            socket,
            workers,
            topic_name,
            payload,
            reference,
            source,
            continuation,
          )
        socket.Message(topic: topic_name, event:, payload:, reference:) -> {
          let admission = case dict.get(socket.workers, topic_name) {
            Ok(worker) ->
              work_queue.send(
                worker.queue,
                WorkerDeliver(event, payload, reference, source),
              )
            Error(Nil) -> Error(overload.Closed)
          }
          case admission {
            Ok(Nil) ->
              Continue(state, continuation_steps(continuation, [], None))
            Error(error) ->
              execute_admission_failure(
                state,
                socket_id,
                source,
                continuation,
                error,
              )
          }
        }
        socket.Binary(..) | socket.Info(..) | socket.Closed(..) ->
          execute_socket_update(
            state,
            socket_id,
            socket,
            input,
            source,
            continuation,
          )
      }
    Ok(socket), SocketActorRole(workers: None, ..)
    | Ok(socket), RouterRole(..)
    ->
      execute_socket_update(
        state,
        socket_id,
        socket,
        input,
        source,
        continuation,
      )
  }
}

fn execute_socket_update(
  state: State(model, message),
  socket_id: String,
  socket_state: SocketState(model, message),
  input: Input(message),
  source: Source,
  continuation: Continuation,
) -> Execution(model, message) {
  let update = state.update
  let model = socket_state.model
  // Crash boundary: see `internal.rescue`. The error path discards the
  // callback result and closes the narrowest safe scope.
  execute_update_result(
    state,
    socket_id,
    source,
    continuation,
    internal.rescue(fn() { update(model, input) }),
  )
}

fn execute_update_result(
  state: State(model, message),
  socket_id: String,
  source: Source,
  continuation: Continuation,
  result: Result(Next(model), String),
) -> Execution(model, message) {
  execute_update_result_with_credit(
    state,
    socket_id,
    source,
    continuation,
    result,
    None,
  )
}

fn execute_update_result_with_credit(
  state: State(model, message),
  socket_id: String,
  source: Source,
  continuation: Continuation,
  result: Result(Next(model), String),
  credit: Option(work_queue.Reservation),
) -> Execution(model, message) {
  case result {
    Error(crash) -> {
      release_optional_work(state.inbox, credit)
      execute_update_crash(state, socket_id, source, continuation, crash)
    }
    Ok(socket.Stop(reason)) -> {
      release_optional_work(state.inbox, credit)
      state.logger
      |> log.debug("Update stopped socket", [
        #("socket_id", socket_id),
        #("reason", stop_reason_to_string(reason)),
      ])
      // A join answered with Stop is still unanswered on the wire: fail it
      // closed before the teardown frames.
      let state = reject_stopped_join(state, socket_id, source)
      emit_stopped_update_telemetry(state, source)
      Continue(state, continuation_steps(continuation, [], Some(reason)))
    }
    Ok(socket.Next(new_model, effects)) -> {
      let generated_join = case source, state.role {
        JoinSource(..), SocketActorRole(workers: Some(_), ..) -> True
        JoinSource(..), SocketActorRole(workers: None, ..)
        | JoinSource(..), RouterRole(..)
        | MessageSource(..), _
        | InfoSource(..), _
        | ClosedSource, _
        -> False
      }
      let pending = case source {
        JoinSource(reference, _) -> Some(reference)
        MessageSource(..) | InfoSource(..) | ClosedSource -> None
      }
      case admit_effects(state, effects, generated_join, credit) {
        Error(error) -> {
          release_optional_work(state.inbox, credit)
          execute_admission_failure(
            reject_unindexed_worker(state, socket_id, source),
            socket_id,
            source,
            continuation,
            error,
          )
        }
        Ok(reservation) -> {
          Continue(store_model(state, socket_id, new_model), [
            StepEffects(
              effects,
              pending,
              [],
              ContinueFinishingUpdate(source, effects, continuation),
            ),
            StepReleaseWork(reservation),
          ])
        }
      }
    }
  }
}

fn reject_unindexed_worker(
  state: State(model, message),
  socket_id: String,
  source: Source,
) -> State(model, message) {
  case source {
    JoinSource(reference, _) ->
      halt_pending_worker(
        state,
        socket_id,
        socket.join_reference_topic(reference),
      )
    MessageSource(..) | InfoSource(..) | ClosedSource -> state
  }
}

fn halt_pending_worker(
  state: State(model, message),
  socket_id: String,
  topic: String,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Ok(socket) ->
      case dict.get(socket.workers, topic) {
        Error(Nil) -> state
        Ok(worker) -> {
          work_queue.close(worker.queue)
          process.send(worker.subject, WorkerHalt)
          process.demonitor_process(worker.monitor)
          store_socket(
            state,
            SocketState(..socket, workers: dict.delete(socket.workers, topic)),
          )
        }
      }
    Error(Nil) -> state
  }
}

fn execute_admission_failure(
  state: State(model, message),
  socket_id: String,
  source: Source,
  continuation: Continuation,
  error: overload.AdmissionError,
) -> Execution(model, message) {
  state.logger
  |> log.warn("Callback work rejected", [
    #("socket_id", socket_id),
    #("reason", overload.describe(error)),
  ])
  case source {
    JoinSource(reference, started_at) -> {
      let state =
        reject_join_callback(
          state,
          socket_id,
          reference,
          error_reason(overload.describe(error)),
        )
      emit_join_stop(state, started_at, telemetry.JoinAdmissionRejected)
      Continue(state, continuation_steps(continuation, [], None))
    }
    MessageSource(topic, kind, started_at) -> {
      emit_message_stop(
        state,
        started_at,
        kind,
        telemetry.MessageAdmissionRejected,
        telemetry.CallbackAdmissionRejected,
      )
      case error {
        overload.Overloaded(overload.SocketQueue)
        | overload.ItemTooLarge(overload.SocketQueue) ->
          Continue(state, [
            StepTeardown(socket.AdmissionRejected(error)),
            ..continuation_steps(continuation, [], None)
          ])
        overload.Unavailable
        | overload.Closed
        | overload.Overloaded(_)
        | overload.ItemTooLarge(_) ->
          Continue(state, [
            StepCloseTopic(topic, socket.AdmissionRejected(error), continuation),
          ])
      }
    }
    InfoSource(started_at) -> {
      emit_message_stop(
        state,
        started_at,
        telemetry.InfoMessage,
        telemetry.MessageAdmissionRejected,
        telemetry.CallbackAdmissionRejected,
      )
      Continue(state, [
        StepTeardown(socket.AdmissionRejected(error)),
        ..continuation_steps(continuation, [], None)
      ])
    }
    ClosedSource -> Continue(state, continuation_steps(continuation, [], None))
  }
}

fn execute_update_crash(
  state: State(model, message),
  socket_id: String,
  source: Source,
  continuation: Continuation,
  crash: String,
) -> Execution(model, message) {
  case source {
    JoinSource(reference, started_at) -> {
      state.logger
      |> log.error("Update crashed handling join", [
        #("socket_id", socket_id),
        #("topic", socket.join_reference_topic(reference)),
        #("crash", crash),
      ])
      let state =
        reject_join_callback(
          state,
          socket_id,
          reference,
          error_reason("join crashed"),
        )
      emit_join_stop(state, started_at, telemetry.JoinCallbackFailed)
      Continue(state, continuation_steps(continuation, [], None))
    }
    MessageSource(topic_name, kind, started_at) -> {
      state.logger
      |> log.error("Update crashed; closing topic", [
        #("socket_id", socket_id),
        #("topic", topic_name),
        #("crash", crash),
      ])
      emit_message_stop(
        state,
        started_at,
        kind,
        telemetry.MessageCallbackFailed,
        telemetry.CallbackFailed,
      )
      Continue(state, [
        StepCloseTopic(topic_name, socket.Errored(crash), continuation),
      ])
    }
    InfoSource(started_at) -> {
      state.logger
      |> log.error("Update crashed handling info; closing socket", [
        #("socket_id", socket_id),
        #("crash", crash),
      ])
      emit_message_stop(
        state,
        started_at,
        telemetry.InfoMessage,
        telemetry.MessageCallbackFailed,
        telemetry.CallbackFailed,
      )
      Continue(state, [
        StepTeardown(socket.Errored(crash)),
        ..continuation_steps(continuation, [], None)
      ])
    }
    ClosedSource -> {
      state.logger
      |> log.error("Update crashed handling closed", [
        #("socket_id", socket_id),
        #("crash", crash),
      ])
      Continue(state, continuation_steps(continuation, [], None))
    }
  }
}

fn reject_stopped_join(
  state: State(model, message),
  socket_id: String,
  source: Source,
) -> State(model, message) {
  case source {
    JoinSource(reference, _) ->
      reject_unanswered_join(state, socket_id, reference)
    MessageSource(..) | InfoSource(..) | ClosedSource -> state
  }
}

fn reject_unanswered_join(
  state: State(model, message),
  socket_id: String,
  reference: JoinReference,
) -> State(model, message) {
  case join_operation(state, socket_id, reference) {
    Error(Nil) -> state
    Ok(operation) ->
      answer_protocol_join(
        state,
        socket_id,
        reference,
        protocol.CallbackFinished(operation),
      )
  }
}

fn reject_join_callback(
  state: State(model, message),
  socket_id: String,
  reference: JoinReference,
  reason: Json,
) -> State(model, message) {
  case join_operation(state, socket_id, reference) {
    Error(Nil) -> state
    Ok(operation) ->
      answer_protocol_join(
        state,
        socket_id,
        reference,
        protocol.RejectJoin(operation, reason),
      )
  }
}

fn execute_deliver_join(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  payload: Dynamic,
  join_reference: Option(String),
  ref: Option(String),
  started_at: Int,
) -> Execution(model, message) {
  use <- bool.lazy_guard(when: state.stopping, return: fn() {
    state.logger
    |> log.debug("Join dropped: runtime stopping", [
      #("socket_id", socket_id),
      #("topic", topic_name),
    ])
    Continue(state, [])
  })
  // The Closed delivered for a duplicate join may have stopped the socket.
  use <- bool.lazy_guard(
    when: !dict.has_key(state.sockets, socket_id),
    return: fn() {
      emit_join_stop(state, started_at, telemetry.JoinSocketMissing)
      Continue(state, [])
    },
  )
  state.logger
  |> log.debug("Join delivered", [
    #("socket_id", socket_id),
    #("topic", topic_name),
    #("ref", option_to_log_string(ref)),
    #("join_ref", option_to_log_string(join_reference)),
  ])
  let pending_reference =
    socket.make_join_reference(
      topic: topic_name,
      join_reference: join_reference,
      message_reference: ref,
    )
  let state = case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) ->
      case protocol.pending_join(socket.protocol, topic_name) {
        Error(Nil) -> state
        Ok(#(_, operation)) ->
          store_socket(
            state,
            SocketState(
              ..socket,
              join_operations: dict.insert(
                socket.join_operations,
                pending_reference,
                operation,
              ),
            ),
          )
      }
  }
  Continue(state, [
    StepInput(
      socket.Join(
        topic: topic_name,
        payload: payload,
        reference: pending_reference,
      ),
      JoinSource(pending_reference, started_at),
      ContinueDriving,
    ),
  ])
}

fn execute_binary_topics(
  state: State(model, message),
  socket_id: String,
  topics: List(String),
  data: BitArray,
  started_at: Int,
) -> Execution(model, message) {
  case topics {
    [] -> Continue(state, [])
    [topic_name, ..rest] ->
      case socket_subscribed(state, socket_id, topic_name) {
        False -> Continue(state, [StepBinaryTopics(rest, data, started_at)])
        True ->
          Continue(state, [
            StepInput(
              socket.Binary(topic: topic_name, data: data),
              MessageSource(topic_name, telemetry.BinaryMessage, started_at),
              ContinueDriving,
            ),
            StepBinaryTopics(rest, data, started_at),
          ])
      }
  }
}

fn execute_drive(
  state: State(model, message),
  socket_id: String,
  kicks: List(String),
  stop: Option(StopReason),
) -> Execution(model, message) {
  case stop, kicks {
    Some(reason), _ -> Continue(state, [StepTeardown(reason)])
    None, [] -> Continue(state, [])
    None, [topic_name, ..rest] ->
      case socket_subscribed(state, socket_id, topic_name) {
        // A topic that is no longer joined drops out of the queue.
        False -> Continue(state, [StepDrive(rest, None)])
        True ->
          Continue(state, [
            StepCloseTopic(topic_name, socket.Shutdown, ContinueKicks(rest)),
          ])
      }
  }
}

fn execute_close_topic(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  reason: StopReason,
  continuation: Continuation,
) -> Execution(model, message) {
  let reason = case encoding_failure(state, socket_id) {
    Some(error) -> socket.EncodingFailed(error)
    None -> reason
  }
  let state = case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) ->
      case protocol.channel(socket.protocol, topic_name) {
        Error(Nil) -> state
        Ok(channel) -> {
          let #(state, _actions) =
            advance_protocol(
              state,
              socket_id,
              protocol.BeginClose(channel, protocol_reason(reason)),
            )
          state
        }
      }
  }
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> Continue(state, continuation_steps(continuation, [], None))
    Ok(socket) ->
      case
        result.is_ok(protocol.pending_cleanup(socket.protocol, topic_name))
        && !set.contains(socket.closing_topics, topic_name)
      {
        False -> Continue(state, continuation_steps(continuation, [], None))
        True -> {
          state.logger
          |> log.debug("Topic closed", [
            #("socket_id", socket_id),
            #("topic", topic_name),
            #("reason", stop_reason_to_string(reason)),
          ])
          let close_join_ref =
            protocol.instance_reference(socket.protocol, topic_name)
          let worker = dict.get(socket.workers, topic_name)
          // Host cleanup runs once. Draining workers keep their reply
          // reservations until all committed reports have been interpreted.
          let socket =
            SocketState(
              ..socket,
              closing_topics: set.insert(socket.closing_topics, topic_name),
              workers: dict.delete(socket.workers, topic_name),
            )
          let state = store_socket(state, socket)
          let state = case worker {
            Ok(_) -> state
            Error(Nil) -> unsubscribe_topic(state, socket_id, topic_name)
          }
          // Keep rate buckets until socket teardown so rejoining cannot refill them.
          let state = remove_topic_subscriber(state, socket_id, topic_name)
          case worker {
            Ok(worker) ->
              close_worker_topic(
                state,
                socket_id,
                topic_name,
                worker,
                close_join_ref,
                reason,
                continuation,
              )
            Error(Nil) ->
              Continue(state, [
                StepInput(
                  socket.Closed(topic: topic_name, reason: reason),
                  ClosedSource,
                  ContinueClosingTopic(
                    topic_name,
                    close_join_ref,
                    reason,
                    continuation,
                  ),
                ),
              ])
          }
        }
      }
  }
}

fn remove_topic_subscriber(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
) -> State(model, message) {
  let state = update_indexed_topics(state, socket_id, topic_name, set.delete)
  let subscribers =
    dict.get(state.topics, topic_name)
    |> result.unwrap(set.new())
    |> set.delete(socket_id)
  case admit_index(state, IndexLeave(socket_id, process.self(), topic_name)) {
    Ok(Nil) -> Nil
    Error(error) -> close_socket_for_admission(state, socket_id, error)
  }
  case set.is_empty(subscribers) {
    True -> {
      case state.subscriber {
        Some(subscriber) ->
          log_membership_admission(
            state,
            topic_name,
            pubsub.leave_async(subscriber, topic_name),
          )
        None -> Nil
      }
      State(..state, topics: dict.delete(state.topics, topic_name))
    }
    False ->
      State(..state, topics: dict.insert(state.topics, topic_name, subscribers))
  }
}

fn add_topic_subscriber(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
) -> State(model, message) {
  let existing =
    dict.get(state.topics, topic_name)
    |> result.unwrap(set.new())
  case state.role {
    SocketActorRole(..) -> Nil
    RouterRole(..) ->
      case state.subscriber, set.is_empty(existing) {
        Some(subscriber), True ->
          log_membership_admission(
            state,
            topic_name,
            pubsub.join_async(subscriber, topic_name),
          )
        Some(_), False | None, True | None, False -> Nil
      }
  }
  State(
    ..state,
    topics: dict.insert(
      state.topics,
      topic_name,
      set.insert(existing, socket_id),
    ),
  )
  |> update_indexed_topics(socket_id, topic_name, set.insert)
}

fn update_indexed_topics(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  update: fn(Set(String), String) -> Set(String),
) -> State(model, message) {
  case state.role {
    SocketActorRole(..) -> state
    RouterRole(socket_actors:, ..) as role ->
      case dict.get(socket_actors, socket_id) {
        Error(Nil) -> state
        Ok(ref) ->
          State(
            ..state,
            role: RouterRole(
              ..role,
              socket_actors: dict.insert(
                socket_actors,
                socket_id,
                SocketActorRef(..ref, topics: update(ref.topics, topic_name)),
              ),
            ),
          )
      }
  }
}

fn log_membership_admission(
  state: State(model, message),
  topic_name: String,
  result: Result(Nil, Nil),
) -> Nil {
  case result {
    Ok(Nil) -> Nil
    Error(Nil) ->
      state.logger
      |> log.warn("PubSub membership unavailable", [
        #("topic", topic_name),
        #(
          "reason",
          "membership registry unavailable; recreate the PubSub handle",
        ),
      ])
  }
}

fn admit_index(
  state: State(model, message),
  message: Message(message),
) -> Result(Nil, overload.AdmissionError) {
  case state.role, state.router_inbox {
    RouterRole(..), _ -> Ok(Nil)
    SocketActorRole(..), Some(queue) -> work_queue.send(queue, message)
    SocketActorRole(..), None -> Error(overload.Unavailable)
  }
}

fn close_socket_for_admission(
  state: State(model, message),
  socket_id: String,
  error: overload.AdmissionError,
) -> Nil {
  use <- bool.guard(
    when: !work_queue.close_with_error(state.inbox, error),
    return: Nil,
  )
  state.logger
  |> log.warn("Socket closing: work admission rejected", [
    #("socket_id", socket_id),
    #("reason", overload.describe(error)),
  ])
  case dict.get(state.sockets, socket_id) {
    Ok(socket) -> socket.close()
    Error(Nil) -> Nil
  }
  process.send(state.self_subject, WorkAvailable)
}

fn send_terminal_frame(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  close_join_ref: Option(String),
  reason: StopReason,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) -> {
      let encoder = case reason {
        socket.Errored(_)
        | socket.AdmissionRejected(_)
        | socket.EncodingFailed(_) -> codec.encode_error(socket.codec)
        socket.Normal | socket.Shutdown | socket.HeartbeatTimeout ->
          codec.encode_close(socket.codec)
      }
      case encoder {
        Some(encode) ->
          send_encoded_frame(state, socket, topic_name, "terminal", fn() {
            encode(close_join_ref, topic_name)
          })
        None -> state
      }
    }
  }
}

/// Transitions the socket actor to `Closing`, records the first teardown
/// reason and joined-channel count on `SocketState`, and feeds
/// `protocol.Disconnect` into `beryl_protocol` to close joined topics in order.
fn execute_teardown(
  state: State(model, message),
  socket_id: String,
  reason: StopReason,
) -> Execution(model, message) {
  let reason = case encoding_failure(state, socket_id) {
    Some(error) -> socket.EncodingFailed(error)
    None -> reason
  }
  let state = case state.role {
    SocketActorRole(router:, workers:, ..) ->
      State(..state, role: SocketActorRole(router:, phase: Closing, workers:))
    RouterRole(..) -> state
  }
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> Continue(state, [])
    Ok(socket) -> {
      state.logger
      |> log.debug(
        "Socket teardown",
        list.append(
          [
            #("socket_id", socket_id),
            #("reason", stop_reason_to_string(reason)),
          ],
          joined_topics_metadata(socket),
        ),
      )
      let state = case socket.teardown_reason {
        Some(_) -> state
        None ->
          store_socket(
            state,
            SocketState(
              ..socket,
              teardown_reason: Some(reason),
              teardown_joined_channels: set.size(socket.subscribed_topics),
            ),
          )
      }
      let #(state, actions) =
        advance_protocol(
          state,
          socket_id,
          protocol.Disconnect(protocol_reason(reason)),
        )
      Continue(state, protocol_steps(actions, 0, telemetry.TextMessage))
    }
  }
}

/// Completes socket teardown after all topic closes and terminal frames have
/// queued: deletes rate-limit buckets, invokes the transport `close` callback,
/// reports `SocketTerminated` to the router, and removes `socket_id` from
/// `State.sockets` and `State.queued`.
fn execute_teardown_finish(
  state: State(model, message),
  socket_id: String,
  reason: StopReason,
  connected_at: Int,
  joined_channels: Int,
) -> Execution(model, message) {
  let reason = case encoding_failure(state, socket_id) {
    Some(error) -> socket.EncodingFailed(error)
    None -> reason
  }
  let state = remove_socket_rate_limits(state, socket_id)
  // Actively close the transport connection after the terminal frames
  // above have been queued, so evicted sockets do not linger as zombies.
  // A no-op when the transport already closed or never registered a
  // closer.
  case dict.get(state.sockets, socket_id) {
    Ok(socket) -> socket.close()
    Error(Nil) -> Nil
  }
  case state.role {
    SocketActorRole(router:, ..) ->
      process.send(
        router,
        SocketTerminated(
          socket_id,
          process.self(),
          case state.config.telemetry {
            True -> telemetry.duration_since(connected_at)
            False -> 0
          },
          joined_channels,
          stop_reason_to_disconnect_reason(reason),
        ),
      )
    RouterRole(..) -> Nil
  }
  Continue(
    State(
      ..state,
      sockets: dict.delete(state.sockets, socket_id),
      queued: dict.delete(state.queued, socket_id),
    ),
    [],
  )
}

fn connection_is_closing(
  state: State(model, message),
  socket_id: String,
) -> Bool {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> True
    Ok(socket) -> option.is_some(protocol.close_reason(socket.protocol))
  }
}

fn socket_subscribed(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
) -> Bool {
  case dict.get(state.sockets, socket_id) {
    Ok(socket) -> result.is_ok(protocol.channel(socket.protocol, topic_name))
    Error(Nil) -> False
  }
}

// ── Effect interpreter ──────────────────────────────────────────────────────

/// Applies `effects` in order for `socket_id`, pausing via `Await` on
/// `PresenceTrack`, `PresenceUntrack`, or worker-spawning `AcceptJoin` effects.
///
/// Aborts early if an encoding failure occurred or `state.inbox` closed with
/// an admission error, and rejects any `pending` `JoinReference` left
/// unacknowledged when the list finishes.
fn run_effects(
  state: State(model, message),
  socket_id: String,
  effects: List(Effect),
  pending: Option(JoinReference),
  kicks: List(String),
  continuation: Continuation,
) -> Execution(model, message) {
  use <- bool.guard(
    when: encoding_failure(state, socket_id) != None,
    return: Continue(state, continuation_steps(continuation, [], None)),
  )
  use <- bool.guard(
    when: !dict.has_key(state.sockets, socket_id),
    return: Continue(state, continuation_steps(continuation, [], None)),
  )
  let input_closed = case state.role {
    SocketActorRole(phase: Active, ..) | SocketActorRole(phase: Booting, ..) ->
      work_queue.close_reason(state.inbox) != None
    SocketActorRole(phase: Closing, ..) | RouterRole(..) -> False
  }
  use <- bool.lazy_guard(when: input_closed, return: fn() {
    Continue(
      state,
      continuation_steps(continuation, [], Some(queue_close_reason(state))),
    )
  })
  case effects {
    [] -> {
      let state = case pending {
        Some(reference) -> {
          state.logger
          |> log.warn("Join not acknowledged by update; rejecting", [
            #("socket_id", socket_id),
            #("topic", socket.join_reference_topic(reference)),
          ])
          reject_unanswered_join(state, socket_id, reference)
        }
        None -> state
      }
      Continue(state, continuation_steps(continuation, kicks, None))
    }
    [socket.PresenceTrack(topic_name, key, meta), ..rest] ->
      start_presence_track(state, socket_id, topic_name, key, meta, [
        StepEffects(rest, pending, kicks, continuation),
      ])
    [socket.PresenceUntrack(topic_name, key), ..rest] ->
      start_presence_untrack(state, socket_id, topic_name, key, [
        StepEffects(rest, pending, kicks, continuation),
      ])
    [socket.AcceptJoin(reference, reply), ..rest] ->
      execute_accept_join(
        state,
        socket_id,
        reference,
        reply,
        rest,
        pending,
        kicks,
        continuation,
      )
    [effect, ..rest] -> {
      let #(state, pending, kicks) =
        apply_effect(state, socket_id, effect, pending, kicks)
      run_effects(state, socket_id, rest, pending, kicks, continuation)
    }
  }
}

/// Applies one synchronous `Effect` (`RejectJoin`, `ReplyOk`/`ReplyError`,
/// `DiscardReply`, `Push`, `Broadcast`/`BroadcastFrom`, presence snapshots, or
/// `KickTopic`) and returns the updated state, remaining `pending` join ref,
/// and accumulated `kicks`.
fn apply_effect(
  state: State(model, message),
  socket_id: String,
  effect: Effect,
  pending: Option(JoinReference),
  kicks: List(String),
) -> #(State(model, message), Option(JoinReference), List(String)) {
  case effect {
    socket.RejectJoin(reference, reason) ->
      apply_reject_join(state, socket_id, reference, reason, pending, kicks)
    socket.ReplyOk(reference, payload) -> {
      let state =
        apply_reply(state, socket_id, reference, codec.StatusOk, payload)
      #(state, pending, kicks)
    }
    socket.ReplyError(reference, payload) -> {
      let state =
        apply_reply(state, socket_id, reference, codec.StatusError, payload)
      #(state, pending, kicks)
    }
    socket.DiscardReply(reference) -> {
      let state = apply_discard_reply(state, socket_id, reference)
      #(state, pending, kicks)
    }
    socket.Push(topic_name, event_name, payload) -> {
      let state = apply_push(state, socket_id, topic_name, event_name, payload)
      #(state, pending, kicks)
    }
    socket.Broadcast(topic_name, event_name, payload) -> {
      let state =
        broadcast_with_pubsub(state, topic_name, event_name, payload, None)
      #(state, pending, kicks)
    }
    socket.BroadcastFrom(topic_name, event_name, payload) -> {
      let state =
        broadcast_with_pubsub(
          state,
          topic_name,
          event_name,
          payload,
          Some(socket_id),
        )
      #(state, pending, kicks)
    }
    socket.PushPresence(topic_name, event_name, encode) -> {
      let state = case presence_snapshot(state, socket_id, topic_name, encode) {
        Ok(payload) ->
          apply_push(state, socket_id, topic_name, event_name, payload)
        Error(Nil) -> state
      }
      #(state, pending, kicks)
    }
    socket.BroadcastPresence(topic_name, event_name, encode) -> {
      let state = case presence_snapshot(state, socket_id, topic_name, encode) {
        Ok(payload) ->
          broadcast_with_pubsub(state, topic_name, event_name, payload, None)
        Error(Nil) -> state
      }
      #(state, pending, kicks)
    }
    socket.KickTopic(topic_name) ->
      apply_kick_topic(state, socket_id, topic_name, pending, kicks)
    // Handled by `run_effects`, which parks the socket on them.
    socket.AcceptJoin(_, _)
    | socket.PresenceTrack(_, _, _)
    | socket.PresenceUntrack(_, _) -> #(state, pending, kicks)
  }
}

fn apply_kick_topic(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  pending: Option(JoinReference),
  kicks: List(String),
) -> #(State(model, message), Option(JoinReference), List(String)) {
  use <- bool.lazy_guard(
    when: connection_is_closing(state, socket_id)
      || !socket_subscribed(state, socket_id, topic_name)
      || list.contains(kicks, topic_name),
    return: fn() {
      state.logger
      |> log.warn("KickTopic ignored: topic not joined", [
        #("socket_id", socket_id),
        #("topic", topic_name),
      ])
      #(state, pending, kicks)
    },
  )
  #(state, pending, list.append(kicks, [topic_name]))
}

fn execute_accept_join(
  state: State(model, message),
  socket_id: String,
  reference: JoinReference,
  reply: Option(Json),
  rest: List(Effect),
  pending: Option(JoinReference),
  kicks: List(String),
  continuation: Continuation,
) -> Execution(model, message) {
  case join_operation(state, socket_id, reference) {
    Ok(operation) -> {
      let mode = case state.role {
        SocketActorRole(workers: Some(_), ..) -> protocol.DrainBeforeCleanup
        SocketActorRole(workers: None, ..) | RouterRole(..) ->
          protocol.InvalidateImmediately
      }
      let #(state, actions) =
        prepare_join_decision(
          state,
          socket_id,
          reference,
          protocol.AcceptJoin(
            operation,
            option.unwrap(reply, json.object([])),
            mode,
          ),
        )
      state.logger
      |> log.debug("Join accepted", [
        #("socket_id", socket_id),
        #("topic", socket.join_reference_topic(reference)),
      ])
      Continue(
        state,
        list.append(protocol_steps(actions, 0, telemetry.TextMessage), [
          StepEffects(rest, None, kicks, continuation),
        ]),
      )
    }
    Error(Nil) -> {
      warn_unmatched_join_answer(state, socket_id, reference, "AcceptJoin")
      run_effects(state, socket_id, rest, pending, kicks, continuation)
    }
  }
}

fn apply_reject_join(
  state: State(model, message),
  socket_id: String,
  reference: JoinReference,
  reason: Json,
  pending: Option(JoinReference),
  kicks: List(String),
) -> #(State(model, message), Option(JoinReference), List(String)) {
  case join_operation(state, socket_id, reference) {
    Ok(operation) -> {
      state.logger
      |> log.debug("Join rejected", [
        #("socket_id", socket_id),
        #("topic", socket.join_reference_topic(reference)),
      ])
      let state =
        answer_protocol_join(
          state,
          socket_id,
          reference,
          protocol.RejectJoin(operation, reason),
        )
      #(state, None, kicks)
    }
    Error(Nil) -> {
      warn_unmatched_join_answer(state, socket_id, reference, "RejectJoin")
      #(state, pending, kicks)
    }
  }
}

fn join_operation(
  state: State(model, message),
  socket_id: String,
  reference: JoinReference,
) -> Result(protocol.Operation(protocol.JoinKind), Nil) {
  use socket <- result.try(dict.get(state.sockets, socket_id))
  dict.get(socket.join_operations, reference)
}

fn answer_protocol_join(
  state: State(model, message),
  socket_id: String,
  reference: JoinReference,
  decision: protocol.Input,
) -> State(model, message) {
  let #(state, actions) =
    prepare_join_decision(state, socket_id, reference, decision)
  apply_protocol_actions(state, socket_id, actions)
}

fn prepare_join_decision(
  state: State(model, message),
  socket_id: String,
  reference: JoinReference,
  decision: protocol.Input,
) -> #(State(model, message), List(protocol.Action)) {
  let state = case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) ->
      store_socket(
        state,
        SocketState(
          ..socket,
          join_operations: dict.delete(socket.join_operations, reference),
          join_started_at: dict.delete(
            socket.join_started_at,
            socket.join_reference_topic(reference),
          ),
        ),
      )
  }
  advance_protocol(state, socket_id, decision)
}

fn warn_unmatched_join_answer(
  state: State(model, message),
  socket_id: String,
  reference: JoinReference,
  effect_name: String,
) -> Nil {
  state.logger
  |> log.warn(effect_name <> " ignored: no matching pending join", [
    #("socket_id", socket_id),
    #("topic", socket.join_reference_topic(reference)),
  ])
}

fn subscribe_socket(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) -> {
      let socket =
        SocketState(
          ..socket,
          subscribed_topics: set.insert(socket.subscribed_topics, topic_name),
        )
      store_socket(state, socket)
      |> add_topic_subscriber(socket_id, topic_name)
    }
  }
}

fn apply_reply(
  state: State(model, message),
  socket_id: String,
  reference: ReplyReference,
  status: codec.ReplyStatus,
  payload: Json,
) -> State(model, message) {
  let status = case status {
    codec.StatusOk -> protocol.StatusOk
    codec.StatusError -> protocol.StatusError
  }
  complete_reply(state, socket_id, reference, fn(operation) {
    protocol.Reply(operation, status, payload)
  })
}

fn apply_discard_reply(
  state: State(model, message),
  socket_id: String,
  reference: ReplyReference,
) -> State(model, message) {
  complete_reply(state, socket_id, reference, protocol.Discard)
}

fn complete_reply(
  state: State(model, message),
  socket_id: String,
  reference: ReplyReference,
  input: fn(protocol.Operation(protocol.ReplyKind)) -> protocol.Input,
) -> State(model, message) {
  let pending = {
    use socket <- result.try(dict.get(state.sockets, socket_id))
    dict.get(socket.pending_replies, reference)
  }
  case pending {
    Error(Nil) -> {
      state.logger
      |> log.warn("Reply ignored: unknown or already-answered ref", [
        #("socket_id", socket_id),
        #("topic", socket.reply_reference_topic(reference)),
      ])
      state
    }
    Ok(#(operation, reservation)) -> {
      let #(state, actions) =
        advance_protocol(state, socket_id, input(operation))
      let state =
        release_completed_reply(
          state,
          socket_id,
          reference,
          operation,
          reservation,
        )
      apply_protocol_actions(state, socket_id, actions)
    }
  }
}

fn release_completed_reply(
  state: State(model, message),
  socket_id: String,
  reference: ReplyReference,
  operation: protocol.Operation(protocol.ReplyKind),
  reservation: work_queue.Reservation,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) -> {
      use <- bool.guard(
        when: protocol.reply_pending(socket.protocol, operation),
        return: state,
      )
      work_queue.release(state.inbox, reservation)
      store_socket(
        state,
        SocketState(
          ..socket,
          pending_replies: dict.delete(socket.pending_replies, reference),
        ),
      )
    }
  }
}

fn finish_topic_drain(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  reason: StopReason,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) ->
      case protocol.pending_cleanup(socket.protocol, topic_name) {
        Error(Nil) -> state
        Ok(operation) -> {
          let #(state, actions) =
            advance_protocol(
              state,
              socket_id,
              protocol.DrainFinished(operation, protocol_reason(reason)),
            )
          apply_protocol_actions(state, socket_id, actions)
        }
      }
  }
}

fn unsubscribe_topic(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) -> {
      let pending_replies =
        dict.filter(socket.pending_replies, fn(reference, pending) {
          use <- bool.guard(
            when: socket.reply_reference_topic(reference) != topic_name,
            return: True,
          )
          let #(_, reservation) = pending
          work_queue.release(state.inbox, reservation)
          False
        })
      store_socket(
        state,
        SocketState(
          ..socket,
          subscribed_topics: set.delete(socket.subscribed_topics, topic_name),
          pending_replies:,
        ),
      )
    }
  }
}

fn register_reply_reference(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  operation: protocol.Operation(protocol.ReplyKind),
) -> Result(
  #(State(model, message), Option(ReplyReference)),
  overload.AdmissionError,
) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> Error(overload.Closed)
    Ok(socket) -> {
      use #(_, join_reference, message_reference) <- result.try(
        protocol.reply_wire_key(socket.protocol, operation)
        |> result.replace_error(overload.Closed),
      )
      let reference =
        socket.make_reply_reference(
          topic: topic_name,
          join_reference: join_reference,
          message_reference: message_reference,
        )
      use reservation <- result.map(work_queue.retain_output(
        state.inbox,
        reference,
      ))
      let state =
        store_socket(
          state,
          SocketState(
            ..socket,
            pending_replies: dict.insert(socket.pending_replies, reference, #(
              operation,
              reservation,
            )),
          ),
        )
      #(state, Some(reference))
    }
  }
}

fn apply_push(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  event_name: String,
  payload: Json,
) -> State(model, message) {
  let joined = {
    use socket <- result.try(dict.get(state.sockets, socket_id))
    protocol.push_channel(socket.protocol, topic_name)
  }
  case joined {
    Error(Nil) -> {
      state.logger
      |> log.warn("Push dropped: topic not joined", [
        #("socket_id", socket_id),
        #("topic", topic_name),
        #("event", event_name),
      ])
      state
    }
    Ok(channel) -> {
      let #(state, actions) =
        advance_protocol(
          state,
          socket_id,
          protocol.Push(channel, event_name, payload),
        )
      apply_protocol_actions(state, socket_id, actions)
    }
  }
}

// ── Presence effects ────────────────────────────────────────────────────────
//
// Presence mutations never block this actor. Each one is sent to the
// presence actor with an operation id and this runtime's acknowledgement
// subject; the socket that issued it parks until the acknowledgement comes
// back (see `run`), and only then is its `presence_diff` broadcast and the
// rest of its effect list applied. Snapshot reads (`PushPresence`,
// `BroadcastPresence`) go straight to presence's ETS read model, which the
// presence actor publishes before acknowledging — so a snapshot ordered
// after a mutation still sees it.

/// Reason a presence mutation ended without receiving a matching
/// `MutationAck` from the presence actor.
type PresenceGiveUp {
  /// The configured presence actor was not running when the mutation began.
  PresenceNotRunning
  /// The runtime or socket actor entered shutdown while executing or waiting.
  PresenceStopping
  /// The presence actor's work queue rejected the mutation under overload.
  PresenceRejected
  /// `PresenceOperationTimedOut` fired after `presence_op_timeout_ms`.
  PresenceTimedOut
}

/// Sends an asynchronous presence mutation to `handle` and parks `socket_id`
/// in `PresenceWait` with a `presence_op_timeout_ms` deadline.
///
/// When `handle` is not running or `state.stopping` is `True`, finishes the
/// operation without parking (dropping new tracks during stop and falling back
/// to an async runtime-owner sweep if untrack admission fails).
fn begin_presence_operation(
  state: State(model, message),
  socket_id: String,
  handle: presence.Presence,
  operation: PresenceOperation,
  send: fn(Int, Subject(presence.MutationAck)) ->
    Result(Nil, overload.AdmissionError),
  resume: List(Step(message)),
) -> Execution(model, message) {
  case presence.is_running(handle), state.stopping {
    False, True | False, False -> {
      state.logger
      |> log.error("Presence mutation skipped: presence actor not running", [
        #("socket_id", socket_id),
        #("topic", presence_operation_topic(operation)),
      ])
      Continue(
        finish_presence_operation(
          state,
          socket_id,
          operation,
          Error(PresenceNotRunning),
        ),
        resume,
      )
    }
    True, True -> {
      send_stopping_presence(state, handle, socket_id, operation, send)
      Continue(
        finish_presence_operation(
          state,
          socket_id,
          operation,
          Error(PresenceStopping),
        ),
        resume,
      )
    }
    True, False -> {
      let operation_id = state.next_operation_id
      case send(operation_id, state.presence_acknowledgement) {
        Error(error) -> {
          let state =
            finish_presence_operation(
              state,
              socket_id,
              operation,
              Error(PresenceRejected),
            )
          Continue(fail_presence_admission(state, handle, socket_id, error), [])
        }
        Ok(Nil) -> {
          let timer =
            process.send_after(
              state.self_subject,
              state.config.presence_op_timeout_ms,
              PresenceOperationTimedOut(socket_id, operation_id),
            )
          Await(
            State(..state, next_operation_id: operation_id + 1),
            PresenceWait(operation_id, operation),
            timer,
            resume,
          )
        }
      }
    }
  }
}

fn send_stopping_presence(
  state: State(model, message),
  handle: presence.Presence,
  socket_id: String,
  operation: PresenceOperation,
  send: fn(Int, Subject(presence.MutationAck)) ->
    Result(Nil, overload.AdmissionError),
) -> Nil {
  case operation {
    TrackOperation(..) ->
      state.logger
      |> log.warn("PresenceTrack dropped: runtime stopping", [
        #("socket_id", socket_id),
        #("topic", presence_operation_topic(operation)),
      ])
    UntrackOperation(..) ->
      case send(0, state.presence_acknowledgement) {
        Ok(Nil) -> Nil
        Error(error) -> {
          state.logger
          |> log.warn("Presence cleanup using reserved session sweep", [
            #("reason", overload.describe(error)),
          ])
          presence.untrack_runtime_owner_async(handle, process.self())
        }
      }
  }
}

fn fail_presence_admission(
  state: State(model, message),
  handle: presence.Presence,
  socket_id: String,
  error: overload.AdmissionError,
) -> State(model, message) {
  state.logger
  |> log.error("Socket closing: presence admission rejected", [
    #("socket_id", socket_id),
    #("reason", overload.describe(error)),
  ])
  presence.untrack_runtime_owner_async(handle, process.self())
  let state = State(..state, stopping: True)
  let state = case dict.get(state.suspended, socket_id) {
    Ok(Suspension(waiting: PresenceWait(..), ..)) ->
      finalize_suspension(
        state,
        socket_id,
        Some(socket.AdmissionRejected(error)),
      )
    Ok(Suspension(waiting: WorkerWait(..), ..)) | Error(Nil) -> state
  }
  // Teardown cannot restart a cleanup barrier already owned by this turn.
  let cleanup = case dict.get(state.sockets, socket_id) {
    Error(Nil) -> []
    Ok(socket) ->
      socket.closing_topics
      |> set.to_list
      |> list.sort(string.compare)
      |> list.map(fn(topic_name) {
        StepCloseCleanup(
          topic_name,
          protocol.instance_reference(socket.protocol, topic_name),
          socket.AdmissionRejected(error),
          [],
          None,
          ContinueDriving,
        )
      })
  }
  run(state, socket_id, [
    StepTeardown(socket.AdmissionRejected(error)),
    ..cleanup
  ])
}

fn presence_operation_topic(operation: PresenceOperation) -> String {
  case operation {
    TrackOperation(topic_name, _, _, _) -> topic_name
    UntrackOperation(topic_name, _, _) -> topic_name
  }
}

fn finish_presence_operation(
  state: State(model, message),
  socket_id: String,
  operation: PresenceOperation,
  outcome: Result(presence.MutationOutcome, PresenceGiveUp),
) -> State(model, message) {
  case operation, outcome {
    TrackOperation(topic_name, key, replaced, _),
      Ok(presence.Tracked(ref, meta))
    -> {
      let state =
        store_presence_ref(state, socket_id, topic_name, key, ref, meta)
      broadcast_presence_diff(
        state,
        topic_name,
        [
          presence.PresenceEntry(
            session_id: socket_id,
            key: key,
            metadata: meta,
          ),
        ],
        replaced,
      )
    }
    TrackOperation(topic_name, _key, replaced, _), Error(PresenceStopping) -> {
      // Already logged (as a warning) where shutdown decided not to wait;
      // nothing more to log here.
      case replaced {
        [] -> state
        _ -> broadcast_presence_diff(state, topic_name, [], replaced)
      }
    }
    TrackOperation(topic_name, key, replaced, _), Error(PresenceTimedOut) -> {
      let state = failed_track(state, socket_id, topic_name, key, replaced)
      // The mutation did reach the presence actor and may still be
      // applied: remember that an acknowledgement — and with it a ref only
      // the compensation will ever learn — is still owed for this socket.
      note_unacknowledged_track(state, socket_id)
    }
    // Rejected mutations and `PresenceNotRunning` never reached the actor;
    // an `Untracked`
    // acknowledgement for a track is a protocol impossibility (an
    // acknowledgement only ever reaches the operation it was minted for).
    // Neither can leave an entry behind, so neither is owed compensation.
    TrackOperation(topic_name, key, replaced, _), Error(PresenceNotRunning)
    | TrackOperation(topic_name, key, replaced, _), Error(PresenceRejected)
    | TrackOperation(topic_name, key, replaced, _), Ok(presence.Untracked)
    -> failed_track(state, socket_id, topic_name, key, replaced)
    TrackOperation(topic_name, key, replaced, previous_ref),
      Ok(presence.TrackFailed(_))
    -> {
      state.logger
      |> log.error("PresenceTrack rejected", [
        #("socket_id", socket_id),
        #("topic", topic_name),
        #("key", key),
      ])
      case previous_ref, replaced {
        Some(ref), [entry] ->
          store_presence_ref(
            state,
            socket_id,
            topic_name,
            key,
            ref,
            entry.metadata,
          )
        None, _ | Some(_), _ -> state
      }
    }
    UntrackOperation(topic_name, leaves, _), Ok(presence.Untracked)
    | UntrackOperation(topic_name, leaves, _), Ok(presence.Tracked(..))
    | UntrackOperation(topic_name, leaves, _), Ok(presence.TrackFailed(_))
    -> {
      broadcast_presence_diff(state, topic_name, [], leaves)
    }
    UntrackOperation(topic_name, leaves, automatic), Error(PresenceStopping) -> {
      // The batch untrack was actually dispatched to the presence actor
      // above (fire-and-forget); this is not a failure, just shutdown
      // choosing not to wait for its acknowledgement.
      state.logger
      |> log.debug(
        case automatic {
          True -> "Presence cleanup dispatched: runtime stopping"
          False -> "PresenceUntrack dispatched: runtime stopping"
        },
        [#("socket_id", socket_id), #("topic", topic_name)],
      )
      broadcast_presence_diff(state, topic_name, [], leaves)
    }
    UntrackOperation(topic_name, leaves, automatic), Error(PresenceNotRunning)
    | UntrackOperation(topic_name, leaves, automatic), Error(PresenceRejected)
    | UntrackOperation(topic_name, leaves, automatic), Error(PresenceTimedOut)
    -> {
      state.logger
      |> log.error(
        case automatic {
          True -> "Presence cleanup failed: not acknowledged"
          False -> "PresenceUntrack failed: not acknowledged"
        },
        [#("socket_id", socket_id), #("topic", topic_name)],
      )
      broadcast_presence_diff(state, topic_name, [], leaves)
    }
  }
}

fn failed_track(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  key: String,
  replaced: List(presence.PresenceEntry),
) -> State(model, message) {
  state.logger
  |> log.error("PresenceTrack failed: not acknowledged", [
    #("socket_id", socket_id),
    #("topic", topic_name),
    #("key", key),
  ])
  case replaced {
    [] -> state
    _ -> broadcast_presence_diff(state, topic_name, [], replaced)
  }
}

fn note_unacknowledged_track(
  state: State(model, message),
  socket_id: String,
) -> State(model, message) {
  let outstanding =
    dict.get(state.unacknowledged_tracks, socket_id)
    |> result.unwrap(0)
  State(
    ..state,
    unacknowledged_tracks: dict.insert(
      state.unacknowledged_tracks,
      socket_id,
      outstanding + 1,
    ),
  )
}

fn clear_unacknowledged_track(
  state: State(model, message),
  socket_id: String,
) -> State(model, message) {
  case dict.get(state.unacknowledged_tracks, socket_id) {
    Error(Nil) | Ok(1) ->
      State(
        ..state,
        unacknowledged_tracks: dict.delete(
          state.unacknowledged_tracks,
          socket_id,
        ),
      )
    Ok(outstanding) ->
      State(
        ..state,
        unacknowledged_tracks: dict.insert(
          state.unacknowledged_tracks,
          socket_id,
          outstanding - 1,
        ),
      )
  }
}

fn store_presence_ref(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  key: String,
  ref: String,
  meta: Json,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) -> {
      let topic_refs =
        dict.get(socket.presence_refs, topic_name)
        |> result.unwrap(dict.new())
      store_socket(
        state,
        SocketState(
          ..socket,
          presence_refs: dict.insert(
            socket.presence_refs,
            topic_name,
            dict.insert(topic_refs, key, #(ref, meta)),
          ),
        ),
      )
    }
  }
}

/// Matches an incoming `presence.MutationAck` against `State.suspended`.
///
/// Cancels the operation timer and resumes the socket's step stack when the
/// socket and `operation_id` match; otherwise invokes
/// `compensate_stale_acknowledgement` to untrack any stale ref created by a
/// previously timed-out track.
fn handle_presence_acknowledgement(
  state: State(model, message),
  acknowledgement: presence.MutationAck,
) -> State(model, message) {
  case dict.get(state.suspended, acknowledgement.tag) {
    Error(Nil) -> {
      state.logger
      |> log.debug("Presence acknowledgement ignored: no socket waiting", [
        #("socket_id", acknowledgement.tag),
        #("operation_id", int.to_string(acknowledgement.operation_id)),
      ])
      compensate_stale_acknowledgement(state, acknowledgement)
    }
    Ok(suspension) ->
      case suspension.waiting {
        PresenceWait(operation_id:, operation:)
          if operation_id == acknowledgement.operation_id
        -> {
          let _cancelled = process.cancel_timer(suspension.timer)
          resume_socket(
            state,
            acknowledgement.tag,
            operation,
            suspension.stack,
            Ok(acknowledgement.outcome),
          )
        }
        PresenceWait(..) | WorkerWait(..) -> {
          state.logger
          |> log.debug("Presence acknowledgement ignored: stale operation", [
            #("socket_id", acknowledgement.tag),
            #("operation_id", int.to_string(acknowledgement.operation_id)),
          ])
          compensate_stale_acknowledgement(state, acknowledgement)
        }
      }
  }
}

/// Cleans up a late `MutationAck` whose caller already timed out or moved on:
/// decrements `unacknowledged_tracks` and issues an async untrack for any
/// newly created presence `ref` so orphaned entries do not leak.
fn compensate_stale_acknowledgement(
  state: State(model, message),
  acknowledgement: presence.MutationAck,
) -> State(model, message) {
  case acknowledgement.outcome {
    presence.Untracked -> state
    presence.TrackFailed(None) ->
      clear_unacknowledged_track(state, acknowledgement.tag)
    // The acknowledgement this socket was still owed has now arrived, so
    // shutdown no longer has to sweep its session — whether or not a
    // presence actor is still around to act on the ref it carries.
    presence.TrackFailed(Some(ref)) | presence.Tracked(ref, _) ->
      untrack_stale_ref(
        clear_unacknowledged_track(state, acknowledgement.tag),
        acknowledgement.tag,
        ref,
      )
  }
}

fn untrack_stale_ref(
  state: State(model, message),
  socket_id: String,
  ref: String,
) -> State(model, message) {
  case state.config.presence {
    None -> state
    Some(handle) -> {
      use <- bool.guard(when: !presence.is_running(handle), return: state)
      let operation_id = state.next_operation_id
      let admission =
        presence.untrack_async(
          presence: handle,
          references: [ref],
          tag: socket_id,
          operation_id: operation_id,
          reply: state.presence_acknowledgement,
        )
      case admission {
        Error(error) -> fail_presence_admission(state, handle, socket_id, error)
        Ok(Nil) -> {
          state.logger
          |> log.debug(
            "Presence acknowledgement compensated: untracking stale entry",
            [#("socket_id", socket_id), #("ref", ref)],
          )
          State(..state, next_operation_id: operation_id + 1)
        }
      }
    }
  }
}

/// Handles `PresenceOperationTimedOut` for a still-matching `PresenceWait` by
/// resuming `socket_id` with `Error(PresenceTimedOut)` and recording any
/// pending track in `unacknowledged_tracks` for later compensation or sweep.
fn handle_presence_timeout(
  state: State(model, message),
  socket_id: String,
  operation_id: Int,
) -> State(model, message) {
  case dict.get(state.suspended, socket_id) {
    Error(Nil) -> state
    Ok(suspension) ->
      case suspension.waiting {
        PresenceWait(operation_id: awaiting, operation:)
          if awaiting == operation_id
        -> {
          state.logger
          |> log.error("Presence mutation timed out", [
            #("socket_id", socket_id),
            #("topic", presence_operation_topic(operation)),
            #("operation_id", int.to_string(operation_id)),
            #("timeout_ms", int.to_string(state.config.presence_op_timeout_ms)),
          ])
          resume_socket(
            state,
            socket_id,
            operation,
            suspension.stack,
            Error(PresenceTimedOut),
          )
        }
        PresenceWait(..) | WorkerWait(..) -> state
      }
  }
}

/// Unparks `socket_id`, applies `finish_presence_operation`, executes the
/// resumed step `stack`, and drains any messages buffered in `State.queued`
/// until the queue empties or the socket parks again.
fn resume_socket(
  state: State(model, message),
  socket_id: String,
  operation: PresenceOperation,
  stack: List(Step(message)),
  outcome: Result(presence.MutationOutcome, PresenceGiveUp),
) -> State(model, message) {
  let state = State(..state, suspended: dict.delete(state.suspended, socket_id))
  let state = finish_presence_operation(state, socket_id, operation, outcome)
  // `run` may park the socket again on a later presence effect or a
  // closing topic's worker; the drain then stops and leaves the rest of
  // the queue for the next resume.
  drain_queue(run(state, socket_id, stack), socket_id)
}

fn start_presence_track(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  key: String,
  meta: Json,
  resume: List(Step(message)),
) -> Execution(model, message) {
  case state.config.presence, dict.get(state.sockets, socket_id) {
    None, Ok(_) | None, Error(Nil) -> {
      state.logger
      |> log.warn("PresenceTrack dropped: no presence handle configured", [
        #("socket_id", socket_id),
        #("topic", topic_name),
      ])
      Continue(state, resume)
    }
    Some(_), Error(Nil) -> Continue(state, resume)
    Some(handle), Ok(socket) -> {
      let topic_refs =
        dict.get(socket.presence_refs, topic_name)
        |> result.unwrap(dict.new())
      let previous = dict.get(topic_refs, key)
      // `begin_presence_operation` drops a track fire-and-forget under this
      // exact
      // condition (running actor, stopping runtime): the mutation can never
      // reach the presence actor as a replace, so the previous ref must
      // stay exactly where it is — both in this socket's bookkeeping and,
      // untouched, in the presence actor's CRDT — rather than being
      // stripped here and forgotten. Left in place, it is picked up like
      // any other still-held ref by this topic's automatic close cleanup
      // (immediately following, in the same turn, when this `PresenceTrack`
      // came from `Closed`; otherwise whenever teardown later closes the
      // topic), which is what actually untracks it from presence and
      // broadcasts its leave, in that order.
      let dropping_for_stop = state.stopping && presence.is_running(handle)
      // The old entry is handed to the presence actor now; nothing else
      // for this socket runs before the acknowledgement, so dropping it
      // here cannot expose an intermediate view.
      let state = case previous, dropping_for_stop {
        Ok(_), True | Error(Nil), True -> state
        Error(Nil), False -> state
        Ok(_), False ->
          store_socket(
            state,
            SocketState(
              ..socket,
              presence_refs: dict.insert(
                socket.presence_refs,
                topic_name,
                dict.delete(topic_refs, key),
              ),
            ),
          )
      }
      let operation =
        TrackOperation(
          topic: topic_name,
          key: key,
          previous_ref: option.from_result(
            result.map(previous, fn(entry) { entry.0 }),
          ),
          replaced: case previous, dropping_for_stop {
            Ok(_), True | Error(Nil), True -> []
            Ok(#(_ref, old_meta)), False -> [
              presence.PresenceEntry(
                session_id: socket_id,
                key: key,
                metadata: old_meta,
              ),
            ]
            Error(Nil), False -> []
          },
        )
      begin_presence_operation(
        state,
        socket_id,
        handle,
        operation,
        fn(operation_id, reply) {
          presence.track_async(
            presence: handle,
            topic: topic_name,
            key: key,
            session_id: socket_id,
            metadata: meta,
            replace: option.from_result(
              result.map(previous, fn(entry) { entry.0 }),
            ),
            owner: process.self(),
            tag: socket_id,
            operation_id: operation_id,
            reply: reply,
          )
        },
        resume,
      )
    }
  }
}

fn start_presence_untrack(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  key: String,
  resume: List(Step(message)),
) -> Execution(model, message) {
  case state.config.presence, dict.get(state.sockets, socket_id) {
    None, Ok(_) -> {
      state.logger
      |> log.warn("PresenceUntrack dropped: no presence handle configured", [
        #("socket_id", socket_id),
        #("topic", topic_name),
      ])
      Continue(state, resume)
    }
    None, Error(Nil) | Some(_), Error(Nil) -> Continue(state, resume)
    Some(handle), Ok(socket) -> {
      let topic_refs =
        dict.get(socket.presence_refs, topic_name)
        |> result.unwrap(dict.new())
      case dict.get(topic_refs, key) {
        Error(Nil) -> {
          state.logger
          |> log.debug("PresenceUntrack ignored: key not tracked", [
            #("socket_id", socket_id),
            #("topic", topic_name),
          ])
          Continue(state, resume)
        }
        Ok(tracked) ->
          begin_key_untrack(
            store_socket(
              state,
              SocketState(
                ..socket,
                presence_refs: dict.insert(
                  socket.presence_refs,
                  topic_name,
                  dict.delete(topic_refs, key),
                ),
              ),
            ),
            socket_id,
            handle,
            topic_name,
            key,
            tracked,
            resume,
          )
      }
    }
  }
}

fn begin_key_untrack(
  state: State(model, message),
  socket_id: String,
  handle: presence.Presence,
  topic_name: String,
  key: String,
  tracked: #(String, Json),
  resume: List(Step(message)),
) -> Execution(model, message) {
  let #(ref, meta) = tracked
  begin_presence_operation(
    state,
    socket_id,
    handle,
    UntrackOperation(
      topic: topic_name,
      leaves: [
        presence.PresenceEntry(session_id: socket_id, key: key, metadata: meta),
      ],
      automatic: False,
    ),
    fn(operation_id, reply) {
      presence.untrack_async(
        presence: handle,
        references: [ref],
        tag: socket_id,
        operation_id: operation_id,
        reply: reply,
      )
    },
    resume,
  )
}

fn execute_close_cleanup(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  close: CloseOutcome,
) -> Execution(model, message) {
  let resume = [
    StepCloseFinish(
      topic_name,
      close.close_join_ref,
      close.reason,
      close.kicks,
      close.stop,
      close.continuation,
    ),
  ]
  // The runtime has applied each result that can still push to or answer the
  // topic. This is a no-op for a raw topic because `execute_close_topic`
  // already
  // removed its subscription.
  let state = unsubscribe_topic(state, socket_id, topic_name)
  case state.config.presence, dict.get(state.sockets, socket_id) {
    Some(handle), Ok(socket) ->
      case dict.get(socket.presence_refs, topic_name) {
        Error(Nil) -> Continue(state, resume)
        Ok(topic_refs) ->
          begin_topic_cleanup(
            drop_topic_presence_refs(state, socket, topic_name),
            socket_id,
            handle,
            topic_name,
            dict.to_list(topic_refs),
            resume,
          )
      }
    Some(_), Error(Nil) | None, Ok(_) | None, Error(Nil) ->
      Continue(state, resume)
  }
}

fn drop_topic_presence_refs(
  state: State(model, message),
  socket: SocketState(model, message),
  topic_name: String,
) -> State(model, message) {
  store_socket(
    state,
    SocketState(
      ..socket,
      presence_refs: dict.delete(socket.presence_refs, topic_name),
    ),
  )
}

fn begin_topic_cleanup(
  state: State(model, message),
  socket_id: String,
  handle: presence.Presence,
  topic_name: String,
  entries: List(#(String, #(String, Json))),
  resume: List(Step(message)),
) -> Execution(model, message) {
  use <- bool.guard(when: entries == [], return: Continue(state, resume))
  let refs = list.map(entries, fn(entry) { entry.1.0 })
  let leaves =
    list.map(entries, fn(entry) {
      presence.PresenceEntry(
        session_id: socket_id,
        key: entry.0,
        metadata: entry.1.1,
      )
    })
  begin_presence_operation(
    state,
    socket_id,
    handle,
    UntrackOperation(topic: topic_name, leaves: leaves, automatic: True),
    fn(operation_id, reply) {
      presence.untrack_async(
        presence: handle,
        references: refs,
        tag: socket_id,
        operation_id: operation_id,
        reply: reply,
      )
    },
    resume,
  )
}

/// Reads `topic_name` directly from the presence ETS read model and encodes
/// the entries with `encode` inside `internal.rescue`, returning `Error(Nil)`
/// when presence is unconfigured, unavailable, or `encode` crashes.
fn presence_snapshot(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  encode: fn(List(presence.PresenceEntry)) -> Json,
) -> Result(Json, Nil) {
  case state.config.presence {
    None -> {
      state.logger
      |> log.warn("Presence snapshot dropped: no presence handle configured", [
        #("socket_id", socket_id),
        #("topic", topic_name),
      ])
      Error(Nil)
    }
    Some(handle) ->
      case presence.list(handle, topic_name) {
        Error(Nil) -> {
          state.logger
          |> log.error("Presence snapshot failed", [
            #("socket_id", socket_id),
            #("topic", topic_name),
            #("crash", "presence read model unavailable"),
          ])
          Error(Nil)
        }
        Ok(entries) ->
          case internal.rescue(fn() { encode(entries) }) {
            Ok(payload) -> Ok(payload)
            Error(crash) -> {
              state.logger
              |> log.error("Presence snapshot failed", [
                #("socket_id", socket_id),
                #("topic", topic_name),
                #("crash", crash),
              ])
              Error(Nil)
            }
          }
      }
  }
}

fn broadcast_presence_diff(
  state: State(model, message),
  topic_name: String,
  joins: List(presence.PresenceEntry),
  leaves: List(presence.PresenceEntry),
) -> State(model, message) {
  let diff =
    presence.diff(joins: [#(topic_name, joins)], leaves: [#(topic_name, leaves)])
  broadcast_with_pubsub(
    state,
    topic_name,
    "presence_diff",
    presence_wire.encode_diff(diff, topic_name),
    None,
  )
}

// ── Broadcasts ──────────────────────────────────────────────────────────────

/// Fans out a broadcast to local subscribers of `topic_name`, excluding
/// `except` when present.
///
/// In `RouterRole`, forwards `Broadcast` work to each recipient socket actor
/// so frame encoding spreads across schedulers; in `SocketActorRole`, encodes
/// and writes directly to the local socket transport.
fn local_broadcast(
  state: State(model, message),
  topic_name: String,
  event_name: String,
  payload: Json,
  except: Option(String),
) -> #(State(model, message), Int) {
  let subscribers =
    dict.get(state.topics, topic_name)
    |> result.unwrap(set.new())
    |> set.to_list()
  let recipients = case except {
    None -> subscribers
    Some(except_id) -> list.filter(subscribers, fn(id) { id != except_id })
  }
  state.logger
  |> log.debug("Broadcast dispatched", [
    #("topic", topic_name),
    #("event", event_name),
    #("recipient_count", int.to_string(list.length(recipients))),
    #("except", option_to_log_string(except)),
  ])
  case state.role {
    // Socket actor: it is the only possible recipient, so encode and send
    // inline exactly as the shared runtime did. Send failures are logged
    // by `send_frame_logged` in this, the only process that sees them.
    SocketActorRole(..) ->
      list.fold(recipients, #(state, 0), fn(accumulator, socket_id) {
        let #(state, count) = accumulator
        case dict.get(state.sockets, socket_id) {
          Ok(socket) -> {
            let state =
              send_push_frame(state, socket, topic_name, event_name, payload)
            #(state, count + 1)
          }
          Error(Nil) -> #(state, count)
        }
      })
    // Decision 1: the router resolves recipients and hands each one to its
    // own actor, so encoding happens on N schedulers instead of in this
    // turn, and only one process ever writes to a given transport.
    RouterRole(socket_actors:, ..) -> {
      list.each(recipients, fn(socket_id) {
        forward_socket_work(
          state,
          socket_actors,
          socket_id,
          Broadcast(topic_name, event_name, payload, except),
        )
      })
      #(state, list.length(recipients))
    }
  }
}

fn emit_broadcast(
  state: State(model, message),
  topic_name: String,
  event_name: String,
  payload: Json,
  except: Option(String),
  origin: telemetry.BroadcastOrigin,
  inline_recipients: Int,
) -> State(model, message) {
  let started_at = telemetry_start(state)
  let #(state, recipients) =
    local_broadcast(state, topic_name, event_name, payload, except)
  use <- bool.guard(when: !state.config.telemetry, return: state)
  telemetry.emit(
    True,
    telemetry.BroadcastStop(
      duration: telemetry.duration_since(started_at),
      recipients: recipients + inline_recipients,
      origin: origin,
    ),
  )
  state
}

fn broadcast_locally(
  state: State(model, message),
  topic_name: String,
  event_name: String,
  payload: Json,
) -> State(model, message) {
  let state =
    emit_broadcast(
      state,
      topic_name,
      event_name,
      payload,
      None,
      telemetry.Local,
      0,
    )
  case state.pubsub {
    Some(pubsub_instance) ->
      forward_pubsub(state, topic_name, fn() {
        pubsub.local_broadcast_from(
          pubsub_instance,
          process.self(),
          topic_name,
          event_name,
          payload,
        )
      })
    None -> Nil
  }
  state
}

/// Publishes a broadcast locally and across cluster PubSub.
///
/// A socket actor forwards the broadcast to the router via
/// `broadcast_from_socket` (sending its own inline copy only after router
/// admission succeeds so the sender stays in effect order without blocking
/// other subscribers); the router fans out and publishes to `state.pubsub`.
fn broadcast_with_pubsub(
  state: State(model, message),
  topic_name: String,
  event_name: String,
  payload: Json,
  except: Option(String),
) -> State(model, message) {
  // A socket actor owns neither the topic index nor the PubSub handle, so
  // everything it originates goes to the router, which fans out locally
  // (one hop per recipient) and forwards to other nodes.
  //
  // This socket's own copy is sent inline first, so a broadcast to a topic
  // it is joined to still lands in effect-list order instead of arriving a
  // round trip later, behind the frames that followed it. The only
  // `except` a socket actor ever originates is its own id (`BroadcastFrom`),
  // so the exclusion handed to the router is always this socket.
  case state.role {
    SocketActorRole(..) ->
      broadcast_from_socket(state, topic_name, event_name, payload, except)
    RouterRole(..) ->
      broadcast_from_router(state, topic_name, event_name, payload, except, 0)
  }
}

fn broadcast_from_socket(
  state: State(model, message),
  topic_name: String,
  event_name: String,
  payload: Json,
  except: Option(String),
) -> State(model, message) {
  case except, dict.keys(state.sockets) {
    None, [socket_id] -> {
      let inline_recipients = case
        dict.get(state.topics, topic_name)
        |> result.unwrap(set.new())
        |> set.contains(socket_id)
      {
        True -> 1
        False -> 0
      }
      // Publish before encoding or writing the sender's copy: its transport
      // must not block or prevent delivery to the other subscribers.
      use <- bool.guard(
        when: !admit_router_broadcast(
          state,
          SocketBroadcast(
            topic_name,
            event_name,
            payload,
            Some(socket_id),
            inline_recipients,
          ),
        ),
        return: state,
      )
      let #(state, _recipient_count) =
        local_broadcast(state, topic_name, event_name, payload, None)
      state
    }
    None, [] | None, [_, _, ..] | Some(_), _ -> {
      let message = Broadcast(topic_name, event_name, payload, except)
      let _admitted = admit_router_broadcast(state, message)
      state
    }
  }
}

fn broadcast_from_router(
  state: State(model, message),
  topic_name: String,
  event_name: String,
  payload: Json,
  except: Option(String),
  inline_recipients: Int,
) -> State(model, message) {
  let state =
    emit_broadcast(
      state,
      topic_name,
      event_name,
      payload,
      except,
      telemetry.Local,
      inline_recipients,
    )
  case state.pubsub {
    Some(pubsub_instance) ->
      forward_pubsub(state, topic_name, fn() {
        publish_broadcast(
          pubsub_instance,
          topic_name,
          event_name,
          payload,
          except,
        )
      })
    None -> Nil
  }
  state
}

fn publish_broadcast(
  instance: Pubsub(Json),
  topic_name: String,
  event_name: String,
  payload: Json,
  except: Option(String),
) -> Result(Nil, pubsub.PubsubError) {
  case except {
    None ->
      pubsub.broadcast_from(
        instance,
        process.self(),
        topic_name,
        event_name,
        payload,
      )
    Some(socket_id) ->
      pubsub.broadcast_from_socket(
        instance,
        process.self(),
        socket_id,
        topic_name,
        event_name,
        payload,
      )
  }
}

fn forward_pubsub(
  state: State(model, message),
  topic_name: String,
  send: fn() -> Result(Nil, pubsub.PubsubError),
) -> Nil {
  case send() {
    Ok(Nil) -> Nil
    Error(error) ->
      state.logger
      |> log.warn("PubSub forwarding failed; local delivery preserved", [
        #("topic", topic_name),
        #("reason", pubsub.describe_error(error)),
      ])
  }
}

fn admit_router_broadcast(
  state: State(model, message),
  message: Message(message),
) -> Bool {
  let admission = case state.router_inbox {
    Some(queue) -> work_queue.send(queue, message)
    None -> Error(overload.Unavailable)
  }
  case admission {
    Ok(Nil) -> True
    Error(error) -> {
      state.logger
      |> log.warn("Socket closing: broadcast admission rejected", [
        #("reason", overload.describe(error)),
      ])
      dict.keys(state.sockets)
      |> list.each(fn(socket_id) {
        close_socket_for_admission(state, socket_id, error)
      })
      False
    }
  }
}

/// Delivers a `pubsub.Message` received from another BEAM node to local topic
/// subscribers with `telemetry.Remote` origin, honoring `FromSocket`
/// exclusions.
fn handle_remote_broadcast(
  state: State(model, message),
  pubsub_message: pubsub.Message(Json),
) -> State(model, message) {
  let except = case pubsub_message.from {
    pubsub.FromSocket(_, socket_id) -> Some(socket_id)
    pubsub.System | pubsub.FromPid(_) -> None
  }
  emit_broadcast(
    state,
    pubsub_message.topic,
    pubsub_message.event,
    pubsub_message.payload,
    except,
    telemetry.Remote,
    0,
  )
}

// ── Rate limiting ───────────────────────────────────────────────────────────

fn check_message_rate(
  state: State(model, message),
  socket_id: String,
) -> #(State(model, message), Bool) {
  case state.config.message_limits {
    None -> #(state, True)
    Some(limits) -> {
      let bucket =
        dict.get(state.message_buckets, socket_id)
        |> result.lazy_unwrap(fn() { rate_limit.new_bucket(limits) })
      let #(bucket, taken) = rate_limit.take(bucket)
      #(
        State(
          ..state,
          message_buckets: dict.insert(state.message_buckets, socket_id, bucket),
        ),
        result.is_ok(taken),
      )
    }
  }
}

fn check_join_rate(
  state: State(model, message),
  socket_id: String,
) -> #(State(model, message), Bool) {
  case state.config.join_limits {
    None -> #(state, True)
    Some(limits) -> {
      let bucket =
        dict.get(state.join_buckets, socket_id)
        |> result.lazy_unwrap(fn() { rate_limit.new_bucket(limits) })
      let #(bucket, taken) = rate_limit.take(bucket)
      #(
        State(
          ..state,
          join_buckets: dict.insert(state.join_buckets, socket_id, bucket),
        ),
        result.is_ok(taken),
      )
    }
  }
}

fn resolve_channel_limits(
  config: Config,
  topic_name: String,
) -> Option(RateLimitConfig) {
  case
    list.find(config.topic_rates, fn(entry) {
      topic.matches(entry.0, topic_name)
    })
  {
    Ok(#(_pattern, limits)) -> limits
    Error(Nil) -> config.channel_limits
  }
}

fn check_channel_rate(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
) -> #(State(model, message), Bool) {
  case resolve_channel_limits(state.config, topic_name) {
    None -> #(state, True)
    Some(limits) -> take_channel_token(state, socket_id, topic_name, limits)
  }
}

fn take_channel_token(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  limits: RateLimitConfig,
) -> #(State(model, message), Bool) {
  let socket_buckets =
    dict.get(state.channel_buckets, socket_id)
    |> result.unwrap(dict.new())
  let capacity = state.config.channel_limiter_max_keys_per_socket
  let over_capacity = case dict.has_key(socket_buckets, topic_name) {
    True -> False
    False -> capacity > 0 && dict.size(socket_buckets) >= capacity
  }
  use <- bool.guard(when: over_capacity, return: #(state, False))
  let bucket =
    dict.get(socket_buckets, topic_name)
    |> result.lazy_unwrap(fn() { rate_limit.new_bucket(limits) })
  let #(bucket, taken) = rate_limit.take(bucket)
  let socket_buckets = dict.insert(socket_buckets, topic_name, bucket)
  #(
    State(
      ..state,
      channel_buckets: dict.insert(
        state.channel_buckets,
        socket_id,
        socket_buckets,
      ),
    ),
    result.is_ok(taken),
  )
}

fn remove_socket_rate_limits(
  state: State(model, message),
  socket_id: String,
) -> State(model, message) {
  State(
    ..state,
    message_buckets: dict.delete(state.message_buckets, socket_id),
    join_buckets: dict.delete(state.join_buckets, socket_id),
    channel_buckets: dict.delete(state.channel_buckets, socket_id),
  )
}

// ── Small helpers ───────────────────────────────────────────────────────────

fn error_reason(text: String) -> Json {
  json.object([#("reason", json.string(text))])
}

fn store_socket(
  state: State(model, message),
  socket: SocketState(model, message),
) -> State(model, message) {
  State(..state, sockets: dict.insert(state.sockets, socket.id, socket))
}

fn store_model(
  state: State(model, message),
  socket_id: String,
  model: model,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) -> store_socket(state, SocketState(..socket, model: model))
  }
}

fn send_error_reply(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  join_reference: Option(String),
  message_reference: Option(String),
  reason: Json,
) -> State(model, message) {
  send_status_reply(
    state,
    socket_id,
    topic_name,
    join_reference,
    message_reference,
    codec.StatusError,
    reason,
  )
}

fn send_status_reply(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  join_reference: Option(String),
  message_reference: Option(String),
  status: codec.ReplyStatus,
  payload: Json,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) ->
      send_encoded_frame(state, socket, topic_name, "reply", fn() {
        codec.encode_reply(socket.codec)(
          join_reference,
          message_reference,
          topic_name,
          status,
          payload,
        )
      })
  }
}

fn encoding_failure(
  state: State(model, message),
  socket_id: String,
) -> Option(codec.EncodeError) {
  case dict.get(state.sockets, socket_id) {
    Ok(SocketState(teardown_reason: Some(socket.EncodingFailed(error)), ..)) ->
      Some(error)
    Ok(_) | Error(Nil) -> None
  }
}

fn send_push_frame(
  state: State(model, message),
  socket: SocketState(model, message),
  topic_name: String,
  event_name: String,
  payload: Json,
) -> State(model, message) {
  send_encoded_frame(state, socket, topic_name, "push", fn() {
    codec.encode_push(socket.codec)(topic_name, event_name, payload)
  })
}

fn send_encoded_frame(
  state: State(model, message),
  socket: SocketState(model, message),
  topic_name: String,
  operation: String,
  encode: fn() -> Result(codec.Frame, codec.EncodeError),
) -> State(model, message) {
  use <- bool.guard(
    when: encoding_failure(state, socket.id) != None,
    return: state,
  )
  case encode() {
    Ok(frame) -> {
      let _send_result = send_frame_logged(state, socket, topic_name, frame)
      state
    }
    Error(error) -> {
      state.logger
      |> log.warn("Socket closing: outbound encoding rejected", [
        #("socket_id", socket.id),
        #("topic", topic_name),
        #("operation", operation),
        #("reason", codec.format_encode_error(error)),
      ])
      store_socket(
        state,
        SocketState(
          ..socket,
          teardown_reason: Some(socket.EncodingFailed(error)),
          teardown_joined_channels: case socket.teardown_reason {
            None -> set.size(socket.subscribed_topics)
            Some(_) -> socket.teardown_joined_channels
          },
        ),
      )
    }
  }
}

fn send_frame(
  socket: SocketState(model, message),
  frame: codec.Frame,
) -> Result(Nil, Nil) {
  case frame {
    codec.TextFrame(text) -> socket.send(text)
    codec.BinaryFrame(data) -> socket.send_binary(data)
  }
}

fn frame_kind(frame: codec.Frame) -> String {
  case frame {
    codec.TextFrame(_) -> "text"
    codec.BinaryFrame(_) -> "binary"
  }
}

fn send_frame_logged(
  state: State(model, message),
  socket: SocketState(model, message),
  topic_name: String,
  frame: codec.Frame,
) -> Result(Nil, Nil) {
  let send_result = send_frame(socket, frame)
  case send_result {
    Ok(Nil) ->
      state.logger
      |> log.debug("Outbound frame enqueued", [
        #("socket_id", socket.id),
        #("topic", topic_name),
        #("frame_kind", frame_kind(frame)),
      ])
    Error(Nil) ->
      state.logger
      |> log.warn("Outbound frame rejected", [
        #("socket_id", socket.id),
        #("topic", topic_name),
        #("frame_kind", frame_kind(frame)),
      ])
  }
  send_result
}

fn stop_reason_to_string(reason: StopReason) -> String {
  case reason {
    socket.Normal -> "normal"
    socket.Shutdown -> "shutdown"
    socket.HeartbeatTimeout -> "heartbeat_timeout"
    socket.Errored(message) -> message
    socket.AdmissionRejected(error) -> overload.describe(error)
    socket.EncodingFailed(_) -> "encoding_failed"
  }
}

fn option_to_log_string(value: Option(String)) -> String {
  value
  |> option.unwrap("")
  |> log.field
}

fn joined_topics_metadata(
  socket: SocketState(model, message),
) -> List(#(String, String)) {
  let topics = set.to_list(socket.subscribed_topics)
  [
    #("joined_topic_count", int.to_string(list.length(topics))),
    #("joined_topics", string.join(topics, ",")),
  ]
}

// ── Topic workers ───────────────────────────────────────────────────────────
//
// `beryl/channel` uses one process for each accepted topic. The socket actor
// owns the protocol state, heartbeats, rate limits, refs, subscriptions, and
// frame writes. One temporary worker owns the state and callbacks for each
// joined topic. A per-socket factory supervisor starts these workers. The
// supervisor does not restart a stopped worker because that worker held the
// join and authorization state. The client must rejoin.
//
// The worker runs `join` during initialization. The socket actor waits on
// `start_child`, as a Phoenix socket waits on `join/3`. The runtime needs the
// result before the join turn ends. The worker then waits until the socket
// actor indexes the join. This sequence prevents self-notifications from
// reaching subscribers before the subscription exists. After this point,
// messages and typed mail are asynchronous. The worker sends effects to the
// socket actor. The actor applies them in arrival order. This preserves order
// for one topic. beryl does not define an order across topics on one socket.
//
// The socket sends a close to the worker before it drops the topic's reply
// refs. The socket waits until the worker stops. The worker mailbox is FIFO,
// so the worker first reports results that it computed before the close. The
// socket applies these results before it completes the close. Thus, a client
// that sends a message and then leaves can still receive its reply.

/// Milliseconds `start_worker` waits for a topic worker's `open` callback
/// during `factory_supervisor.start_child`.
const worker_join_timeout_ms = 5000

/// Milliseconds a socket actor waits in `WorkerWait` for a topic worker's
/// `on_terminate` callback during normal topic close.
const worker_terminate_timeout_ms = 5000

/// Milliseconds a socket actor waits for a topic worker's `on_terminate`
/// callback during router shutdown so teardown fits inside
/// `stop_drain_timeout_ms`.
const stop_worker_terminate_timeout_ms = 1000

/// Hooks supplied by `beryl/channel` to pre-validate topic patterns (`accepts`)
/// and initialize per-topic worker actors (`open`) inside each socket actor.
pub type WorkerOpener {
  WorkerOpener(
    /// Fast pre-check run before spawning a worker to reject unknown topics.
    accepts: fn(String) -> Result(Nil, Json),
    /// Callback run inside the new worker actor's initializer to authorize
    /// the join and build the `Worker` callbacks.
    open: fn(WorkerContext) -> WorkerOutcome,
  )
}

/// Per-socket topic worker machinery stored in `SocketActorRole.workers`,
/// pairing `accepts` with the linked `Temporary` `factory_supervisor`.
type TopicWorkers {
  TopicWorkers(
    accepts: fn(String) -> Result(Nil, Json),
    factory: factory_supervisor.Supervisor(WorkerSpawn, WorkerStarted),
  )
}

/// Initialization arguments passed to `factory_supervisor.start_child` when
/// opening a topic worker, including `reply_reservation` on the socket queue
/// resized to cover the returned join reply and effects.
type WorkerSpawn {
  WorkerSpawn(
    socket_id: String,
    seed: ConnectSeed,
    topic: String,
    payload: Dynamic,
    reply_reservation: work_queue.Reservation,
  )
}

/// Tuple returned from `start_worker`: the worker's control `Subject`, its
/// `WorkerQueue`, and either `#(join_reply, initial_effects, presence_events)`
/// or the rejection JSON payload.
type WorkerStarted =
  #(
    Subject(WorkerMessage),
    work_queue.Queue(WorkerMessage),
    Result(
      #(Option(Json), List(Effect), Option(Subject(presence.Delivery))),
      Json,
    ),
  )

/// Control and work messages processed by a per-topic worker actor.
type WorkerMessage {
  /// Wakeup sent by the worker's `WorkerQueue` when input becomes available.
  WorkerAvailable
  /// Periodic 100 ms recovery tick reclaiming leaked producer leases on the
  /// worker queue.
  WorkerRecoveryTick
  /// Socket-to-worker acknowledgment releasing `reservation` on `link.input`
  /// after the socket actor applies a `WorkerReport`.
  WorkerReportApplied(work_queue.Reservation)
  /// Inbound client event forwarded from the socket actor to the worker.
  WorkerDeliver(
    event: String,
    payload: Dynamic,
    reference: Option(ReplyReference),
    source: Source,
  )
  /// Typed server-side `Mail` enqueued through `WorkerContext.deliver`.
  WorkerInfo(mail: Mail)
  /// Presence snapshot or diff delivered on the worker's observation subject.
  WorkerPresence(delivery: presence.Delivery)
  /// Socket-to-worker command to close input, run `on_terminate(reason)`,
  /// report `WorkerTerminated`, and stop.
  WorkerTerminate(reason: StopReason)
  /// Self-sent stop signal used when `open` rejected the join (`WorkerRefusing`).
  WorkerHalt
  /// Socket-to-worker signal sent once the topic is indexed, unholding queued
  /// work (and attaching `subscription` when observing presence).
  WorkerGo(subscription: Option(presence.Subscription))
}

/// Lifecycle state machine of a per-topic worker actor.
///
/// A worker starts in `WorkerHolding` after `open` accepts the join. On
/// `WorkerGo`, workers without presence move straight to `WorkerRunning`;
/// workers observing presence transition through `WorkerAwaitingPresence`
/// (initial snapshot) and `WorkerInitialized` (waiting for socket
/// acknowledgment of the initial snapshot) before replaying `held` messages
/// and entering `WorkerRunning`.
type WorkerState {
  /// Initialized and waiting for `WorkerGo` after the socket indexes the topic.
  WorkerHolding(worker: Worker, link: WorkerLink, held: List(WorkerMessage))
  /// Waiting for the initial `presence.Snapshot` before processing `held` work.
  WorkerAwaitingPresence(
    worker: Worker,
    link: WorkerLink,
    held: List(WorkerMessage),
  )
  /// Applied initial presence snapshot; waiting for the socket actor to finish
  /// applying its effects before entering `WorkerRunning`.
  WorkerInitialized(worker: Worker, link: WorkerLink, held: List(WorkerMessage))
  /// Actively serving `WorkerDeliver`, `WorkerInfo`, and `WorkerPresence`.
  WorkerRunning(worker: Worker, link: WorkerLink)
  /// Worker requested close, crashed, or failed admission; waiting for
  /// `WorkerTerminate` (and draining `current` acknowledgment first).
  WorkerClosing(worker: Worker, link: WorkerLink)
  /// Join was rejected during initialization; stops immediately on `WorkerHalt`.
  WorkerRefusing
}

/// Backpressure and reporting link connecting a topic worker actor to its
/// owning socket actor and `SocketQueue`.
///
/// `current` holds the single in-flight `ReportReservation` so a worker never
/// runs the next queued item before the socket actor applies the previous
/// report and replies with `WorkerReportApplied`.
type WorkerLink {
  WorkerLink(
    topic: String,
    report: fn(WorkerReport, Option(ReportReservation)) -> Nil,
    input: work_queue.Queue(WorkerMessage),
    subject: Subject(WorkerMessage),
    current: Option(ReportReservation),
    reserve_output: fn() ->
      Result(work_queue.Reservation, overload.AdmissionError),
    publish_output: fn(ReportReservation, WorkerReport) ->
      Result(work_queue.Reservation, overload.AdmissionError),
    release_output: fn(work_queue.Reservation) -> Nil,
    terminate: Option(StopReason),
    telemetry: Bool,
    effect_limits: overload.Limits,
    subscription: Option(presence.Subscription),
  )
}

/// Starts one per-topic worker actor, executing `open(context)` synchronously
/// inside the OTP initializer (within `worker_join_timeout_ms`), validating
/// initial effects and resizing `spawn.reply_reservation`, and entering
/// `WorkerHolding` on accept or `WorkerRefusing` on reject.
fn start_worker(
  open: fn(WorkerContext) -> WorkerOutcome,
  socket: Subject(Message(message)),
  socket_queue: work_queue.Queue(Message(message)),
  limits: overload.Limits,
  effect_limits: overload.Limits,
  telemetry: Bool,
  has_presence: Bool,
  spawn: WorkerSpawn,
) -> actor.StartResult(WorkerStarted) {
  actor.new_with_initialiser(worker_join_timeout_ms, fn(subject) {
    let input =
      work_queue.new_with_recovery(
        limits,
        overload.WorkerQueue,
        telemetry,
        fn() { process.send(subject, WorkerAvailable) },
        fn() { schedule_worker_recovery(subject) },
      )
    let events = process.new_subject()
    let context =
      socket.WorkerContext(
        socket_id: spawn.socket_id,
        seed: spawn.seed,
        topic: spawn.topic,
        payload: spawn.payload,
        deliver: fn(mail) { work_queue.send(input, WorkerInfo(mail)) },
        queue_snapshot: fn() { work_queue.snapshot(input) },
      )
    // Crash boundary: see `internal.rescue`.
    use outcome <- result.try(internal.rescue(fn() { open(context) }))
    use _ <- result.try(
      case outcome {
        socket.WorkerAccepted(reply:, effects:, ..) ->
          validate_effects(effects, effect_limits)
          |> result.try(fn(_) {
            work_queue.validate(
              #(reply, effects),
              overload.max_bytes(effect_limits),
              overload.CallbackBatch,
            )
          })
        socket.WorkerRejected(reason) ->
          work_queue.validate(
            reason,
            overload.max_bytes(effect_limits),
            overload.CallbackBatch,
          )
      }
      |> result.map_error(overload.describe),
    )
    use _ <- result.try(
      case outcome {
        socket.WorkerAccepted(reply:, effects:, ..) ->
          work_queue.resize(socket_queue, spawn.reply_reservation, #(
            reply,
            effects,
          ))
        socket.WorkerRejected(reason) ->
          work_queue.resize(socket_queue, spawn.reply_reservation, reason)
      }
      |> result.map_error(overload.describe),
    )
    let self = process.self()
    let link =
      WorkerLink(
        topic: spawn.topic,
        report: fn(report, reservation) {
          process.send(
            socket,
            WorkerReport(
              spawn.socket_id,
              spawn.topic,
              self,
              report,
              reservation,
            ),
          )
        },
        input: input,
        subject: subject,
        current: None,
        reserve_output: fn() { work_queue.retain_output(socket_queue, Nil) },
        publish_output: fn(reservation, report) {
          work_queue.publish_reserved(
            socket_queue,
            reservation.output,
            WorkerReport(
              spawn.socket_id,
              spawn.topic,
              self,
              report,
              Some(reservation),
            ),
          )
          |> result.map(fn(reservation) {
            // Stopping waits do not select the inbox's ordinary socket wake.
            process.send(socket, WorkAvailable)
            reservation
          })
        },
        release_output: fn(reservation) {
          work_queue.release(socket_queue, reservation)
        },
        terminate: None,
        telemetry:,
        effect_limits:,
        subscription: None,
      )
    let #(state, answer) = case outcome {
      socket.WorkerRejected(reason) -> {
        work_queue.close(input)
        process.send(subject, WorkerHalt)
        #(WorkerRefusing, Error(reason))
      }
      socket.WorkerAccepted(reply:, effects:, worker:) ->
        case worker.on_presence, has_presence {
          Some(_), False -> {
            work_queue.close(input)
            process.send(subject, WorkerHalt)
            #(
              WorkerRefusing,
              Error(
                json.object([
                  #(
                    "reason",
                    json.string(
                      "on_presence requires a configured presence handle",
                    ),
                  ),
                ]),
              ),
            )
          }
          callback, _ -> #(
            WorkerHolding(worker, link, []),
            Ok(#(reply, effects, option.map(callback, fn(_) { events }))),
          )
        }
    }
    actor.initialised(state)
    |> actor.selecting(
      process.new_selector()
      |> process.select(subject)
      |> process.select_map(events, WorkerPresence),
    )
    |> actor.returning(#(subject, input, answer))
    |> Ok
  })
  |> actor.on_message(handle_worker_msg)
  |> actor.start
}

/// OTP message handler driving the topic worker state machine across
/// `WorkerHolding`, presence initialization, `WorkerRunning`, `WorkerClosing`,
/// and `WorkerRefusing`.
fn handle_worker_msg(
  state: WorkerState,
  message: WorkerMessage,
) -> actor.Next(WorkerState, WorkerMessage) {
  case message {
    WorkerRecoveryTick -> {
      case state {
        WorkerHolding(_, link, _)
        | WorkerAwaitingPresence(_, link, _)
        | WorkerInitialized(_, link, _)
        | WorkerRunning(_, link)
        | WorkerClosing(_, link) -> work_queue.recover_active(link.input)
        WorkerRefusing -> Nil
      }
    }
    WorkerAvailable
    | WorkerReportApplied(_)
    | WorkerDeliver(..)
    | WorkerInfo(..)
    | WorkerPresence(..)
    | WorkerTerminate(..)
    | WorkerHalt
    | WorkerGo(_) -> Nil
  }
  case serve(state, message) {
    Ok(state) -> actor.continue(state)
    Error(Nil) -> actor.stop()
  }
}

fn schedule_worker_recovery(subject: Subject(WorkerMessage)) -> process.Timer {
  process.send_after(subject, 100, WorkerRecoveryTick)
}

fn serve(
  state: WorkerState,
  message: WorkerMessage,
) -> Result(WorkerState, Nil) {
  case state {
    WorkerRefusing -> Error(Nil)
    WorkerHolding(worker, link, held) ->
      case message {
        WorkerHalt -> Error(Nil)
        WorkerGo(subscription) -> {
          let link = WorkerLink(..link, subscription: subscription)
          let next = case subscription {
            None -> WorkerRunning(worker, link)
            Some(_) -> WorkerAwaitingPresence(worker, link, [])
          }
          list.try_fold(list.reverse(held), next, serve)
          |> result.try(fn(state) { serve(state, WorkerAvailable) })
        }
        WorkerAvailable | WorkerRecoveryTick | WorkerReportApplied(_) ->
          Ok(state)
        WorkerTerminate(reason) -> terminate_worker(worker, link, reason)
        WorkerDeliver(..) | WorkerInfo(..) | WorkerPresence(..) ->
          Ok(WorkerHolding(worker, link, [message, ..held]))
      }
    WorkerAwaitingPresence(worker, link, held) ->
      case message {
        WorkerHalt -> Error(Nil)
        WorkerGo(_) -> Ok(state)
        WorkerAvailable | WorkerRecoveryTick | WorkerReportApplied(_) ->
          Ok(state)
        WorkerTerminate(reason) -> terminate_worker(worker, link, reason)
        WorkerPresence(delivery) ->
          serve_initial_presence(worker, link, held, delivery)
        WorkerDeliver(..) | WorkerInfo(..) ->
          Ok(WorkerAwaitingPresence(worker, link, [message, ..held]))
      }
    WorkerInitialized(worker, link, held) ->
      case message {
        WorkerHalt -> Error(Nil)
        WorkerGo(_) ->
          list.try_fold(
            list.reverse(held),
            WorkerRunning(worker, WorkerLink(..link, current: None)),
            serve,
          )
          |> result.try(fn(state) { serve(state, WorkerAvailable) })
        WorkerAvailable | WorkerRecoveryTick | WorkerReportApplied(_) ->
          Ok(state)
        WorkerTerminate(reason) -> terminate_worker(worker, link, reason)
        WorkerDeliver(..) | WorkerInfo(..) | WorkerPresence(..) ->
          Ok(WorkerInitialized(worker, link, [message, ..held]))
      }
    WorkerRunning(worker, link) ->
      case message {
        WorkerHalt -> Error(Nil)
        WorkerGo(_) -> Ok(state)
        WorkerAvailable | WorkerRecoveryTick -> serve_worker_queue(worker, link)
        WorkerReportApplied(input) ->
          case link.current {
            Some(ReportReservation(input: Some(expected), ..))
              if expected == input
            -> {
              work_queue.release(link.input, input)
              serve_worker_queue(worker, WorkerLink(..link, current: None))
            }
            Some(_) | None -> Ok(state)
          }
        WorkerDeliver(event, payload, reference, source) ->
          Ok(
            worker_step(worker, link, source, None, fn() {
              worker.on_message(event, payload, reference)
            }),
          )
        WorkerInfo(mail) -> {
          let source =
            MessageSource(
              link.topic,
              telemetry.InfoMessage,
              start_time_if(link.telemetry),
            )
          Ok(
            worker_step(worker, link, source, None, fn() {
              worker.on_info(mail)
            }),
          )
        }
        WorkerPresence(delivery) ->
          queue_or_serve_presence(worker, link, delivery)
        WorkerTerminate(reason) -> {
          work_queue.close(link.input)
          serve_worker_queue(
            worker,
            WorkerLink(..link, terminate: Some(reason)),
          )
        }
      }
    WorkerClosing(worker, link) ->
      case message {
        WorkerHalt -> Error(Nil)
        WorkerGo(_)
        | WorkerDeliver(..)
        | WorkerInfo(..)
        | WorkerPresence(..)
        | WorkerAvailable
        | WorkerRecoveryTick -> Ok(state)
        WorkerReportApplied(input) ->
          case link.current {
            Some(ReportReservation(input: Some(expected), ..))
              if expected == input
            -> {
              work_queue.release(link.input, input)
              finish_closing_worker(worker, WorkerLink(..link, current: None))
            }
            Some(_) | None -> Ok(state)
          }
        WorkerTerminate(reason) -> {
          let link = case link.current {
            Some(ReportReservation(input: None, ..)) ->
              WorkerLink(..link, current: None)
            Some(_) | None -> link
          }
          finish_closing_worker(
            worker,
            WorkerLink(..link, terminate: Some(reason)),
          )
        }
      }
  }
}

fn serve_initial_presence(
  worker: Worker,
  link: WorkerLink,
  held: List(WorkerMessage),
  delivery: presence.Delivery,
) -> Result(WorkerState, Nil) {
  let next = case link.reserve_output() {
    Error(error) -> {
      link.report(WorkerAdmissionFailed(error, InfoSource(0)), None)
      WorkerClosing(worker, link)
    }
    Ok(output) -> {
      link.report(WorkerPresenceReady, None)
      serve_presence(
        worker,
        WorkerLink(..link, current: Some(ReportReservation(None, output))),
        delivery,
      )
    }
  }
  case next {
    WorkerRunning(worker, link) -> Ok(WorkerInitialized(worker, link, held))
    WorkerRefusing
    | WorkerHolding(..)
    | WorkerAwaitingPresence(..)
    | WorkerInitialized(..)
    | WorkerClosing(..) -> Ok(next)
  }
}

fn finish_closing_worker(
  worker: Worker,
  link: WorkerLink,
) -> Result(WorkerState, Nil) {
  case link.current, link.terminate {
    None, Some(reason) -> terminate_worker(worker, link, reason)
    None, None | Some(_), _ -> Ok(WorkerClosing(worker, link))
  }
}

fn serve_worker_queue(
  worker: Worker,
  link: WorkerLink,
) -> Result(WorkerState, Nil) {
  case link.current {
    Some(_) -> Ok(WorkerRunning(worker, link))
    None ->
      case work_queue.take(link.input) {
        Error(work_queue.Yielded) -> Ok(WorkerRunning(worker, link))
        Error(work_queue.Empty) ->
          case link.terminate {
            None -> Ok(WorkerRunning(worker, link))
            Some(reason) -> terminate_worker(worker, link, reason)
          }
        Ok(#(input, message)) ->
          case link.reserve_output() {
            Ok(output) ->
              serve_reserved_worker_message(
                worker,
                link,
                input,
                output,
                message,
              )
            Error(error) -> {
              work_queue.release(link.input, input)
              work_queue.close(link.input)
              link.report(WorkerAdmissionFailed(error, InfoSource(0)), None)
              Ok(WorkerClosing(worker, link))
            }
          }
      }
  }
}

fn queue_or_serve_presence(
  worker: Worker,
  link: WorkerLink,
  delivery: presence.Delivery,
) -> Result(WorkerState, Nil) {
  case link.current {
    None -> Ok(serve_presence(worker, link, delivery))
    Some(_) ->
      case work_queue.send(link.input, WorkerPresence(delivery)) {
        Ok(Nil) -> Ok(WorkerRunning(worker, link))
        Error(error) -> {
          link.report(WorkerAdmissionFailed(error, presence_source(link)), None)
          Ok(WorkerClosing(worker, link))
        }
      }
  }
}

fn serve_reserved_worker_message(
  worker: Worker,
  link: WorkerLink,
  input: work_queue.Reservation,
  output: work_queue.Reservation,
  message: WorkerMessage,
) -> Result(WorkerState, Nil) {
  let link =
    WorkerLink(..link, current: Some(ReportReservation(Some(input), output)))
  case message {
    WorkerPresence(delivery) -> Ok(serve_presence(worker, link, delivery))
    WorkerAvailable
    | WorkerRecoveryTick
    | WorkerReportApplied(_)
    | WorkerDeliver(..)
    | WorkerInfo(..)
    | WorkerTerminate(..)
    | WorkerHalt
    | WorkerGo(_) -> serve(WorkerRunning(worker, link), message)
  }
}

fn serve_presence(
  worker: Worker,
  link: WorkerLink,
  delivery: presence.Delivery,
) -> WorkerState {
  case worker.on_presence, link.subscription {
    Some(callback), Some(subscription) ->
      case link.current {
        Some(_) ->
          run_presence_callback(worker, link, delivery, subscription, callback)
        None ->
          reserve_presence_callback(
            worker,
            link,
            delivery,
            subscription,
            callback,
          )
      }
    Some(_), None -> WorkerRunning(worker, link)
    None, Some(_) -> WorkerRunning(worker, link)
    None, None -> WorkerRunning(worker, link)
  }
}

fn reserve_presence_callback(
  worker: Worker,
  link: WorkerLink,
  delivery: presence.Delivery,
  subscription: presence.Subscription,
  callback: fn(presence.Event) -> socket.WorkerStep,
) -> WorkerState {
  case work_queue.retain(link.input, delivery) {
    Error(error) -> {
      link.report(WorkerAdmissionFailed(error, presence_source(link)), None)
      WorkerClosing(worker, link)
    }
    Ok(input) ->
      reserve_presence_output(
        worker,
        link,
        input,
        delivery,
        subscription,
        callback,
      )
  }
}

fn reserve_presence_output(
  worker: Worker,
  link: WorkerLink,
  input: work_queue.Reservation,
  delivery: presence.Delivery,
  subscription: presence.Subscription,
  callback: fn(presence.Event) -> socket.WorkerStep,
) -> WorkerState {
  case link.reserve_output() {
    Error(error) -> {
      work_queue.release(link.input, input)
      link.report(WorkerAdmissionFailed(error, presence_source(link)), None)
      WorkerClosing(worker, link)
    }
    Ok(output) ->
      run_presence_callback(
        worker,
        WorkerLink(
          ..link,
          current: Some(ReportReservation(Some(input), output)),
        ),
        delivery,
        subscription,
        callback,
      )
  }
}

fn run_presence_callback(
  worker: Worker,
  link: WorkerLink,
  delivery: presence.Delivery,
  subscription: presence.Subscription,
  callback: fn(presence.Event) -> socket.WorkerStep,
) -> WorkerState {
  worker_step(
    worker,
    link,
    presence_source(link),
    Some(#(subscription, delivery.sequence)),
    fn() { callback(delivery.event) },
  )
}

fn presence_source(link: WorkerLink) -> Source {
  MessageSource(
    link.topic,
    telemetry.PresenceMessage,
    start_time_if(link.telemetry),
  )
}

/// Closes `link.input`, runs `worker.on_terminate(reason)` inside
/// `internal.rescue`, publishes any returned effects (or reports
/// `TerminationCrashed` / `TerminationOutputRejected`), and signals the worker
/// actor to stop.
fn terminate_worker(
  worker: Worker,
  link: WorkerLink,
  reason: StopReason,
) -> Result(WorkerState, Nil) {
  work_queue.close(link.input)
  // Cleanup must run even when ordinary output capacity is full.
  // Crash boundary: see `internal.rescue`.
  case internal.rescue(fn() { worker.on_terminate(reason) }) {
    Error(crash) ->
      link.report(WorkerTerminated(Error(TerminationCrashed(crash))), None)
    Ok([]) -> link.report(WorkerTerminated(Ok([])), None)
    Ok(effects) ->
      case publish_termination_effects(link, effects) {
        Ok(Nil) -> Nil
        Error(error) ->
          link.report(
            WorkerTerminated(Error(TerminationOutputRejected(error))),
            None,
          )
      }
  }
  Error(Nil)
}

fn publish_termination_effects(
  link: WorkerLink,
  effects: List(Effect),
) -> Result(Nil, overload.AdmissionError) {
  use _ <- result.try(validate_effects(effects, link.effect_limits))
  use output <- result.try(link.reserve_output())
  case
    link.publish_output(
      ReportReservation(None, output),
      WorkerTerminated(Ok(effects)),
    )
  {
    Ok(_) -> Ok(Nil)
    Error(error) -> {
      link.release_output(output)
      Error(error)
    }
  }
}

/// Executes one rescued worker callback turn, validates and publishes the
/// resulting `WorkerReport` using `link.current`, and transitions to
/// `WorkerRunning` or `WorkerClosing` on close, crash, or admission failure.
fn worker_step(
  worker: Worker,
  link: WorkerLink,
  source: Source,
  credit: Option(#(presence.Subscription, Int)),
  callback: fn() -> socket.WorkerStep,
) -> WorkerState {
  // Crash boundary: see `internal.rescue`.
  case internal.rescue(callback) {
    Ok(socket.WorkerContinue(next, effects)) -> {
      case
        publish_worker_report(
          link,
          WorkerRan(effects, False, source, credit),
          source,
        )
      {
        True -> WorkerRunning(next, link)
        False -> WorkerClosing(worker, WorkerLink(..link, current: None))
      }
    }
    Ok(socket.WorkerClose(effects)) -> {
      let published =
        publish_worker_report(
          link,
          WorkerRan(effects, True, source, credit),
          source,
        )
      WorkerClosing(
        worker,
        WorkerLink(..link, current: case published {
          True -> link.current
          False -> None
        }),
      )
    }
    Error(crash) -> {
      let published =
        publish_worker_report(link, WorkerCrashed(crash, source), source)
      WorkerClosing(
        worker,
        WorkerLink(..link, current: case published {
          True -> link.current
          False -> None
        }),
      )
    }
  }
}

fn publish_worker_report(
  link: WorkerLink,
  report: WorkerReport,
  source: Source,
) -> Bool {
  case link.current {
    None -> {
      link.report(
        WorkerCrashed("worker result has no reservation", source),
        None,
      )
      False
    }
    Some(reservation) -> {
      let admitted = case report {
        WorkerRan(effects, _, _, _) ->
          validate_effects(effects, link.effect_limits)
          |> result.try(fn(_) { link.publish_output(reservation, report) })
        WorkerPresenceReady
        | WorkerObservationFailed(..)
        | WorkerCrashed(..)
        | WorkerAdmissionFailed(..)
        | WorkerTerminated(..) -> link.publish_output(reservation, report)
      }
      case admitted {
        Ok(_) -> True
        Error(error) -> {
          link.release_output(reservation.output)
          release_optional_work(link.input, reservation.input)
          work_queue.close(link.input)
          link.report(WorkerAdmissionFailed(error, source), None)
          False
        }
      }
    }
  }
}

fn execute_worker_join(
  state: State(model, message),
  socket_id: String,
  socket: SocketState(model, message),
  workers: TopicWorkers,
  topic_name: String,
  payload: Dynamic,
  reference: JoinReference,
  source: Source,
  continuation: Continuation,
) -> Execution(model, message) {
  case workers.accepts(topic_name) {
    Error(reason) ->
      execute_update_result(
        state,
        socket_id,
        source,
        continuation,
        Ok(socket.Next(socket.model, [socket.RejectJoin(reference, reason)])),
      )
    Ok(Nil) ->
      execute_accepted_worker_join(
        state,
        socket_id,
        socket,
        workers.factory,
        topic_name,
        payload,
        reference,
        source,
        continuation,
      )
  }
}

fn execute_accepted_worker_join(
  state: State(model, message),
  socket_id: String,
  socket: SocketState(model, message),
  factory: factory_supervisor.Supervisor(WorkerSpawn, WorkerStarted),
  topic_name: String,
  payload: Dynamic,
  reference: JoinReference,
  source: Source,
  continuation: Continuation,
) -> Execution(model, message) {
  case work_queue.retain_output(state.inbox, Nil) {
    Error(error) ->
      execute_admission_failure(state, socket_id, source, continuation, error)
    Ok(reservation) -> {
      let spawn =
        WorkerSpawn(
          socket_id: socket_id,
          seed: socket.seed,
          topic: topic_name,
          payload: payload,
          reply_reservation: reservation,
        )
      let #(state, result) = case
        factory_supervisor.start_child(factory, spawn)
      {
        Ok(actor.Started(
          pid:,
          data: #(subject, queue, Ok(#(reply, effects, events))),
        )) -> {
          let worker =
            WorkerRef(
              subject:,
              pid:,
              monitor: process.monitor(pid),
              queue:,
              observer: option.map(events, WorkerObserver(_, None, None)),
            )
          let state =
            store_socket(
              state,
              SocketState(
                ..socket,
                workers: dict.insert(socket.workers, topic_name, worker),
              ),
            )
          #(
            state,
            Ok(
              socket.Next(socket.model, [
                socket.AcceptJoin(reference, reply),
                ..effects
              ]),
            ),
          )
        }
        Ok(actor.Started(data: #(_, _, Error(reason)), ..)) -> #(
          state,
          Ok(socket.Next(socket.model, [socket.RejectJoin(reference, reason)])),
        )
        // A panicking `join` failed the start with the crash boundary's
        // length-limited description; the other failures are described here.
        Error(actor.InitFailed(crash)) -> #(state, Error(crash))
        Error(actor.InitTimeout) -> #(
          state,
          Error(
            "join did not finish within "
            <> int.to_string(worker_join_timeout_ms)
            <> "ms",
          ),
        )
        Error(actor.InitExited(reason)) -> #(
          state,
          Error(exit_reason_to_string(reason)),
        )
      }
      execute_update_result_with_credit(
        state,
        socket_id,
        source,
        continuation,
        result,
        Some(reservation),
      )
    }
  }
}

fn release_worker(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) ->
      case dict.get(socket.workers, topic_name) {
        Ok(worker) -> {
          let next = start_observing(state, socket_id, topic_name, worker)
          store_socket(
            state,
            SocketState(
              ..socket,
              workers: dict.insert(socket.workers, topic_name, next),
            ),
          )
        }
        Error(Nil) -> state
      }
  }
}

fn release_initialized_worker(
  state: State(model, message),
  socket_id: String,
  subscription: presence.Subscription,
) -> Nil {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> Nil
    Ok(socket) ->
      list.each(dict.values(socket.workers), fn(worker) {
        case worker.observer {
          Some(WorkerObserver(subscription: Some(active), ..))
            if active == subscription
          -> process.send(worker.subject, WorkerGo(Some(subscription)))
          Some(_) | None -> Nil
        }
      })
  }
}

fn observation_failure_message(
  failure: presence.ObservationFailure,
) -> Message(message) {
  WorkerReport(
    failure.socket_id,
    failure.topic,
    failure.worker,
    WorkerObservationFailed(failure.reason),
    None,
  )
}

fn start_observing(
  state: State(model, message),
  socket_id: String,
  topic: String,
  worker: WorkerRef,
) -> WorkerRef {
  case worker.observer, state.config.presence {
    None, _ -> {
      process.send(worker.subject, WorkerGo(None))
      worker
    }
    Some(observer), Some(handle) -> {
      let failure =
        presence.ObservationFailure(
          socket_id,
          topic,
          worker.pid,
          presence.SourceUnavailable,
        )
      case
        presence.subscribe(
          handle,
          socket_id,
          topic,
          worker.pid,
          observer.events,
          state.presence_failures,
        )
      {
        Error(Nil) -> {
          process.send(state.presence_failures, failure)
          worker
        }
        Ok(subscription) -> {
          let timer =
            process.send_after(
              state.presence_failures,
              state.config.presence_op_timeout_ms,
              presence.ObservationFailure(
                ..failure,
                reason: presence.SubscriptionTimedOut,
              ),
            )
          process.send(worker.subject, WorkerGo(Some(subscription)))
          WorkerRef(
            ..worker,
            observer: Some(
              WorkerObserver(
                ..observer,
                subscription: Some(subscription),
                timer: Some(timer),
              ),
            ),
          )
        }
      }
    }
    Some(_), None -> {
      process.send(
        state.presence_failures,
        presence.ObservationFailure(
          socket_id,
          topic,
          worker.pid,
          presence.SourceUnavailable,
        ),
      )
      worker
    }
  }
}

fn cancel_observer_timer(timer: Option(process.Timer)) -> Nil {
  case timer {
    None -> Nil
    Some(timer) -> {
      let _cancelled = process.cancel_timer(timer)
      Nil
    }
  }
}

fn stop_observing(worker: WorkerRef) -> WorkerRef {
  case worker.observer {
    None -> worker
    Some(observer) -> {
      cancel_observer_timer(observer.timer)
      case observer.subscription {
        None -> Nil
        Some(subscription) -> presence.unsubscribe(subscription)
      }
      WorkerRef(..worker, observer: None)
    }
  }
}

fn ready_observer(observer: WorkerObserver) -> WorkerObserver {
  cancel_observer_timer(observer.timer)
  WorkerObserver(..observer, timer: None)
}

fn mark_presence_ready(
  state: State(model, message),
  socket_id: String,
  topic: String,
  pid: Pid,
) -> State(model, message) {
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) -> {
      let workers = case dict.get(socket.workers, topic) {
        Ok(worker) if worker.pid == pid -> {
          let observer = option.map(worker.observer, ready_observer)
          dict.insert(
            socket.workers,
            topic,
            WorkerRef(..worker, observer: observer),
          )
        }
        Ok(_) | Error(Nil) -> socket.workers
      }
      store_socket(state, SocketState(..socket, workers: workers))
    }
  }
}

fn observation_failed(
  state: State(model, message),
  socket_id: String,
  topic: String,
  reason: presence.ObservationError,
) -> Execution(model, message) {
  let active = {
    use socket <- result.try(dict.get(state.sockets, socket_id))
    use worker <- result.try(dict.get(socket.workers, topic))
    option.to_result(worker.observer, Nil)
  }
  case active {
    Error(Nil) -> Continue(state, [])
    Ok(observer)
      if reason == presence.SubscriptionTimedOut && observer.timer == None
    -> Continue(state, [])
    Ok(_) -> {
      let detail = presence.describe_observation_error(reason)
      state.logger
      |> log.error("Presence observation failed; closing topic", [
        #("socket_id", socket_id),
        #("topic", topic),
        #("reason", detail),
      ])
      Continue(state, [
        StepCloseTopic(topic, socket.Errored(detail), ContinueDriving),
      ])
    }
  }
}

fn handle_worker_report(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  pid: Pid,
  report: WorkerReport,
  reservation: Option(ReportReservation),
) -> State(model, message) {
  let state = case report {
    WorkerPresenceReady ->
      mark_presence_ready(state, socket_id, topic_name, pid)
    WorkerRan(..)
    | WorkerObservationFailed(..)
    | WorkerCrashed(..)
    | WorkerAdmissionFailed(..)
    | WorkerTerminated(..) -> state
  }
  case dict.get(state.sockets, socket_id) {
    Error(Nil) -> state
    Ok(socket) ->
      case dict.get(socket.workers, topic_name) {
        Ok(WorkerRef(pid: owner, ..) as worker) if owner == pid -> {
          let continuation =
            reservation
            |> option.map(ContinueAcknowledgingWorker(
              worker.subject,
              _,
              ContinueDriving,
            ))
            |> option.unwrap(ContinueDriving)
          run(state, socket_id, [
            StepWorkerReport(topic_name, report, continuation),
          ])
        }
        Ok(WorkerRef(..)) | Error(Nil) -> {
          case reservation {
            Some(reservation) ->
              work_queue.release(state.inbox, reservation.output)
            None -> Nil
          }
          state.logger
          |> log.debug("Worker report dropped: worker no longer owns topic", [
            #("socket_id", socket_id),
            #("topic", topic_name),
          ])
          state
        }
      }
  }
}

fn execute_worker_report(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  report: WorkerReport,
  continuation: Continuation,
) -> Execution(model, message) {
  case report {
    WorkerRan(effects, closing, source, credit) -> {
      // Convert a worker close request to a kick, as the shared interpreter
      // did. Do not add the kick when the topic is already closing because it
      // would produce a no-op warning.
      let effects = case
        closing && socket_subscribed(state, socket_id, topic_name)
      {
        True -> list.append(effects, [socket.KickTopic(topic_name)])
        False -> effects
      }
      let continuation = case credit, continuation {
        None, _ -> continuation
        Some(#(subscription, sequence)),
          ContinueAcknowledgingWorker(worker, reservation, outer)
        -> {
          ContinueAcknowledgingWorker(
            worker,
            reservation,
            ContinueObserverCredit(subscription, sequence, outer),
          )
        }
        Some(#(subscription, sequence)), ContinueDriving
        | Some(#(subscription, sequence)), ContinueObserverCredit(..)
        | Some(#(subscription, sequence)), ContinueKicks(..)
        | Some(#(subscription, sequence)), ContinueClosingTopic(..)
        | Some(#(subscription, sequence)), ContinueFinishingUpdate(..)
        -> ContinueObserverCredit(subscription, sequence, continuation)
      }
      Continue(state, [
        StepEffects(
          effects,
          None,
          [],
          ContinueFinishingUpdate(source, effects, continuation),
        ),
      ])
    }
    WorkerCrashed(crash, source) ->
      case continuation {
        ContinueAcknowledgingWorker(worker, reservation, outer) ->
          Continue(state, [
            StepAcknowledgeWorker(worker, reservation),
            StepWorkerReport(topic_name, report, outer),
          ])
        ContinueDriving
        | ContinueObserverCredit(..)
        | ContinueKicks(..)
        | ContinueClosingTopic(..)
        | ContinueFinishingUpdate(..) ->
          execute_update_crash(state, socket_id, source, continuation, crash)
      }
    WorkerAdmissionFailed(error, source) ->
      case continuation {
        ContinueAcknowledgingWorker(worker, reservation, outer) ->
          Continue(state, [
            StepAcknowledgeWorker(worker, reservation),
            StepWorkerReport(topic_name, report, outer),
          ])
        ContinueDriving
        | ContinueObserverCredit(..)
        | ContinueKicks(..)
        | ContinueClosingTopic(..)
        | ContinueFinishingUpdate(..) ->
          execute_admission_failure(
            state,
            socket_id,
            source,
            continuation,
            error,
          )
      }
    WorkerPresenceReady -> Continue(state, [])
    WorkerObservationFailed(reason) ->
      observation_failed(state, socket_id, topic_name, reason)
    // Only meaningful as the event a parked socket is waiting for.
    WorkerTerminated(..) ->
      Continue(state, continuation_steps(continuation, [], None))
  }
}

fn handle_worker_down(
  state: State(model, message),
  socket_id: String,
  down: process.Down,
) -> State(model, message) {
  let report = case down {
    process.ProcessDown(pid:, ..) -> take_worker_report(state.inbox, pid)
    process.PortDown(..) -> Error(Nil)
  }
  case report {
    Error(Nil) -> handle_worker_exit(state, socket_id, down)
    Ok(#(_, message)) -> {
      let state = dispatch_socket_msg(state, socket_id, message)
      case dict.has_key(state.suspended, socket_id) {
        True -> enqueue_socket_msg(state, socket_id, WorkerDown(down))
        False -> handle_worker_down(state, socket_id, down)
      }
    }
  }
}

fn handle_worker_exit(
  state: State(model, message),
  socket_id: String,
  down: process.Down,
) -> State(model, message) {
  case down, dict.get(state.sockets, socket_id) {
    process.PortDown(..), Ok(_)
    | process.PortDown(..), Error(Nil)
    | process.ProcessDown(..), Error(Nil)
    -> state
    process.ProcessDown(pid:, reason:, monitor: down_monitor), Ok(socket) -> {
      work_queue.release_producer(state.inbox, pid)
      let owned =
        dict.to_list(socket.workers)
        |> list.find(fn(entry) { { entry.1 }.pid == pid })
      case owned {
        // Its close already finished, or it was never this socket's.
        Error(Nil) -> handle_source_down(state, socket_id, socket, down_monitor)
        Ok(#(topic_name, worker)) -> {
          let _stopped = stop_observing(worker)
          let exit = exit_reason_to_string(reason)
          state.logger
          |> log.error("Topic worker exited; closing topic", [
            #("socket_id", socket_id),
            #("topic", topic_name),
            #("reason", exit),
          ])
          let state =
            store_socket(
              state,
              SocketState(
                ..socket,
                workers: dict.delete(socket.workers, topic_name),
              ),
            )
          run(state, socket_id, [
            StepCloseTopic(
              topic_name,
              socket.Errored("worker exited: " <> exit),
              ContinueDriving,
            ),
          ])
        }
      }
    }
  }
}

fn observer_owns_monitor(worker: WorkerRef, monitor: process.Monitor) -> Bool {
  case worker.observer {
    Some(WorkerObserver(subscription: Some(subscription), ..)) ->
      presence.subscription_monitor(subscription) == monitor
    Some(_) | None -> False
  }
}

fn handle_source_down(
  state: State(model, message),
  socket_id: String,
  socket: SocketState(model, message),
  monitor: process.Monitor,
) -> State(model, message) {
  let observed =
    dict.to_list(socket.workers)
    |> list.find(fn(entry) { observer_owns_monitor(entry.1, monitor) })
  case observed {
    Error(Nil) -> state
    Ok(#(topic, _)) ->
      run(state, socket_id, [
        StepWorkerReport(
          topic,
          WorkerObservationFailed(presence.SourceUnavailable),
          ContinueDriving,
        ),
      ])
  }
}

/// Stops presence observation on `worker` and initiates graceful worker
/// teardown for `topic_name`.
///
/// If the worker already exited, drains committed reports from `state.inbox`
/// and continues closing without waiting. During normal operation, sends
/// `WorkerTerminate(reason)` and parks in `WorkerWait` for
/// `worker_terminate_timeout_ms`; during shutdown, waits synchronously up to
/// `stop_worker_terminate_timeout_ms`.
fn close_worker_topic(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  worker: WorkerRef,
  close_join_ref: Option(String),
  reason: StopReason,
  continuation: Continuation,
) -> Execution(model, message) {
  let worker = stop_observing(worker)
  // A stopped worker has no termination callback to run. Its `Down` message
  // can still be queued or not yet received. Apply reports it committed
  // before death, then continue the close without a termination timeout.
  use <- bool.lazy_guard(when: !process.is_alive(worker.pid), return: fn() {
    let #(state, reports) =
      take_committed_worker_report_steps(state, socket_id, worker)
    work_queue.release_producer(state.inbox, worker.pid)
    state.logger
    |> log.error("Topic worker already exited; closing without on_terminate", [
      #("socket_id", socket_id),
      #("topic", topic_name),
    ])
    process.demonitor_process(worker.monitor)
    Continue(
      state,
      list.append(reports, [
        StepEffects(
          [],
          None,
          [],
          ContinueClosingTopic(topic_name, close_join_ref, reason, continuation),
        ),
      ]),
    )
  })
  case state.stopping {
    False -> {
      process.send(worker.subject, WorkerTerminate(reason))
      let timer =
        process.send_after(
          state.self_subject,
          worker_terminate_timeout_ms,
          WorkerTerminateTimedOut(socket_id, worker.pid),
        )
      Await(
        state,
        WorkerWait(topic_name, worker, close_join_ref, reason, continuation),
        timer,
        [],
      )
    }
    True -> {
      process.send(worker.subject, WorkerTerminate(reason))
      let #(state, message) =
        await_worker_terminated(
          state,
          socket_id,
          worker,
          monotonic_time_ms() + stop_worker_terminate_timeout_ms,
        )
      let effects =
        worker_termination_effects(
          state,
          socket_id,
          topic_name,
          worker,
          message,
        )
        |> option.unwrap([])
      work_queue.release_producer(state.inbox, worker.pid)
      process.demonitor_process(worker.monitor)
      Continue(
        state,
        list.append(
          [
            StepEffects(
              effects,
              None,
              [],
              ContinueClosingTopic(
                topic_name,
                close_join_ref,
                reason,
                continuation,
              ),
            ),
          ],
          report_release_steps(message),
        ),
      )
    }
  }
}

/// Resolves a parked `WorkerWait` when `WorkerTerminated`, `WorkerDown`, or
/// `WorkerTerminateTimedOut` arrives: extracts any in-flight `WorkerReport`
/// messages buffered in `State.queued` or committed to `state.inbox`, folds
/// failure reasons into the close reason, applies termination effects, and
/// schedules `ContinueClosingTopic` followed by the rest of `suspension.stack`.
fn resume_worker_close(
  state: State(model, message),
  socket_id: String,
  suspension: Suspension(message),
  message: Message(message),
) -> Option(State(model, message)) {
  case suspension.waiting {
    PresenceWait(..) -> None
    WorkerWait(topic_name, worker, close_join_ref, reason, continuation) -> {
      let awaited = worker.pid
      use effects <- option.map(worker_termination_effects(
        state,
        socket_id,
        topic_name,
        worker,
        message,
      ))
      work_queue.release_producer(state.inbox, worker.pid)
      let _cancelled = process.cancel_timer(suspension.timer)
      process.demonitor_process(worker.monitor)
      // The queue is newest-first, so prepending while folding it leaves
      // both halves oldest-first.
      let #(in_flight, others) =
        dict.get(state.queued, socket_id)
        |> result.unwrap([])
        |> list.fold(#([], []), fn(split, message) {
          case message {
            WorkerReport(worker: pid, report:, reservation:, ..)
              if pid == awaited
            -> #(
              [
                StepWorkerReport(
                  topic_name,
                  report,
                  reservation
                    |> option.map(ContinueAcknowledgingWorker(
                      worker.subject,
                      _,
                      ContinueDriving,
                    ))
                    |> option.unwrap(ContinueDriving),
                ),
                ..split.0
              ],
              split.1,
            )
            WorkerReport(..)
            | AdmitSocket(..)
            | SocketDisconnected(..)
            | RouteDecoded(..)
            | RouteDecodedBinary(..)
            | HandleBinary(..)
            | AppInfo(..)
            | Broadcast(..)
            | SocketBroadcast(..)
            | LocalBroadcast(..)
            | RemoteBroadcast(..)
            | CheckHeartbeats
            | GetStats(..)
            | PresenceAcknowledged(..)
            | PresenceOperationTimedOut(..)
            | Stop(..)
            | IndexJoin(..)
            | IndexLeave(..)
            | SocketConnected(..)
            | SocketTerminated(..)
            | SocketClosed(..)
            | RouterDown
            | SocketActorDown(..)
            | StopSocketActor
            | StopTimedOut
            | FinalizeForStop
            | StopPhaseDone(..)
            | WorkerDown(..)
            | WorkerTerminateTimedOut(..)
            | BootTimedOut
            | WorkAvailable
            | WorkRecoveryTick -> #(split.0, [message, ..split.1])
          }
        })
      let others = case state.stopping {
        True -> list.filter(others, is_worker_report)
        False -> others
      }
      let state =
        State(
          ..state,
          suspended: dict.delete(state.suspended, socket_id),
          queued: case others {
            [] -> dict.delete(state.queued, socket_id)
            _ -> dict.insert(state.queued, socket_id, list.reverse(others))
          },
        )
      // A direct termination report can overtake committed output in the inbox.
      let in_flight =
        list.append(in_flight, take_committed_inbox_steps(state, worker))
      // Failures change this close's reason; starting another close is too late.
      let #(reason, in_flight) =
        list.map_fold(in_flight, reason, fn(reason, step) {
          closing_worker_report_step(state, topic_name, reason, step)
        })
      let steps =
        list.append(list.flatten(in_flight), [
          StepEffects(
            effects,
            None,
            [],
            ContinueClosingTopic(
              topic_name,
              close_join_ref,
              reason,
              continuation,
            ),
          ),
          ..list.append(report_release_steps(message), suspension.stack)
        ])
      let state = run(state, socket_id, steps)
      case state.stopping {
        True -> state
        False -> drain_queue(state, socket_id)
      }
    }
  }
}

fn is_worker_report(message: Message(message)) -> Bool {
  case message {
    WorkerReport(..) -> True
    AdmitSocket(..)
    | SocketDisconnected(..)
    | RouteDecoded(..)
    | RouteDecodedBinary(..)
    | HandleBinary(..)
    | AppInfo(..)
    | Broadcast(..)
    | SocketBroadcast(..)
    | LocalBroadcast(..)
    | RemoteBroadcast(..)
    | CheckHeartbeats
    | GetStats(..)
    | PresenceAcknowledged(..)
    | PresenceOperationTimedOut(..)
    | Stop(..)
    | IndexJoin(..)
    | IndexLeave(..)
    | SocketConnected(..)
    | SocketTerminated(..)
    | SocketClosed(..)
    | RouterDown
    | SocketActorDown(..)
    | StopSocketActor
    | StopTimedOut
    | FinalizeForStop
    | StopPhaseDone(..)
    | WorkerDown(..)
    | WorkerTerminateTimedOut(..)
    | BootTimedOut
    | WorkAvailable
    | WorkRecoveryTick -> False
  }
}

fn is_worker_report_from(message: Message(message), pid: Pid) -> Bool {
  case message {
    WorkerReport(worker: owner, ..) -> owner == pid
    AdmitSocket(..)
    | SocketDisconnected(..)
    | RouteDecoded(..)
    | RouteDecodedBinary(..)
    | HandleBinary(..)
    | AppInfo(..)
    | Broadcast(..)
    | SocketBroadcast(..)
    | LocalBroadcast(..)
    | RemoteBroadcast(..)
    | CheckHeartbeats
    | GetStats(..)
    | PresenceAcknowledged(..)
    | PresenceOperationTimedOut(..)
    | Stop(..)
    | IndexJoin(..)
    | IndexLeave(..)
    | SocketConnected(..)
    | SocketTerminated(..)
    | SocketClosed(..)
    | RouterDown
    | SocketActorDown(..)
    | StopSocketActor
    | StopTimedOut
    | FinalizeForStop
    | StopPhaseDone(..)
    | WorkerDown(..)
    | WorkerTerminateTimedOut(..)
    | BootTimedOut
    | WorkAvailable
    | WorkRecoveryTick -> False
  }
}

fn is_worker_termination_report(message: Message(message)) -> Bool {
  case message {
    WorkerReport(report: WorkerTerminated(..), ..) -> True
    WorkerReport(report: WorkerRan(..), ..)
    | WorkerReport(report: WorkerPresenceReady, ..)
    | WorkerReport(report: WorkerObservationFailed(..), ..)
    | WorkerReport(report: WorkerCrashed(..), ..)
    | WorkerReport(report: WorkerAdmissionFailed(..), ..)
    | AdmitSocket(..)
    | SocketDisconnected(..)
    | RouteDecoded(..)
    | RouteDecodedBinary(..)
    | HandleBinary(..)
    | AppInfo(..)
    | Broadcast(..)
    | SocketBroadcast(..)
    | LocalBroadcast(..)
    | RemoteBroadcast(..)
    | CheckHeartbeats
    | GetStats(..)
    | PresenceAcknowledged(..)
    | PresenceOperationTimedOut(..)
    | Stop(..)
    | IndexJoin(..)
    | IndexLeave(..)
    | SocketConnected(..)
    | SocketTerminated(..)
    | SocketClosed(..)
    | RouterDown
    | SocketActorDown(..)
    | StopSocketActor
    | StopTimedOut
    | FinalizeForStop
    | StopPhaseDone(..)
    | WorkerDown(..)
    | WorkerTerminateTimedOut(..)
    | BootTimedOut
    | WorkAvailable
    | WorkRecoveryTick -> False
  }
}

fn closing_worker_report_step(
  state: State(model, message),
  topic_name: String,
  reason: StopReason,
  step: Step(message),
) -> #(StopReason, List(Step(message))) {
  case step {
    StepWorkerReport(_, WorkerCrashed(crash, _), continuation) -> {
      state.logger
      |> log.error("Worker callback failed during close", [
        #("topic", topic_name),
        #("crash", crash),
      ])
      #(socket.Errored(crash), continuation_steps(continuation, [], None))
    }
    StepWorkerReport(_, WorkerAdmissionFailed(error, _), continuation) -> {
      state.logger
      |> log.warn("Worker result rejected during close", [
        #("topic", topic_name),
        #("reason", overload.describe(error)),
      ])
      #(
        socket.AdmissionRejected(error),
        continuation_steps(continuation, [], None),
      )
    }
    StepWorkerReport(_, WorkerRan(..), _)
    | StepWorkerReport(_, WorkerPresenceReady, _)
    | StepWorkerReport(_, WorkerObservationFailed(..), _)
    | StepWorkerReport(_, WorkerTerminated(..), _)
    | StepProtocol(..)
    | StepEffects(..)
    | StepInput(..)
    | StepDeliverJoin(..)
    | StepBinaryTopics(..)
    | StepCloseTopic(..)
    | StepCloseCleanup(..)
    | StepCloseFinish(..)
    | StepDrive(..)
    | StepTeardown(..)
    | StepTeardownFinish(..)
    | StepFinishUpdate(..)
    | StepAcknowledgeWorker(..)
    | StepReleaseWork(..)
    | StepRestoreWorkerWait(..)
    | StepObserverCredit(..) -> #(reason, [step])
  }
}

fn report_release_steps(message: Message(message)) -> List(Step(message)) {
  case message {
    WorkerReport(reservation: Some(reservation), ..) -> [
      StepReleaseWork(reservation.output),
    ]
    WorkerReport(reservation: None, ..)
    | AdmitSocket(..)
    | SocketDisconnected(..)
    | RouteDecoded(..)
    | RouteDecodedBinary(..)
    | HandleBinary(..)
    | AppInfo(..)
    | Broadcast(..)
    | SocketBroadcast(..)
    | LocalBroadcast(..)
    | RemoteBroadcast(..)
    | CheckHeartbeats
    | GetStats(..)
    | PresenceAcknowledged(..)
    | PresenceOperationTimedOut(..)
    | Stop(..)
    | IndexJoin(..)
    | IndexLeave(..)
    | SocketConnected(..)
    | SocketTerminated(..)
    | SocketClosed(..)
    | RouterDown
    | SocketActorDown(..)
    | StopSocketActor
    | StopTimedOut
    | FinalizeForStop
    | StopPhaseDone(..)
    | WorkerDown(..)
    | WorkerTerminateTimedOut(..)
    | BootTimedOut
    | WorkAvailable
    | WorkRecoveryTick -> []
  }
}

fn worker_termination_effects(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  worker: WorkerRef,
  message: Message(message),
) -> Option(List(Effect)) {
  let awaited = worker.pid
  case message {
    WorkerReport(worker: pid, report: WorkerTerminated(outcome), ..)
      if pid == awaited
    -> {
      case outcome {
        Ok(effects) -> Some(effects)
        Error(error) -> {
          log_termination_error(state, socket_id, topic_name, error)
          Some([])
        }
      }
    }
    WorkerDown(process.ProcessDown(pid:, ..) as down) if pid == awaited -> {
      log_worker_exit(state, socket_id, topic_name, down)
      Some([])
    }
    WorkerTerminateTimedOut(worker: pid, ..) if pid == awaited -> {
      let timeout_ms = case state.stopping {
        True -> stop_worker_terminate_timeout_ms
        False -> worker_terminate_timeout_ms
      }
      kill_stuck_worker(state, socket_id, topic_name, worker, timeout_ms)
      Some([])
    }
    WorkerReport(..)
    | WorkerDown(..)
    | WorkerTerminateTimedOut(..)
    | AdmitSocket(..)
    | SocketDisconnected(..)
    | RouteDecoded(..)
    | RouteDecodedBinary(..)
    | HandleBinary(..)
    | AppInfo(..)
    | Broadcast(..)
    | SocketBroadcast(..)
    | LocalBroadcast(..)
    | RemoteBroadcast(..)
    | CheckHeartbeats
    | GetStats(..)
    | PresenceAcknowledged(..)
    | PresenceOperationTimedOut(..)
    | Stop(..)
    | IndexJoin(..)
    | IndexLeave(..)
    | SocketConnected(..)
    | SocketTerminated(..)
    | SocketClosed(..)
    | RouterDown
    | SocketActorDown(..)
    | StopSocketActor
    | StopTimedOut
    | FinalizeForStop
    | StopPhaseDone(..)
    | BootTimedOut
    | WorkAvailable
    | WorkRecoveryTick -> None
  }
}

fn log_worker_exit(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  down: process.Down,
) -> Nil {
  let reason = case down {
    process.ProcessDown(reason:, ..) | process.PortDown(reason:, ..) -> reason
  }
  state.logger
  |> log.error("Topic worker exited while closing", [
    #("socket_id", socket_id),
    #("topic", topic_name),
    #("reason", exit_reason_to_string(reason)),
  ])
}

fn kill_stuck_worker(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  worker: WorkerRef,
  timeout_ms: Int,
) -> Nil {
  state.logger
  |> log.error(
    "Topic worker did not finish its queued work and on_terminate in time; killing it",
    [
      #("socket_id", socket_id),
      #("topic", topic_name),
      #("timeout_ms", int.to_string(timeout_ms)),
    ],
  )
  process.kill(worker.pid)
}

fn log_termination_error(
  state: State(model, message),
  socket_id: String,
  topic_name: String,
  error: WorkerTerminationError,
) -> Nil {
  case error {
    TerminationCrashed(crash) ->
      state.logger
      |> log.error("Update crashed handling closed", [
        #("socket_id", socket_id),
        #("topic", topic_name),
        #("crash", crash),
      ])
    TerminationOutputRejected(error) ->
      state.logger
      |> log.warn("Termination output admission rejected", [
        #("socket_id", socket_id),
        #("topic", topic_name),
        #("reason", overload.describe(error)),
      ])
  }
}
