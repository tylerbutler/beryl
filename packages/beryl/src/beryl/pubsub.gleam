//// Distributed topic-based PubSub backed by Erlang OTP `pg` process groups.
////
//// Start a PubSub scope with `start(default_config())` or
//// `start(config_with_scope("my_scope"))`, create a process-bound
//// `Subscriber` with `subscriber`, subscribe with `join`/`leave`, receive
//// messages through a `process.Selector` with `selecting`, and publish with
//// `broadcast`, `broadcast_from`, `broadcast_from_socket`, or
//// `local_broadcast`.
////
//// Broadcasts are delivered between BEAM nodes as a raw 5-element tuple
//// `{scope, topic, event, payload, from}` so remote members in the same `pg`
//// scope receive messages directly.
////
//// ## Example
////
//// ```gleam
//// import beryl/pubsub
//// import gleam/erlang/process
////
//// let assert Ok(bus) = pubsub.start(pubsub.default_config())
//// let sub = pubsub.subscriber(bus)
//// let assert Ok(Nil) = pubsub.join(sub, "room:lobby")
////
//// let selector =
////   process.new_selector()
////   |> pubsub.selecting(sub, fn(message) { message })
////
//// let assert Ok(Nil) = pubsub.broadcast(bus, "room:lobby", "hello", "world")
//// let _received = process.selector_receive(selector, 1000)
//// ```

import beryl/error
import beryl/pubsub_membership
import beryl/pubsub_native
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Selector}
import gleam/list
import gleam/result

/// Errors returned by PubSub startup, membership changes, and broadcasts.
pub type PubsubError {
  /// Starting the supervised `pg` scope or membership registry failed.
  StartupFailed(error.OperationFailure)
  /// A synchronous call to the local membership registry actor failed.
  MembershipCallFailed(error.CallError)
  /// The `pg` scope restarted and is currently replaying memberships.
  ScopeRecovering
  /// A `pg` query or operation failed.
  PgUnavailable(error.OperationFailure)
  /// The subscriber's owner PID does not live on the local BEAM node.
  OwnerNotLocal
}

/// Formats a `PubsubError` as a human-readable string.
pub fn describe_error(failure: PubsubError) -> String {
  case failure {
    StartupFailed(reason) ->
      "PubSub startup failed: " <> error.describe_operation_failure(reason)
    MembershipCallFailed(reason) ->
      "PubSub membership call failed: " <> error.describe_call_error(reason)
    ScopeRecovering -> "PubSub scope recovering"
    PgUnavailable(reason) ->
      "PubSub pg unavailable: " <> error.describe_operation_failure(reason)
    OwnerNotLocal -> "PubSub owner is not local"
  }
}

fn registry_error_to_pubsub_error(
  failure: pubsub_membership.RegistryError,
) -> PubsubError {
  case failure {
    pubsub_membership.CallFailed(reason) -> MembershipCallFailed(reason)
    pubsub_membership.ScopeRecovering -> ScopeRecovering
    pubsub_membership.PgUnavailable(reason) -> PgUnavailable(reason)
    pubsub_membership.OwnerNotLocal -> OwnerNotLocal
  }
}

/// Message delivered to subscribed processes on a topic broadcast.
pub type Message(payload) {
  Message(topic: String, event: String, payload: payload, from: PubsubFrom)
}

/// Identifies the sender of a PubSub `Message`.
pub type PubsubFrom {
  /// Broadcast originated from the system with no excluded sender process.
  System
  /// Broadcast originated from `Pid`, which was excluded from delivery.
  FromPid(Pid)
  /// Broadcast originated from a socket (`String` socket ID) hosted by `Pid`.
  FromSocket(Pid, String)
}

/// Opaque configuration for starting a `Pubsub` instance.
///
/// Construct with `default_config` or `config_with_scope`.
pub opaque type PubsubConfig {
  PubsubConfig(
    // Erlang `pg` scope atom used for group isolation and message tagging.
    scope: atom.Atom,
  )
}

/// Handle to a running `pg`-backed PubSub scope typed by its message `payload`.
pub opaque type Pubsub(payload) {
  Pubsub(scope: atom.Atom, registry: pubsub_membership.Registry)
}

// ── FFI declarations ────────────────────────────────────────────────────────

@external(erlang, "beryl_pubsub_ffi", "start_pg_scope")
fn ffi_start_pg_scope(
  scope: atom.Atom,
) -> Result(pubsub_membership.Registry, error.OperationFailure)

fn members(
  instance: Pubsub(payload),
  topic: String,
  local_only: Bool,
) -> Result(List(Pid), PubsubError) {
  pubsub_membership.members(
    instance.registry,
    instance.scope,
    topic,
    local_only,
  )
  |> result.map_error(registry_error_to_pubsub_error)
}

fn unsafe_coerce_to_message(value: Dynamic) -> Message(payload) {
  pubsub_native.coerce_scoped_message(value)
}

// ── Public API ──────────────────────────────────────────────────────────────

/// Returns a `PubsubConfig` using the default `"beryl_pubsub"` `pg` scope.
pub fn default_config() -> PubsubConfig {
  PubsubConfig(scope: atom.create("beryl_pubsub"))
}

/// Returns a `PubsubConfig` using `name` as the `pg` scope atom.
///
/// Converts `name` into an Erlang atom via `atom.create`; use static or fixed
/// scope names rather than arbitrary user-supplied strings.
pub fn config_with_scope(name: String) -> PubsubConfig {
  PubsubConfig(scope: atom.create(name))
}

/// Starts (or attaches to) the supervised `pg` scope configured in `config`
/// and waits until its membership registry is ready.
///
/// ## Examples
///
/// ```gleam
/// import beryl/pubsub
///
/// let assert Ok(_bus) = pubsub.start(pubsub.config_with_scope("app_pubsub"))
/// ```
pub fn start(config: PubsubConfig) -> Result(Pubsub(payload), PubsubError) {
  use registry <- result.try(
    ffi_start_pg_scope(config.scope) |> result.map_error(StartupFailed),
  )
  use _ <- result.try(
    pubsub_membership.ready(registry)
    |> result.map_error(registry_error_to_pubsub_error),
  )
  Ok(Pubsub(scope: config.scope, registry: registry))
}

/// Process-bound subscription handle for joining topics, leaving topics, and
/// selecting incoming PubSub messages.
pub opaque type Subscriber(payload) {
  Subscriber(scope: atom.Atom, registry: pubsub_membership.Registry, owner: Pid)
}

/// Asynchronous membership handle used internally by runtime processes that
/// apply desired topic subscriptions without blocking on registry calls.
@internal
pub opaque type AsyncSubscriber(payload) {
  AsyncSubscriber(
    subscriber: Subscriber(payload),
    intent: pubsub_membership.Intent,
  )
}

/// Creates an `AsyncSubscriber` bound to the calling process with a fresh
/// membership intent generation.
@internal
pub fn async_subscriber(instance: Pubsub(payload)) -> AsyncSubscriber(payload) {
  AsyncSubscriber(subscriber(instance), pubsub_membership.new_intent())
}

/// Adds `subscriber`'s PubSub message pattern to `selector`.
@internal
pub fn selecting_async(
  selector: Selector(message),
  subscriber: AsyncSubscriber(payload),
  transform: fn(Message(payload)) -> message,
) -> Selector(message) {
  selecting(selector, subscriber.subscriber, transform)
}

/// Creates a `Subscriber` bound to `process.self()` on `pubsub_instance`.
pub fn subscriber(pubsub_instance: Pubsub(payload)) -> Subscriber(payload) {
  Subscriber(
    scope: pubsub_instance.scope,
    registry: pubsub_instance.registry,
    owner: process.self(),
  )
}

/// Subscribes `subscriber`'s bound process to `topic` synchronously through
/// the local membership registry.
pub fn join(
  subscriber: Subscriber(payload),
  topic: String,
) -> Result(Nil, PubsubError) {
  pubsub_membership.join(subscriber.registry, topic, subscriber.owner)
  |> result.map_error(registry_error_to_pubsub_error)
}

/// Unsubscribes `subscriber`'s bound process from `topic` synchronously
/// through the local membership registry.
pub fn leave(
  subscriber: Subscriber(payload),
  topic: String,
) -> Result(Nil, PubsubError) {
  pubsub_membership.leave(subscriber.registry, topic, subscriber.owner)
  |> result.map_error(registry_error_to_pubsub_error)
}

/// Records an asynchronous intent to join `topic` for `subscriber`.
@internal
pub fn join_async(
  subscriber: AsyncSubscriber(payload),
  topic: String,
) -> Result(Nil, Nil) {
  pubsub_membership.set_membership(
    subscriber.subscriber.registry,
    subscriber.intent,
    topic,
    True,
  )
}

/// Records an asynchronous intent to leave `topic` for `subscriber`.
@internal
pub fn leave_async(
  subscriber: AsyncSubscriber(payload),
  topic: String,
) -> Result(Nil, Nil) {
  pubsub_membership.set_membership(
    subscriber.subscriber.registry,
    subscriber.intent,
    topic,
    False,
  )
}

/// Extends `selector` to receive PubSub `Message(payload)` records for
/// `subscriber`'s scope and map them with `transform`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/pubsub
/// import gleam/erlang/process
///
/// let assert Ok(bus) = pubsub.start(pubsub.default_config())
/// let sub = pubsub.subscriber(bus)
/// let assert Ok(Nil) = pubsub.join(sub, "room:lobby")
///
/// let selector =
///   process.new_selector()
///   |> pubsub.selecting(sub, fn(message) { message.event })
/// let _next_event = process.selector_receive(selector, 1000)
/// ```
pub fn selecting(
  selector: Selector(message),
  subscriber: Subscriber(payload),
  transform: fn(Message(payload)) -> message,
) -> Selector(message) {
  process.select_record(selector, subscriber.scope, 4, fn(raw) {
    transform(unsafe_coerce_to_message(raw))
  })
}

/// Broadcasts `event` with `payload` to all `pg` subscribers of `topic` across
/// the cluster, tagging `from` as `System`.
pub fn broadcast(
  pubsub_instance: Pubsub(payload),
  topic: String,
  event: String,
  payload: payload,
) -> Result(Nil, PubsubError) {
  let message =
    Message(topic: topic, event: event, payload: payload, from: System)
  use members <- result.try(members(pubsub_instance, topic, False))
  list.each(members, fn(pid) {
    send_to_pid(pid, pubsub_instance.scope, message)
  })
  Ok(Nil)
}

/// Broadcasts `event` with `payload` to all `pg` subscribers of `topic` across
/// the cluster except `from`, tagging `from` as `FromPid(from)`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/pubsub
/// import gleam/erlang/process
///
/// let _ =
///   pubsub.broadcast_from(bus, process.self(), "room:lobby", "typing", "alice")
/// ```
pub fn broadcast_from(
  pubsub_instance: Pubsub(payload),
  from: Pid,
  topic: String,
  event: String,
  payload: payload,
) -> Result(Nil, PubsubError) {
  let message =
    Message(topic: topic, event: event, payload: payload, from: FromPid(from))
  use members <- result.try(members(pubsub_instance, topic, False))
  members
  |> list.filter(fn(pid) { pid != from })
  |> list.each(send_to_pid(_, pubsub_instance.scope, message))
  Ok(Nil)
}

/// Sends a single scoped PubSub message directly to `member`, tagged with
/// `FromPid(process.self())`.
@internal
pub fn send_to(
  pubsub_instance: Pubsub(payload),
  member: Pid,
  topic: String,
  event: String,
  payload: payload,
) -> Nil {
  send_to_pid(
    member,
    pubsub_instance.scope,
    Message(topic:, event:, payload:, from: FromPid(process.self())),
  )
}

/// Broadcasts `event` with `payload` to all `pg` subscribers of `topic` across
/// the cluster except `from`, tagging `from` as
/// `FromSocket(from, except_socket_id)`.
pub fn broadcast_from_socket(
  pubsub_instance: Pubsub(payload),
  from: Pid,
  except_socket_id: String,
  topic: String,
  event: String,
  payload: payload,
) -> Result(Nil, PubsubError) {
  let message =
    Message(
      topic: topic,
      event: event,
      payload: payload,
      from: FromSocket(from, except_socket_id),
    )
  use members <- result.try(members(pubsub_instance, topic, False))
  members
  |> list.filter(fn(pid) { pid != from })
  |> list.each(send_to_pid(_, pubsub_instance.scope, message))
  Ok(Nil)
}

/// Broadcasts `event` with `payload` to subscribers of `topic` on the local
/// BEAM node only, tagging `from` as `System`.
pub fn local_broadcast(
  pubsub_instance: Pubsub(payload),
  topic: String,
  event: String,
  payload: payload,
) -> Result(Nil, PubsubError) {
  let message =
    Message(topic: topic, event: event, payload: payload, from: System)
  use members <- result.try(members(pubsub_instance, topic, True))
  list.each(members, fn(pid) {
    send_to_pid(pid, pubsub_instance.scope, message)
  })
  Ok(Nil)
}

/// Broadcasts `event` with `payload` to subscribers of `topic` on the local
/// BEAM node except `from`, tagging `from` as `FromPid(from)`.
@internal
pub fn local_broadcast_from(
  pubsub_instance: Pubsub(payload),
  from: Pid,
  topic: String,
  event: String,
  payload: payload,
) -> Result(Nil, PubsubError) {
  let message =
    Message(topic: topic, event: event, payload: payload, from: FromPid(from))
  use members <- result.try(members(pubsub_instance, topic, True))
  members
  |> list.filter(fn(pid) { pid != from })
  |> list.each(send_to_pid(_, pubsub_instance.scope, message))
  Ok(Nil)
}

/// Returns the PIDs of all cluster-wide `pg` subscribers for `topic`.
pub fn subscribers(
  pubsub_instance: Pubsub(payload),
  topic: String,
) -> Result(List(Pid), PubsubError) {
  members(pubsub_instance, topic, False)
}

/// Returns the count of cluster-wide `pg` subscribers for `topic`.
pub fn subscriber_count(
  pubsub_instance: Pubsub(payload),
  topic: String,
) -> Result(Int, PubsubError) {
  subscribers(pubsub_instance, topic) |> result.map(list.length)
}

fn send_to_pid(pid: Pid, scope: atom.Atom, message: Message(payload)) -> Nil {
  pubsub_native.send(
    pid,
    scope,
    message.topic,
    message.event,
    message.payload,
    message.from,
  )
}
