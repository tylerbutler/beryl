//// Connection admission and per-IP rate limiter with ETS checkpoint recovery
//// across actor restarts.
////
//// ## Supervision topology
////
//// `supervised` starts a `RestForOne` pair:
//// 1. A checkpoint manager (`start_checkpoint_manager`) that owns a public
////    `OrderedSet` cancellation index and acts as the `beryl_heirloom` heir
////    for a private checkpoint `Set` storing active reservations and per-IP
////    rate buckets.
//// 2. The limiter actor (`start_named`), which claims the checkpoint table on
////    startup, restores live reservations and rate buckets, reclaims durable
////    cancellations, re-arms the manager as heir (`EstablishedCheckpoint`),
////    and persists mutations before replying.
////
//// ## Permit lifecycle and crash safety
////
//// Permits move through three steps: `acquire_optional` (during HTTP
//// upgrade), `bind_optional` (transferring monitor ownership to the
//// WebSocket connection process), and `release_optional` (writing to the
//// public cancellation table, revoking the atomic token, and sending
//// `Release`).
////
//// Each permit holds a three-state atomic `ReservationToken` (`pending`,
//// `accepted`, `cancelled`). If an `Acquire` caller times out, crashes, or
//// releases during a limiter restart, the cancelled token and durable
//// cancellation table let `reclaim_cancelled_holders`, `RecoverQueue`, or
//// restart recovery reclaim the slot without losing capacity.

import beryl/endpoint
import beryl/log
import beryl/overload
import beryl/rate_limit
import beryl/work_queue
import beryl_heirloom as heirloom
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/erlang/reference
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import rasa/atomic
import rasa/monotonic

/// Timeout in milliseconds for synchronous `Acquire` and `Bind` calls through
/// the limiter work queue.
const registry_call_timeout_ms = 100

/// Total timeout budget in milliseconds for claiming the cancellation table
/// and ETS checkpoint transfer from the checkpoint manager during startup.
const checkpoint_handoff_timeout_ms = 900

/// Interval in milliseconds between idle rate-bucket sweeps.
const bucket_sweep_interval_ms = 60_000

/// Interval in milliseconds between periodic `RecoverQueue` ticks that
/// reclaim durable cancellations and restart stalled queue drains.
const queue_recovery_interval_ms = 100

/// Nanoseconds per second used to compute `bucket_ttl_ns`.
const one_second_ns = 1_000_000_000

/// Returns the current Erlang monotonic timestamp in nanoseconds.
fn monotonic_time_ns() -> Int {
  monotonic.time(monotonic.Nanosecond)
}

/// Three-state atomic lifecycle flag shared between a caller, its `Permit`,
/// and the limiter's `Reservation` row (`pending_token` -> `accepted_token`
/// or `cancelled_token`).
type ReservationToken =
  atomic.Atomic

/// Initial token state while an `Acquire` call is in flight; restart recovery
/// CAS-cancels pending tokens so stale replies cannot grant reclaimed slots.
const pending_token = 0

/// Token state after the `Acquire` caller receives and accepts its `Permit`.
const accepted_token = 1

/// Terminal token state set on timeout, recovery revocation, or release.
const cancelled_token = 2

/// Allocates a new `ReservationToken` initialized to `pending_token` (`0`).
fn new_reservation_token() -> ReservationToken {
  atomic.new()
}

/// Transitions `token` to `cancelled_token`. Returns `True` when this call
/// changed the state from active to cancelled, or `False` if cancelled before.
fn cancel_reservation_token(token: ReservationToken) -> Bool {
  atomic.exchange(token, cancelled_token) != cancelled_token
}

/// Returns `True` when `token` has not transitioned to `cancelled_token`.
fn reservation_token_active(token: ReservationToken) -> Bool {
  atomic.get(token) != cancelled_token
}

/// Handle referencing a named connection limiter actor and its `work_queue`.
pub opaque type ConnectionLimiter {
  ConnectionLimiter(subject: Subject(Message), name: process.Name(Message))
}

/// Held connection capacity permit tying an upgrade reservation reference to
/// its atomic `ReservationToken` and durable `CancellationTable`.
///
/// Transports bind the permit to the WebSocket connection process with
/// `bind_optional` and release it with `release_optional` (or let monitor
/// exit release it).
pub opaque type Permit {
  Permit(
    limiter: ConnectionLimiter,
    reservation: reference.Reference,
    token: ReservationToken,
    cancellations: CancellationTable,
  )
}

/// Per-IP token bucket paired with the monotonic nanosecond timestamp of its
/// last access for idle-bucket expiration.
type RateBucket {
  RateBucket(bucket: rate_limit.Bucket, last_seen_ns: Int)
}

/// Active connection slot tracked by the limiter and mirrored in the
/// checkpoint ETS table.
type Reservation {
  Reservation(ip: String, owner: Pid, monitor: Monitor, token: ReservationToken)
}

/// Private `heirloom` `Set` storing `CheckpointReady`, active reservations,
/// and per-IP rate buckets across limiter restarts.
type CheckpointTable =
  heirloom.Table(CheckpointKey, CheckpointValue)

/// Keys stored in `CheckpointTable`.
type CheckpointKey {
  /// Sentinel key proving the table finished initial persistence.
  CheckpointReady
  /// Key for one active `Reservation` row.
  ReservationKey(reference.Reference)
  /// Key for one per-IP `RateBucket` row.
  BucketKey(String)
}

/// Values stored in `CheckpointTable`; each variant pairs with its matching
/// `CheckpointKey`.
type CheckpointValue {
  /// Value paired with `CheckpointReady`.
  Ready
  /// Value paired with `ReservationKey`.
  SavedReservation(Reservation)
  /// Value paired with `BucketKey`.
  SavedBucket(RateBucket)
}

/// Deferred ETS write accumulated during one state transition and flushed in
/// insertion order by `persist`.
type CheckpointChange {
  /// Inserts or replaces `CheckpointKey` with `CheckpointValue`.
  Save(CheckpointKey, CheckpointValue)
  /// Deletes `CheckpointKey` from `CheckpointTable`.
  Remove(CheckpointKey)
}

/// Public `OrderedSet` owned by the checkpoint manager so permit holders can
/// publish cancellations even while the limiter actor is restarting.
type CancellationTable =
  heirloom.Table(CancellationKey, ReservationToken)

/// Key stored in `CancellationTable` identifying one cancelled reservation.
type CancellationKey {
  /// Marks `reference.Reference` as pending reclamation.
  Cancelled(reference.Reference)
}

/// Inserts `#(Cancelled(reservation), token)` into `table` with
/// `ets:insert_new/2`. Returns `Ok(True)` on first insertion or `Ok(False)`
/// if already indexed.
@external(erlang, "beryl_connection_limit_ffi", "cancel")
fn index_cancellation(
  table: CancellationTable,
  reservation: reference.Reference,
  token: ReservationToken,
) -> Result(Bool, heirloom.TableError)

/// Reads the first `#(reservation, token)` entry from `table`, or `Ok(None)`
/// when the cancellation index is empty.
@external(erlang, "beryl_connection_limit_ffi", "first_cancelled")
fn first_cancelled(
  table: CancellationTable,
) -> Result(
  Option(#(reference.Reference, ReservationToken)),
  heirloom.TableError,
)

/// Deletes `Cancelled(reservation)` from `table` after its slot is reclaimed.
@external(erlang, "beryl_connection_limit_ffi", "remove_cancelled")
fn remove_cancelled(
  table: CancellationTable,
  reservation: reference.Reference,
) -> Result(Nil, heirloom.TableError)

/// Returns all `#(CheckpointKey, CheckpointValue)` rows currently stored in
/// `table` for startup state reconstruction.
@external(erlang, "beryl_connection_limit_ffi", "checkpoint_entries")
fn checkpoint_entries(
  table: CheckpointTable,
) -> Result(List(#(CheckpointKey, CheckpointValue)), heirloom.TableError)

/// Deletes `key` from `table`.
@external(erlang, "beryl_connection_limit_ffi", "remove_checkpoint_entry")
fn remove_checkpoint_entry(
  table: CheckpointTable,
  key: CheckpointKey,
) -> Result(Nil, heirloom.TableError)

/// Provenance flag passed through `heirloom` heir data (`Bool`) telling the
/// starting limiter whether the checkpoint table should already hold
/// `CheckpointReady`.
type CheckpointOrigin {
  /// Brand-new checkpoint table (`False`) created on first startup.
  FreshCheckpoint
  /// Recovered checkpoint table (`True`) handed back after a limiter restart.
  EstablishedCheckpoint
}

/// Internal failures during checkpoint handoff, state restoration, or ETS
/// persistence; any error stops the limiter abnormally for supervisor restart.
type CheckpointError {
  /// An `EstablishedCheckpoint` lacked the `CheckpointReady` sentinel row.
  MissingCheckpointState
  /// A checkpoint key held an unexpected value variant.
  InvalidCheckpointState
  /// Reading from the checkpoint or cancellation ETS table failed.
  CheckpointLookupFailed(heirloom.TableError)
  /// Writing to or deleting from an ETS table failed.
  CheckpointWriteFailed(heirloom.TableError)
  /// Setting the checkpoint manager as table heir failed.
  CheckpointHeirFailed(heirloom.OwnershipError)
  /// Decoding the `Bool` heir payload from an ETS transfer failed.
  CheckpointTransferFailed(heirloom.TransferDecodeError)
  /// The checkpoint manager was unreachable or exited during handoff.
  CheckpointManagerUnavailable
  /// Startup handoff exceeded `checkpoint_handoff_timeout_ms`.
  CheckpointHandoffTimedOut
  /// Received an ETS transfer from an unexpected owner or without ownership.
  UnexpectedCheckpointTransfer
}

/// Internal message protocol for the checkpoint manager actor that retains
/// ETS table ownership across limiter restarts.
@internal
pub opaque type CheckpointMessage {
  /// Limiter startup request asking the manager to transfer the checkpoint
  /// table to `Pid`.
  ClaimCheckpoint(Pid)
  /// Limiter startup request fetching the shared public `CancellationTable`.
  GetCancellations(Subject(CancellationTable))
  /// ETS heir transfer notification delivering the checkpoint table back to
  /// the manager after a limiter exits.
  CheckpointTransferred(
    Result(
      heirloom.Transfer(CheckpointKey, CheckpointValue, Bool),
      heirloom.TransferDecodeError,
    ),
  )
  /// Monitor notification that a queued `PendingClaim` process exited before
  /// taking ownership.
  CheckpointClaimantDown(process.Down)
}

/// Ownership state machine of the checkpoint manager actor.
type CheckpointState {
  /// Manager owns `table` and can hand it to the next claimant at once.
  CheckpointAvailable(
    table: CheckpointTable,
    origin: CheckpointOrigin,
    cancellations: CancellationTable,
  )
  /// `holder` owns `table`; at most one live `pending` claimant waits for
  /// `holder` to return it via ETS heir transfer.
  CheckpointHeld(
    table: CheckpointTable,
    holder: Pid,
    pending: Option(PendingClaim),
    cancellations: CancellationTable,
  )
}

/// Queued replacement limiter waiting for the previous limiter to return the
/// checkpoint table via heir transfer.
type PendingClaim {
  PendingClaim(pid: Pid, monitor: Monitor)
}

/// Internal state of the connection limiter actor.
type State {
  State(
    inbox: work_queue.Queue(Message),
    draining: Bool,
    checkpoint: CheckpointTable,
    checkpoint_changes: List(CheckpointChange),
    max_per_ip: Int,
    max_total: Int,
    connection_rate: Option(rate_limit.RateLimitConfig),
    bucket_ttl_ns: Int,
    total: Int,
    counts: Dict(String, Int),
    rate_buckets: Dict(String, RateBucket),
    reservations: Dict(reference.Reference, Reservation),
    monitors: Dict(Monitor, reference.Reference),
    cancellations: CancellationTable,
  )
}

/// Internal message protocol for the connection limiter actor.
pub opaque type Message {
  /// Enqueued upgrade admission request checking capacity and per-IP rate.
  Acquire(
    reservation: reference.Reference,
    ip: String,
    limiter: ConnectionLimiter,
    owner: Pid,
    token: ReservationToken,
    reply: fn(Result(Permit, Nil)) -> Nil,
  )
  /// Enqueued request transferring permit monitoring to `owner`.
  Bind(
    reservation: reference.Reference,
    owner: Pid,
    reply: fn(Result(Nil, Nil)) -> Nil,
  )
  /// Work-queue cleanup item activated after an `Acquire` call finishes;
  /// releases `reservation` if `token` was cancelled before acceptance.
  Complete(reservation: reference.Reference, token: ReservationToken)
  /// Self-sent wakeup instructing the actor to pop one item from `inbox`.
  Drain(subject: Subject(Message))
  /// Periodic tick (100 ms) reclaiming durable cancellations and kicking
  /// `Drain` if idle.
  RecoverQueue(subject: Subject(Message))
  /// Direct asynchronous release sent after publishing to `cancellations`.
  Release(reservation: reference.Reference)
  /// Monitor exit notification for a tracked permit owner.
  HolderDown(down: process.Down)
  /// Periodic tick (60 s) evicting rate buckets idle for `bucket_ttl_ns`.
  Sweep(subject: Subject(Message))
  /// Synchronous shutdown request replying `Nil` before stopping the actor.
  Stop(reply: Subject(Nil))
}

/// Flushes accumulated `checkpoint_changes` to `state.checkpoint` in
/// insertion order (reversing the newest-first list) and clears the buffer.
fn persist(state: State) -> Result(State, CheckpointError) {
  // Debit rate history before saving a grant. A cancelled token is durable
  // before removal; each reservation row is the sole source of its count.
  use _ <- result.try(
    state.checkpoint_changes
    |> list.reverse
    |> list.try_each(fn(change) {
      case change {
        Save(key, value) -> heirloom.insert(state.checkpoint, key, value)
        Remove(key) -> remove_checkpoint_entry(state.checkpoint, key)
      }
    })
    |> result.map_error(CheckpointWriteFailed),
  )
  Ok(State(..state, checkpoint_changes: []))
}

/// Calls `persist` only when `changed` is `True`; otherwise returns `state`
/// unchanged.
fn persist_if_changed(
  state: State,
  changed: Bool,
) -> Result(State, CheckpointError) {
  use <- bool.guard(when: !changed, return: Ok(state))
  persist(state)
}

/// Persists checkpoint deletions if `state.total` dropped from `previous`,
/// stopping abnormally on ETS write failure.
fn continue_released(
  previous: State,
  state: State,
) -> actor.Next(State, Message) {
  case persist_if_changed(state, previous.total != state.total) {
    Ok(state) -> actor.continue(state)
    Error(error) -> actor.stop_abnormal(checkpoint_error_message(error))
  }
}

/// Validates `CheckpointReady` against `origin` and folds all checkpoint rows
/// into `initial` via `restore_checkpoint_entry`.
fn open_state(
  initial: State,
  origin: CheckpointOrigin,
) -> Result(State, CheckpointError) {
  use marker <- result.try(
    heirloom.lookup(initial.checkpoint, CheckpointReady)
    |> result.map_error(CheckpointLookupFailed),
  )
  case marker, origin {
    Some(Ready), _ -> {
      use entries <- result.try(
        checkpoint_entries(initial.checkpoint)
        |> result.map_error(CheckpointLookupFailed),
      )
      list.try_fold(entries, initial, restore_checkpoint_entry)
    }
    None, FreshCheckpoint -> Ok(initial)
    None, EstablishedCheckpoint -> Error(MissingCheckpointState)
    Some(SavedReservation(_)), _ | Some(SavedBucket(_)), _ ->
      Error(InvalidCheckpointState)
  }
}

/// Restores one checkpoint row during startup.
///
/// For `SavedReservation`, atomically CAS-cancels any `pending_token` so
/// pre-crash replies cannot later accept a discarded reservation; live
/// accepted owners receive fresh monitors, and dead or cancelled rows queue
/// deletion.
fn restore_checkpoint_entry(
  state: State,
  entry: #(CheckpointKey, CheckpointValue),
) -> Result(State, CheckpointError) {
  case entry {
    #(CheckpointReady, Ready) -> Ok(state)
    #(BucketKey(ip), SavedBucket(bucket)) ->
      Ok(
        State(
          ..state,
          rate_buckets: dict.insert(state.rate_buckets, ip, bucket),
        ),
      )
    #(ReservationKey(reservation), SavedReservation(holder)) -> {
      let Reservation(ip, owner, _old_monitor, token) = holder
      // An old reply cannot grant a slot after recovery discards its row.
      let _cancelled =
        atomic.compare_exchange(token, pending_token, cancelled_token)
      case process.is_alive(owner) && reservation_token_active(token) {
        True -> {
          let monitor = process.monitor(owner)
          let count = dict.get(state.counts, ip) |> result.unwrap(0)
          Ok(
            State(
              ..state,
              total: state.total + 1,
              counts: dict.insert(state.counts, ip, count + 1),
              reservations: dict.insert(
                state.reservations,
                reservation,
                Reservation(ip:, owner:, monitor:, token:),
              ),
              monitors: dict.insert(state.monitors, monitor, reservation),
            ),
          )
        }
        False ->
          Ok(
            State(..state, checkpoint_changes: [
              Remove(ReservationKey(reservation)),
              ..state.checkpoint_changes
            ]),
          )
      }
    }
    #(CheckpointReady, SavedReservation(_))
    | #(CheckpointReady, SavedBucket(_))
    | #(BucketKey(_), Ready)
    | #(BucketKey(_), SavedReservation(_))
    | #(ReservationKey(_), Ready)
    | #(ReservationKey(_), SavedBucket(_)) -> Error(InvalidCheckpointState)
  }
}

/// Formats `error` as a human-readable abnormal-stop reason or log message.
fn checkpoint_error_message(error: CheckpointError) -> String {
  case error {
    MissingCheckpointState -> "Connection limiter checkpoint state is missing"
    InvalidCheckpointState -> "Connection limiter checkpoint state is invalid"
    CheckpointLookupFailed(heirloom.TableDoesNotExist)
    | CheckpointWriteFailed(heirloom.TableDoesNotExist) ->
      "Connection limiter checkpoint table does not exist"
    CheckpointLookupFailed(heirloom.AccessDenied)
    | CheckpointWriteFailed(heirloom.AccessDenied) ->
      "Connection limiter checkpoint access denied"
    CheckpointHeirFailed(error) -> ownership_error_message(error)
    CheckpointTransferFailed(_) ->
      "Invalid connection limiter checkpoint transfer"
    CheckpointManagerUnavailable ->
      "Connection limiter checkpoint manager is unavailable"
    CheckpointHandoffTimedOut ->
      "Connection limiter checkpoint transfer timed out"
    UnexpectedCheckpointTransfer ->
      "Unexpected connection limiter checkpoint transfer"
  }
}

/// Formats a `beryl_heirloom` `OwnershipError` for logs and actor stop
/// reasons.
fn ownership_error_message(error: heirloom.OwnershipError) -> String {
  case error {
    heirloom.OwnershipTableDoesNotExist ->
      "Connection limiter checkpoint table does not exist"
    heirloom.NotOwner ->
      "Connection limiter checkpoint is not owned by the caller"
    heirloom.InvalidOwnershipHeir ->
      "Connection limiter checkpoint heir is unavailable"
    heirloom.RecipientNotAlive ->
      "Connection limiter checkpoint claimant has exited"
    heirloom.RecipientNotLocal ->
      "Connection limiter checkpoint claimant is not local"
    heirloom.RecipientIsOwner ->
      "Connection limiter checkpoint claimant already owns the table"
  }
}

/// Decodes the boolean heir-transfer flag (`True` -> `EstablishedCheckpoint`,
/// `False` -> `FreshCheckpoint`).
fn checkpoint_origin(established: Bool) -> CheckpointOrigin {
  use <- bool.guard(established, EstablishedCheckpoint)
  FreshCheckpoint
}

/// Transfers `table` to `claimant` via `heirloom.give_away`, transitioning to
/// `CheckpointHeld` on success or remaining `CheckpointAvailable` if
/// `claimant` already exited.
fn give_checkpoint(
  table: CheckpointTable,
  origin: CheckpointOrigin,
  claimant: Pid,
  cancellations: CancellationTable,
) -> actor.Next(CheckpointState, CheckpointMessage) {
  case heirloom.give_away(table, claimant, origin == EstablishedCheckpoint) {
    Ok(Nil) ->
      actor.continue(CheckpointHeld(table, claimant, None, cancellations))
    Error(heirloom.RecipientNotAlive) ->
      actor.continue(CheckpointAvailable(table, origin, cancellations))
    Error(error) -> actor.stop_abnormal(ownership_error_message(error))
  }
}

/// Records `claimant` as the single monitored `PendingClaim` while `holder`
/// still owns `table`, ignoring duplicate claims while an existing live
/// claimant waits.
fn retain_checkpoint_claim(
  table: CheckpointTable,
  holder: Pid,
  pending: Option(PendingClaim),
  claimant: Pid,
  cancellations: CancellationTable,
) -> actor.Next(CheckpointState, CheckpointMessage) {
  case pending {
    Some(PendingClaim(pid, _)) if pid == claimant ->
      actor.continue(CheckpointHeld(table, holder, pending, cancellations))
    Some(PendingClaim(pid, monitor)) ->
      case process.is_alive(pid) {
        True -> {
          log.warn(
            log.new("beryl.connection_limit"),
            "Duplicate checkpoint claim ignored",
            [],
          )
          actor.continue(CheckpointHeld(table, holder, pending, cancellations))
        }
        False -> {
          process.demonitor_process(monitor)
          retain_checkpoint_claim(table, holder, None, claimant, cancellations)
        }
      }
    None ->
      case process.is_alive(claimant) {
        True ->
          actor.continue(CheckpointHeld(
            table,
            holder,
            Some(PendingClaim(claimant, process.monitor(claimant))),
            cancellations,
          ))
        False ->
          actor.continue(CheckpointHeld(table, holder, None, cancellations))
      }
  }
}

/// Message handler for the checkpoint manager actor coordinating
/// `GetCancellations`, `ClaimCheckpoint`, ETS heir `CheckpointTransferred`
/// returns, and `CheckpointClaimantDown` exits.
fn handle_checkpoint_message(
  state: CheckpointState,
  message: CheckpointMessage,
) -> actor.Next(CheckpointState, CheckpointMessage) {
  case message, state {
    GetCancellations(reply), CheckpointAvailable(_, _, cancellations)
    | GetCancellations(reply), CheckpointHeld(_, _, _, cancellations)
    -> {
      process.send(reply, cancellations)
      actor.continue(state)
    }
    ClaimCheckpoint(claimant), CheckpointAvailable(table, origin, cancellations)
    -> give_checkpoint(table, origin, claimant, cancellations)
    ClaimCheckpoint(claimant),
      CheckpointHeld(table, holder, pending, cancellations)
    -> retain_checkpoint_claim(table, holder, pending, claimant, cancellations)
    CheckpointTransferred(Ok(heirloom.Transfer(table, previous_owner, data))),
      CheckpointHeld(expected, holder, pending, cancellations)
      if table == expected && previous_owner == holder
    ->
      case heirloom.owner(table) == Ok(process.self()), pending {
        True, Some(PendingClaim(pid, monitor)) -> {
          process.demonitor_process(monitor)
          give_checkpoint(table, checkpoint_origin(data), pid, cancellations)
        }
        True, None ->
          actor.continue(CheckpointAvailable(
            table,
            checkpoint_origin(data),
            cancellations,
          ))
        False, _ -> actor.continue(state)
      }
    CheckpointTransferred(_), _ -> {
      log.warn(
        log.new("beryl.connection_limit"),
        "Invalid ETS transfer ignored",
        [],
      )
      actor.continue(state)
    }
    CheckpointClaimantDown(process.ProcessDown(monitor, _, _)),
      CheckpointHeld(
        table,
        holder,
        Some(PendingClaim(_, expected)),
        cancellations,
      )
      if monitor == expected
    -> actor.continue(CheckpointHeld(table, holder, None, cancellations))
    CheckpointClaimantDown(_), _ -> actor.continue(state)
  }
}

/// Starts the checkpoint manager actor registered at `name`.
///
/// Creates the private checkpoint `Set` (with itself as `beryl_heirloom` heir)
/// and the public `OrderedSet` cancellation index, and hands ownership of the
/// checkpoint table to each restarting limiter upon `claim_checkpoint`.
@internal
pub fn start_checkpoint_manager(
  name: process.Name(CheckpointMessage),
) -> Result(actor.Started(Subject(CheckpointMessage)), actor.StartError) {
  actor.new_with_initialiser(1000, fn(named_subject) {
    let subject = endpoint.publish(name)
    let specification =
      heirloom.new("beryl_connection_limit_state", heirloom.Set)
      |> heirloom.with_access(heirloom.Private)
      |> heirloom.with_heir(process.self(), False)
    use table <- result.try(
      heirloom.create(specification)
      |> result.map_error(fn(error) {
        case error {
          heirloom.TableAlreadyExists ->
            "Connection limiter checkpoint already exists"
          heirloom.InvalidName -> "Invalid connection limiter checkpoint name"
          heirloom.InvalidHeir -> "Invalid connection limiter checkpoint heir"
          heirloom.InvalidOptions ->
            "Invalid connection limiter checkpoint options"
        }
      }),
    )
    use cancellations <- result.try(
      heirloom.new("beryl_connection_cancellations", heirloom.OrderedSet)
      |> heirloom.with_access(heirloom.Public)
      |> heirloom.create
      |> result.map_error(fn(error) {
        case error {
          heirloom.TableAlreadyExists ->
            "Connection limiter cancellation table already exists"
          heirloom.InvalidName -> "Invalid connection limiter cancellation name"
          heirloom.InvalidHeir -> "Invalid connection limiter cancellation heir"
          heirloom.InvalidOptions ->
            "Invalid connection limiter cancellation options"
        }
      }),
    )
    let selector =
      process.new_selector()
      |> process.select(named_subject)
      |> process.select(subject)
      |> process.select_monitors(CheckpointClaimantDown)
      |> heirloom.select_transfers(decode.bool, CheckpointTransferred)
    actor.initialised(CheckpointAvailable(table, FreshCheckpoint, cancellations))
    |> actor.selecting(selector)
    |> actor.returning(subject)
    |> Ok
  })
  |> actor.on_message(handle_checkpoint_message)
  |> actor.named(name)
  |> actor.start
}

/// Requests transfer of the checkpoint ETS table from `manager` to `claimant`.
///
/// If another live limiter still holds the table, `manager` queues at most
/// one live pending claimant and completes the handoff when the table returns
/// via ETS heir transfer.
@internal
pub fn claim_checkpoint(
  manager: Subject(CheckpointMessage),
  claimant: Pid,
) -> Nil {
  process.send(manager, ClaimCheckpoint(claimant))
}

/// Runs the limiter startup handoff with `manager` within
/// `checkpoint_handoff_timeout_ms`: captures the manager PID, fetches the
/// `CancellationTable`, claims the checkpoint table, and verifies ownership
/// and sender identity.
fn receive_checkpoint(
  manager: Subject(CheckpointMessage),
) -> Result(
  #(CheckpointTable, CheckpointOrigin, Pid, CancellationTable),
  CheckpointError,
) {
  let started_ms = monotonic.time(monotonic.Millisecond)
  use #(manager, owner) <- result.try(
    endpoint.capture(manager)
    |> result.replace_error(CheckpointManagerUnavailable),
  )
  use cancellations <- result.try(receive_cancellations(manager, owner))
  let monitor = process.monitor(owner)
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) {
      Error(CheckpointManagerUnavailable)
    })
    |> heirloom.select_transfers(decode.bool, fn(transfer) {
      result.map_error(transfer, CheckpointTransferFailed)
    })
  claim_checkpoint(manager, process.self())
  let remaining_ms =
    int.max(
      checkpoint_handoff_timeout_ms
        - { monotonic.time(monotonic.Millisecond) - started_ms },
      0,
    )
  let received = process.selector_receive(selector, remaining_ms)
  process.demonitor_process(monitor)
  use received <- result.try(result.replace_error(
    received,
    CheckpointHandoffTimedOut,
  ))
  use transfer <- result.try(received)
  case transfer {
    heirloom.Transfer(table, previous_owner, data) if previous_owner == owner ->
      case heirloom.owner(table) == Ok(process.self()) {
        True -> Ok(#(table, checkpoint_origin(data), owner, cancellations))
        False -> Error(UnexpectedCheckpointTransfer)
      }
    heirloom.Transfer(..) -> Error(UnexpectedCheckpointTransfer)
  }
}

/// Synchronously fetches the shared `CancellationTable` from `manager` while
/// monitoring `owner` against manager crash during startup.
fn receive_cancellations(
  manager: Subject(CheckpointMessage),
  owner: Pid,
) -> Result(CancellationTable, CheckpointError) {
  let reply = process.new_subject()
  let monitor = process.monitor(owner)
  let selector =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error(CheckpointManagerUnavailable)
    })
  process.send(manager, GetCancellations(reply))
  let received =
    process.selector_receive(selector, checkpoint_handoff_timeout_ms)
  process.demonitor_process(monitor)
  use received <- result.try(
    received |> result.replace_error(CheckpointHandoffTimedOut),
  )
  received
}

/// Builds a `RestForOne` supervisor child specification running the
/// checkpoint manager ahead of the named connection limiter actor.
///
/// Restarting the limiter preserves reservations and rate buckets in the
/// manager's ETS checkpoint; restarting the manager restarts the limiter.
@internal
pub fn supervised(
  max_per_ip: Int,
  max_total: Int,
  connection_rate: Int,
  connection_burst: Int,
  queue_limits: overload.Limits,
  name: process.Name(Message),
) -> supervision.ChildSpecification(static_supervisor.Supervisor) {
  let manager_name = process.new_name("beryl_connection_checkpoint")
  static_supervisor.new(static_supervisor.RestForOne)
  |> static_supervisor.restart_tolerance(intensity: 3, period: 5)
  |> static_supervisor.add(
    supervision.worker(fn() { start_checkpoint_manager(manager_name) }),
  )
  |> static_supervisor.add(
    supervision.worker(fn() {
      start_named(
        max_per_ip,
        max_total,
        connection_rate,
        connection_burst,
        queue_limits,
        name,
        process.named_subject(manager_name),
      )
    }),
  )
  |> static_supervisor.supervised
}

/// Delivers `outcome` to an `Acquire` caller and activates the reserved
/// work-queue cleanup entry on denial so the slot is not held open.
fn reply_to_acquire(
  inbox: work_queue.Queue(Message),
  reservation: reference.Reference,
  outcome: Result(Permit, Nil),
  reply: fn(Result(Permit, Nil)) -> Nil,
) -> Nil {
  reply(outcome)
  case outcome {
    Ok(_) -> Nil
    Error(Nil) -> complete_request(inbox, reservation)
  }
}

/// Main message handler for the connection limiter actor.
///
/// `Drain` pops one item per cycle from `state.inbox`, executes it, releases
/// the work-queue lease, and self-sends the next `Drain` so direct control
/// messages (`Release`, `HolderDown`, `Stop`) interleave between queued
/// requests.
fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    RecoverQueue(subject) -> {
      schedule_queue_recovery(subject)
      case persist_cancelled_holders(state) {
        Ok(state) ->
          case state.draining {
            True -> actor.continue(state)
            False -> handle_message(state, Drain(subject))
          }
        Error(error) -> actor.stop_abnormal(checkpoint_error_message(error))
      }
    }
    Drain(subject) ->
      case work_queue.take(state.inbox) {
        Error(work_queue.Empty) ->
          actor.continue(State(..state, draining: False))
        Error(work_queue.Yielded) -> {
          process.send(subject, Drain(subject))
          actor.continue(State(..state, draining: True))
        }
        Ok(#(lease, work)) -> {
          let next = handle_message(State(..state, draining: True), work)
          work_queue.release(state.inbox, lease)
          process.send(subject, Drain(subject))
          next
        }
      }
    Acquire(reservation, ip, limiter, owner, token, reply) -> {
      let acquired = {
        use #(state, changed, outcome) <- result.try(acquire_slot(
          state,
          reservation,
          ip,
          limiter,
          owner,
          token,
        ))
        use state <- result.try(persist_if_changed(state, changed))
        Ok(#(state, outcome))
      }
      case acquired {
        Ok(#(state, outcome)) -> {
          reply_to_acquire(state.inbox, reservation, outcome, reply)
          actor.continue(state)
        }
        Error(error) -> actor.stop_abnormal(checkpoint_error_message(error))
      }
    }
    Bind(reservation, owner, reply) -> {
      let bound = {
        use #(state, changed, outcome) <- result.try(bind_holder(
          state,
          reservation,
          owner,
        ))
        use state <- result.try(persist_if_changed(state, changed))
        Ok(#(state, outcome))
      }
      case bound {
        Ok(#(state, outcome)) -> {
          reply(outcome)
          actor.continue(state)
        }
        Error(error) -> actor.stop_abnormal(checkpoint_error_message(error))
      }
    }
    Complete(reservation, token) ->
      case reservation_token_active(token) {
        True -> actor.continue(state)
        False ->
          continue_released(state, release_reservation(state, reservation))
      }
    Release(reservation) ->
      continue_released(state, release_reservation(state, reservation))
    HolderDown(down) ->
      case down {
        process.ProcessDown(monitor, _pid, _reason) ->
          case dict.get(state.monitors, monitor) {
            Ok(reservation) ->
              continue_released(state, release_reservation(state, reservation))
            // Already explicitly released (or an unrelated monitor).
            Error(Nil) -> actor.continue(state)
          }
        process.PortDown(_, _, _) -> actor.continue(state)
      }
    Sweep(subject) -> {
      schedule_sweep(subject, state.connection_rate)
      let swept = sweep_idle_buckets(state)
      case
        persist_if_changed(
          swept,
          dict.size(swept.rate_buckets) != dict.size(state.rate_buckets),
        )
      {
        Ok(state) -> actor.continue(state)
        Error(error) -> actor.stop_abnormal(checkpoint_error_message(error))
      }
    }
    Stop(reply) -> {
      process.send(reply, Nil)
      actor.stop()
    }
  }
}

/// Evaluates an `Acquire` request against per-IP capacity, total capacity,
/// and per-IP connection rate.
///
/// When at capacity, drains `state.cancellations` first so pending releases
/// free slots before rejecting. Re-checks `reservation_token_active` after
/// debiting the rate bucket to avoid granting an already-cancelled permit.
fn acquire_slot(
  state: State,
  reservation: reference.Reference,
  ip: String,
  limiter: ConnectionLimiter,
  owner: Pid,
  reservation_token: ReservationToken,
) -> Result(#(State, Bool, Result(Permit, Nil)), CheckpointError) {
  use <- bool.guard(
    when: !process.is_alive(owner)
      || !reservation_token_active(reservation_token),
    return: Ok(#(state, False, Error(Nil))),
  )
  let previous_total = state.total
  use state <- result.try(case at_capacity(state, ip) {
    // A queued drain can overtake Release, but its token is already cancelled.
    True -> reclaim_cancelled_holders(state)
    False -> Ok(state)
  })
  let reclaimed = previous_total != state.total
  use <- bool.guard(
    when: at_capacity(state, ip),
    return: Ok(#(state, reclaimed, Error(Nil))),
  )
  let current =
    dict.get(state.counts, ip)
    |> result.unwrap(0)

  let #(state, connection_token) = take_connection_token(state, ip)
  let changed = reclaimed || option.is_some(state.connection_rate)
  case connection_token {
    Error(Nil) -> Ok(#(state, changed, Error(Nil)))
    Ok(Nil) -> {
      use <- bool.guard(
        when: !reservation_token_active(reservation_token),
        return: Ok(#(state, changed, Error(Nil))),
      )
      let monitor = process.monitor(owner)
      let holder = Reservation(ip:, owner:, monitor:, token: reservation_token)
      Ok(#(
        State(
          ..state,
          total: state.total + 1,
          counts: dict.insert(state.counts, ip, current + 1),
          reservations: dict.insert(state.reservations, reservation, holder),
          monitors: dict.insert(state.monitors, monitor, reservation),
          checkpoint_changes: [
            Save(ReservationKey(reservation), SavedReservation(holder)),
            ..state.checkpoint_changes
          ],
        ),
        True,
        Ok(Permit(
          limiter: limiter,
          reservation: reservation,
          token: reservation_token,
          cancellations: state.cancellations,
        )),
      ))
    }
  }
}

/// Returns `True` when `ip` reached `max_per_ip` or total active reservations
/// reached `max_total` (zero disables either cap).
fn at_capacity(state: State, ip: String) -> Bool {
  let current = dict.get(state.counts, ip) |> result.unwrap(0)
  state.max_per_ip > 0
  && current >= state.max_per_ip
  || state.max_total > 0
  && state.total >= state.max_total
}

/// Debits one token from `ip`'s connection-rate bucket when `connection_rate`
/// is enabled and records the updated `RateBucket` in `checkpoint_changes`.
fn take_connection_token(
  state: State,
  ip: String,
) -> #(State, Result(Nil, Nil)) {
  case state.connection_rate {
    None -> #(state, Ok(Nil))
    Some(config) -> {
      let bucket =
        dict.get(state.rate_buckets, ip)
        |> result.map(fn(entry) { entry.bucket })
        |> result.lazy_unwrap(fn() { rate_limit.new_bucket(config) })
      let #(bucket, taken) = rate_limit.take(bucket)
      let entry = RateBucket(bucket: bucket, last_seen_ns: monotonic_time_ns())
      #(
        State(
          ..state,
          rate_buckets: dict.insert(state.rate_buckets, ip, entry),
          checkpoint_changes: [
            Save(BucketKey(ip), SavedBucket(entry)),
            ..state.checkpoint_changes
          ],
        ),
        taken,
      )
    }
  }
}

/// Deletes rate buckets whose `last_seen_ns` is at least `bucket_ttl_ns` old
/// and queues matching `Remove(BucketKey(ip))` checkpoint deletions.
fn sweep_idle_buckets(state: State) -> State {
  let now = monotonic_time_ns()
  dict.fold(state.rate_buckets, state, fn(state, ip, entry) {
    use <- bool.guard(now - entry.last_seen_ns < state.bucket_ttl_ns, state)
    State(
      ..state,
      rate_buckets: dict.delete(state.rate_buckets, ip),
      checkpoint_changes: [Remove(BucketKey(ip)), ..state.checkpoint_changes],
    )
  })
}

/// Schedules the next `Sweep` tick after `bucket_sweep_interval_ms` when
/// `connection_rate` is enabled.
fn schedule_sweep(
  subject: Subject(Message),
  connection_rate: Option(rate_limit.RateLimitConfig),
) -> Nil {
  case connection_rate {
    None -> Nil
    Some(_) -> {
      let _timer =
        process.send_after(subject, bucket_sweep_interval_ms, Sweep(subject))
      Nil
    }
  }
}

/// Transfers monitor ownership of `reservation` from its upgrade caller to
/// `owner` (the WebSocket connection process).
///
/// Rejects and releases the reservation if its token or durable cancellation
/// entry is already cancelled; monitors the new `owner` before demonitoring
/// `current_monitor` so there is no unmonitored gap.
fn bind_holder(
  state: State,
  reservation: reference.Reference,
  owner: Pid,
) -> Result(#(State, Bool, Result(Nil, Nil)), CheckpointError) {
  case dict.get(state.reservations, reservation) {
    Error(Nil) -> Ok(#(state, False, Error(Nil)))
    Ok(Reservation(ip, current_owner, current_monitor, token)) -> {
      use cancellation <- result.try(
        heirloom.lookup(state.cancellations, Cancelled(reservation))
        |> result.map_error(CheckpointLookupFailed),
      )
      case
        reservation_token_active(token) && option.is_none(cancellation),
        current_owner == owner
      {
        False, _ ->
          Ok(#(release_reservation(state, reservation), True, Error(Nil)))
        True, True -> Ok(#(state, False, Ok(Nil)))
        True, False -> {
          let monitor = process.monitor(owner)
          process.demonitor_process(current_monitor)
          let holder = Reservation(ip:, owner:, monitor:, token:)
          Ok(#(
            State(
              ..state,
              reservations: dict.insert(state.reservations, reservation, holder),
              monitors: state.monitors
                |> dict.delete(current_monitor)
                |> dict.insert(monitor, reservation),
              checkpoint_changes: [
                Save(ReservationKey(reservation), SavedReservation(holder)),
                ..state.checkpoint_changes
              ],
            ),
            True,
            Ok(Nil),
          ))
        }
      }
    }
  }
}

/// Cancels `reservation`'s token, activates its work-queue cleanup, demonitors
/// its holder, decrements per-IP and total counts, and queues checkpoint
/// deletion.
fn release_reservation(
  state: State,
  reservation: reference.Reference,
) -> State {
  case dict.get(state.reservations, reservation) {
    Error(Nil) -> state
    Ok(Reservation(ip, _owner, monitor, token)) -> {
      let _cancelled = cancel_reservation_token(token)
      complete_request(state.inbox, reservation)
      process.demonitor_process(monitor)
      State(
        ..release_slot(state, ip),
        reservations: dict.delete(state.reservations, reservation),
        monitors: dict.delete(state.monitors, monitor),
        checkpoint_changes: [
          Remove(ReservationKey(reservation)),
          ..state.checkpoint_changes
        ],
      )
    }
  }
}

/// Loops over `state.cancellations`, revoking each token, releasing its
/// tracked reservation if present, and removing the durable cancellation row.
fn reclaim_cancelled_holders(state: State) -> Result(State, CheckpointError) {
  use cancelled <- result.try(
    first_cancelled(state.cancellations)
    |> result.map_error(CheckpointLookupFailed),
  )
  case cancelled {
    None -> Ok(state)
    Some(#(reservation, token)) -> {
      // Revoke before removing the durable index so restart recovery sees it.
      let _cancelled = cancel_reservation_token(token)
      let state = release_reservation(state, reservation)
      use _ <- result.try(
        remove_cancelled(state.cancellations, reservation)
        |> result.map_error(CheckpointWriteFailed),
      )
      reclaim_cancelled_holders(state)
    }
  }
}

/// Reclaims all pending durable cancellations and persists checkpoint
/// deletions if `total` decreased.
fn persist_cancelled_holders(state: State) -> Result(State, CheckpointError) {
  use recovered <- result.try(reclaim_cancelled_holders(state))
  persist_if_changed(recovered, recovered.total != state.total)
}

/// Decrements `state.total` (clamped at zero) and removes or decrements the
/// per-IP counter for `ip`.
fn release_slot(state: State, ip: String) -> State {
  let total = int.max(state.total - 1, 0)
  case dict.get(state.counts, ip) {
    Ok(count) if count > 1 ->
      State(
        ..state,
        total: total,
        counts: dict.insert(state.counts, ip, count - 1),
      )
    Ok(_) | Error(Nil) ->
      State(..state, total: total, counts: dict.delete(state.counts, ip))
  }
}

/// Submits an `Acquire` call with a reserved `Complete` cleanup item through
/// `limiter`'s work queue and CAS-accepts the returned `Permit` token from
/// `pending_token` to `accepted_token`.
fn request(limiter: ConnectionLimiter, ip: String) -> Result(Permit, Nil) {
  use inbox <- result.try(
    work_queue.lookup(limiter.name) |> result.replace_error(Nil),
  )
  let reservation = reference.new()
  let token = new_reservation_token()
  let outcome = case
    work_queue.call_with_cleanup(
      inbox,
      reservation,
      registry_call_timeout_ms,
      fn(reply) {
        Acquire(
          reservation: reservation,
          ip: ip,
          limiter: limiter,
          owner: process.self(),
          token: token,
          reply: reply,
        )
      },
      Complete(reservation, token),
    )
  {
    Ok(Ok(permit)) ->
      case atomic.compare_exchange(token, pending_token, accepted_token) {
        Ok(Nil) -> Ok(permit)
        Error(_) -> Error(Nil)
      }
    Ok(Error(Nil)) -> Error(Nil)
    Error(_) -> {
      let _cancelled = cancel_reservation_token(token)
      Error(Nil)
    }
  }
  complete_request(inbox, reservation)
  outcome
}

/// Activates the reserved `Complete` cleanup item for `reservation` in
/// `inbox`, logging a warning on unexpected queue errors.
fn complete_request(
  inbox: work_queue.Queue(Message),
  reservation: reference.Reference,
) -> Nil {
  case work_queue.activate_cleanup(inbox, reservation) {
    Ok(Nil) | Error(overload.Unavailable) -> Nil
    Error(error) ->
      log.warn(
        log.new("beryl.connection_limit"),
        "Connection cleanup activation failed",
        [#("reason", overload.describe(error))],
      )
  }
}

/// Schedules the next `RecoverQueue` tick after `queue_recovery_interval_ms`.
fn schedule_queue_recovery(subject: Subject(Message)) -> Nil {
  let _timer =
    process.send_after(
      subject,
      queue_recovery_interval_ms,
      RecoverQueue(subject),
    )
  Nil
}

/// Constructs the `actor.Builder` for the connection limiter actor, computing
/// `bucket_ttl_ns` so idle rate buckets remain for at least one full burst refill
/// window (minimum 60 seconds), claiming and restoring the checkpoint table,
/// reclaiming durable cancellations, and re-arming `manager` as table heir.
fn build(
  max_per_ip: Int,
  max_total: Int,
  connection_rate: Int,
  connection_burst: Int,
  queue_limits: overload.Limits,
  name: process.Name(Message),
  manager: Subject(CheckpointMessage),
) -> actor.Builder(State, Message, Subject(Message)) {
  let rate_config = case connection_rate > 0 {
    True ->
      Some(rate_limit.config(
        per_second: connection_rate,
        burst: connection_burst,
      ))
    False -> None
  }
  let effective_burst = case connection_burst {
    0 -> connection_rate
    burst -> burst
  }
  actor.new_with_initialiser(1000, fn(named_subject) {
    let subject = endpoint.publish(name)
    let timer_subject = subject
    let inbox =
      work_queue.new(queue_limits, overload.ConnectionQueue, False, fn() {
        process.send(subject, Drain(subject))
      })
    work_queue.name(inbox, name)
    use #(table, origin, manager_owner, cancellations) <- result.try(
      receive_checkpoint(manager) |> result.map_error(checkpoint_error_message),
    )
    let state =
      State(
        inbox: inbox,
        draining: False,
        checkpoint: table,
        checkpoint_changes: [Save(CheckpointReady, Ready)],
        max_per_ip: max_per_ip,
        max_total: max_total,
        connection_rate: rate_config,
        bucket_ttl_ns: int.max(
          bucket_sweep_interval_ms * 1_000_000,
          effective_burst * one_second_ns / int.max(connection_rate, 1),
        ),
        total: 0,
        counts: dict.new(),
        rate_buckets: dict.new(),
        reservations: dict.new(),
        monitors: dict.new(),
        cancellations: cancellations,
      )
    use state <- result.try(
      open_state(state, origin) |> result.map_error(checkpoint_error_message),
    )
    use state <- result.try(
      State(..state, inbox: inbox, draining: False)
      |> reclaim_cancelled_holders
      |> result.try(persist)
      |> result.map_error(checkpoint_error_message),
    )
    use _ <- result.try(
      heirloom.set_heir(table, manager_owner, True)
      |> result.map_error(fn(error) {
        checkpoint_error_message(CheckpointHeirFailed(error))
      }),
    )
    schedule_sweep(timer_subject, rate_config)
    schedule_queue_recovery(timer_subject)
    let selector =
      process.new_selector()
      |> process.select(named_subject)
      |> process.select(subject)
      |> process.select_monitors(HolderDown)
    actor.initialised(state)
    |> actor.selecting(selector)
    |> actor.returning(subject)
    |> Ok
  })
  |> actor.on_message(handle_message)
}

/// Starts the connection limiter actor under `name`, claiming its checkpoint
/// table from `manager`, restoring live reservations and rate buckets,
/// reclaiming durable cancellations, and re-arming `manager` as table heir.
@internal
pub fn start_named(
  max_per_ip: Int,
  max_total: Int,
  connection_rate: Int,
  connection_burst: Int,
  queue_limits: overload.Limits,
  name: process.Name(Message),
  manager: Subject(CheckpointMessage),
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  build(
    max_per_ip,
    max_total,
    connection_rate,
    connection_burst,
    queue_limits,
    name,
    manager,
  )
  |> actor.named(name)
  |> actor.start
}

/// Wraps a registered limiter process `name` in a `ConnectionLimiter` handle.
@internal
pub fn from_name(name: process.Name(Message)) -> ConnectionLimiter {
  ConnectionLimiter(subject: process.named_subject(name), name: name)
}

/// Returns the live PID currently registered for `limiter`, or `Error(Nil)`.
@internal
pub fn pid(limiter: ConnectionLimiter) -> Result(Pid, Nil) {
  process.subject_owner(limiter.subject)
}

/// Returns a point-in-time `overload.Occupancy` snapshot of `limiter`'s work
/// queue.
@internal
pub fn queue_snapshot(
  limiter: ConnectionLimiter,
) -> Result(overload.Occupancy, overload.AdmissionError) {
  use inbox <- result.try(work_queue.lookup(limiter.name))
  work_queue.snapshot(inbox)
}

/// Returns `True` when any connection limit (`max_per_ip`, `max_total`, or
/// `connection_rate`) is positive, indicating a limiter actor should start.
@internal
pub fn enabled(max_per_ip: Int, max_total: Int, connection_rate: Int) -> Bool {
  max_per_ip > 0 || max_total > 0 || connection_rate > 0
}

/// Delegates permit acquisition for `ip` to `request`.
fn acquire(limiter: ConnectionLimiter, ip: String) -> Result(Permit, Nil) {
  request(limiter, ip)
}

/// Acquires a `Permit` for `ip` when `limiter` is `Some(_)`, or succeeds with
/// `Ok(None)` when connection limiting is disabled.
///
/// Fails with `Error(Nil)` if per-IP count, total count, connection rate, or
/// queue admission rejects the request, or if the 100 ms call times out.
pub fn acquire_optional(
  limiter: Option(ConnectionLimiter),
  ip: String,
) -> Result(Option(Permit), Nil) {
  case limiter {
    None -> Ok(None)
    Some(limiter) -> acquire(limiter, ip) |> result.map(Some)
  }
}

/// Runs `bind_request` and invokes `release_with_cancel_hook` if binding
/// fails so no orphaned reservation leaks.
fn bind(permit: Permit, after_cancel: fn() -> Nil) -> Result(Nil, Nil) {
  let outcome = bind_request(permit)
  case outcome {
    Ok(Nil) -> Ok(Nil)
    Error(Nil) -> {
      release_with_cancel_hook(permit, after_cancel)
      Error(Nil)
    }
  }
}

/// Sends a synchronous `Bind` request for `permit.reservation` through the
/// limiter work queue with `registry_call_timeout_ms`.
fn bind_request(permit: Permit) -> Result(Nil, Nil) {
  use inbox <- result.try(
    work_queue.lookup(permit.limiter.name) |> result.replace_error(Nil),
  )
  case
    work_queue.call(inbox, registry_call_timeout_ms, fn(reply) {
      Bind(permit.reservation, process.self(), reply)
    })
  {
    Ok(outcome) -> outcome
    Error(_) -> Error(Nil)
  }
}

/// Transfers permit monitor ownership to `process.self()` when `permit` is
/// `Some(_)`, releasing the permit on bind failure.
pub fn bind_optional(permit: Option(Permit)) -> Result(Nil, Nil) {
  bind_optional_with_cancel_hook(permit, fn() { Nil })
}

/// Test-hooked variant of `bind_optional` that invokes `after_cancel` between
/// durable cancellation publication and sending `Release` on bind failure.
@internal
pub fn bind_optional_with_cancel_hook(
  permit: Option(Permit),
  after_cancel: fn() -> Nil,
) -> Result(Nil, Nil) {
  case permit {
    Some(permit) -> bind(permit, after_cancel)
    None -> Ok(Nil)
  }
}

/// Releases `permit` idempotently by writing its reservation to the durable
/// cancellation table, revoking its atomic token, invoking `after_cancel`,
/// and sending `Release` to the live limiter process.
@internal
pub fn release_with_cancel_hook(
  permit: Permit,
  after_cancel: fn() -> Nil,
) -> Nil {
  use <- bool.guard(when: !reservation_token_active(permit.token), return: Nil)
  // Publish first: a caller killed before the token exchange still leaves work.
  let indexed =
    index_cancellation(permit.cancellations, permit.reservation, permit.token)
  let _cancelled = cancel_reservation_token(permit.token)
  case indexed {
    Ok(False) -> Nil
    Ok(True) -> notify_release(permit, after_cancel)
    Error(heirloom.TableDoesNotExist) -> Nil
    Error(error) -> {
      log.warn(
        log.new("beryl.connection_limit"),
        "Connection cancellation publication failed",
        [#("reason", checkpoint_error_message(CheckpointWriteFailed(error)))],
      )
      notify_release(permit, after_cancel)
    }
  }
}

/// Invokes `after_cancel`, then sends `Release(permit.reservation)` directly
/// to the limiter's published endpoint if the limiter is alive.
fn notify_release(permit: Permit, after_cancel: fn() -> Nil) -> Nil {
  after_cancel()
  // Cancel before resolving the owner so live and restart recovery can reclaim it.
  case endpoint.capture(permit.limiter.subject) {
    Ok(#(subject, _owner)) -> process.send(subject, Release(permit.reservation))
    Error(Nil) -> Nil
  }
}

/// Releases `permit` when `Some(_)`; no-op on `None` or repeated calls.
pub fn release_optional(permit: Option(Permit)) -> Nil {
  case permit {
    Some(permit) -> release_with_cancel_hook(permit, fn() { Nil })
    None -> Nil
  }
}
