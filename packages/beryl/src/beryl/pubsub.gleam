
import beryl/error
import beryl/pubsub_membership
import beryl/pubsub_native
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Selector}
import gleam/list
import gleam/result

pub type PubsubError {
  StartupFailed(error.OperationFailure)
  MembershipCallFailed(error.CallError)
  ScopeRecovering
  PgUnavailable(error.OperationFailure)
  OwnerNotLocal
}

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

pub type Message(payload) {
  Message(topic: String, event: String, payload: payload, from: PubsubFrom)
}

pub type PubsubFrom {
  System
  FromPid(Pid)
  FromSocket(Pid, String)
}

pub opaque type PubsubConfig {
  PubsubConfig(
    scope: atom.Atom,
  )
}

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

pub fn default_config() -> PubsubConfig {
  PubsubConfig(scope: atom.create("beryl_pubsub"))
}

pub fn config_with_scope(name: String) -> PubsubConfig {
  PubsubConfig(scope: atom.create(name))
}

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

pub opaque type Subscriber(payload) {
  Subscriber(scope: atom.Atom, registry: pubsub_membership.Registry, owner: Pid)
}

@internal
pub opaque type AsyncSubscriber(payload) {
  AsyncSubscriber(
    subscriber: Subscriber(payload),
    intent: pubsub_membership.Intent,
  )
}

@internal
pub fn async_subscriber(instance: Pubsub(payload)) -> AsyncSubscriber(payload) {
  AsyncSubscriber(subscriber(instance), pubsub_membership.new_intent())
}

@internal
pub fn selecting_async(
  selector: Selector(message),
  subscriber: AsyncSubscriber(payload),
  transform: fn(Message(payload)) -> message,
) -> Selector(message) {
  selecting(selector, subscriber.subscriber, transform)
}

pub fn subscriber(pubsub_instance: Pubsub(payload)) -> Subscriber(payload) {
  Subscriber(
    scope: pubsub_instance.scope,
    registry: pubsub_instance.registry,
    owner: process.self(),
  )
}

pub fn join(
  subscriber: Subscriber(payload),
  topic: String,
) -> Result(Nil, PubsubError) {
  pubsub_membership.join(subscriber.registry, topic, subscriber.owner)
  |> result.map_error(registry_error_to_pubsub_error)
}

pub fn leave(
  subscriber: Subscriber(payload),
  topic: String,
) -> Result(Nil, PubsubError) {
  pubsub_membership.leave(subscriber.registry, topic, subscriber.owner)
  |> result.map_error(registry_error_to_pubsub_error)
}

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

pub fn selecting(
  selector: Selector(message),
  subscriber: Subscriber(payload),
  transform: fn(Message(payload)) -> message,
) -> Selector(message) {
  process.select_record(selector, subscriber.scope, 4, fn(raw) {
    transform(unsafe_coerce_to_message(raw))
  })
}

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

pub fn subscribers(
  pubsub_instance: Pubsub(payload),
  topic: String,
) -> Result(List(Pid), PubsubError) {
  members(pubsub_instance, topic, False)
}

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
