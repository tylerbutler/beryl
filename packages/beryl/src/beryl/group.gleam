//// Named channel groups for fanning out broadcasts across sets of topics.
////
//// Start a group registry under an OTP supervisor with `supervised` or
//// `supervised_with_config`, manage memberships with `create`, `delete`,
//// `add`, `remove`, `topics`, and `list_groups`, and broadcast to all topics
//// in a group with `broadcast`.
////
//// Groups are independent of the beryl runtime and run under your
//// application's supervision tree.
////
//// `Groups` handles are bound to the BEAM node where they were created; calls
//// made from another node return `Error(GroupCallFailed(CallUnavailable))`.
////
//// ## Example
////
//// ```gleam
//// import beryl
//// import beryl/group
//// import gleam/json
//// import gleam/otp/static_supervisor
////
//// pub fn announce(sockets: beryl.Sockets) -> Nil {
////   let #(groups, groups_spec) = group.supervised()
////   let assert Ok(_sup) =
////     static_supervisor.new(static_supervisor.OneForOne)
////     |> static_supervisor.add(groups_spec)
////     |> static_supervisor.start()
////
////   let assert Ok(Nil) = group.create(groups, "public")
////   let assert Ok(Nil) = group.add(groups, "public", "room:general")
////   let assert Ok(Nil) = group.add(groups, "public", "room:random")
////   let assert Ok(Nil) =
////     group.broadcast(
////       groups,
////       sockets,
////       "public",
////       "announcement",
////       json.object([#("text", json.string("Welcome"))]),
////     )
////   Nil
//// }
//// ```

import beryl
import beryl/error
import beryl/internal
import beryl/overload
import beryl/pubsub_native
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import gleam/set.{type Set}

/// A running groups instance.
///
/// This handle is opaque. Callers cannot forge the actor subject or depend
/// on its runtime representation.
///
/// ## Node affinity
///
/// The handle's origin is checked before resolving its registered subject. Keep a
/// `Groups` handle on the node where its child specification runs. Calls from
/// another BEAM node cannot reach the owning actor. All public operations,
/// including `broadcast`, return a typed call failure if the actor is
/// unavailable or the call times out.
pub opaque type Groups {
  Groups(origin: process.Pid, subject: Subject(Message), call_timeout_ms: Int)
}

/// Opaque configuration for a `Groups` registry handle.
///
/// Construct with `default_config` and adjust with `with_call_timeout`.
pub opaque type Config {
  Config(call_timeout_ms: Int)
}

/// Errors returned by group registry management operations.
pub type GroupError {
  /// A group with `name` already exists.
  GroupAlreadyExists(name: String)
  /// No group with `name` exists.
  GroupNotFound(name: String)
  /// The timeout was invalid, or the actor was unavailable, exited, or did not reply in time.
  GroupCallFailed(error.CallError)
}

/// A group lookup or one topic's local broadcast admission failed.
pub type BroadcastError {
  /// Fetching the group's topics failed before broadcasting began.
  GroupLookupFailed(GroupError)
  /// Earlier topics were admitted to the router, not necessarily received by clients.
  /// The rejected topic and remaining topics were not admitted. `remaining_topics`
  /// preserves the original traversal order and excludes `rejected_topic`.
  BroadcastRejected(
    /// Number of topics admitted before the rejection.
    admitted_topics: Int,
    /// Topic whose broadcast was rejected.
    rejected_topic: String,
    /// Topics not yet attempted after `rejected_topic`.
    remaining_topics: List(String),
    /// Admission error returned by `beryl.broadcast`.
    reason: overload.AdmissionError,
  )
}

/// Opaque message type handled by the supervised `Groups` actor.
pub opaque type Message {
  Create(name: String, reply: Subject(Result(Nil, GroupError)))
  Delete(name: String, reply: Subject(Result(Nil, GroupError)))
  Add(
    group_name: String,
    topic: String,
    reply: Subject(Result(Nil, GroupError)),
  )
  Remove(
    group_name: String,
    topic: String,
    reply: Subject(Result(Nil, GroupError)),
  )
  GetTopics(group_name: String, reply: Subject(Result(Set(String), GroupError)))
  ListGroups(reply: Subject(List(String)))
}

/// Internal state
type State {
  State(groups: Dict(String, Set(String)))
}

/// Returns the default `Groups` configuration with a `5000` ms call timeout.
pub fn default_config() -> Config {
  Config(call_timeout_ms: 5000)
}

/// Set the timeout for synchronous group operations, in milliseconds.
///
/// This applies to `create`, `delete`, `add`, `remove`, `topics`, and
/// `list_groups`. These functions return `GroupCallFailed` if no reply arrives
/// in time. The caller retains no monitor and receives no late reply.
/// A timed-out mutation may still be applied.
///
/// The supported range is 1..4_294_967_295 ms. Other values are retained in
/// the configuration. Operations return `GroupCallFailed(CallInvalidTimeout(value))`
/// before constructing or sending a request.
pub fn with_call_timeout(config: Config, timeout_milliseconds: Int) -> Config {
  // Exhaustive destructuring makes new fields a compile-time obligation;
  // record update warns when Config has only one field.
  let Config(call_timeout_ms: _) = config
  Config(call_timeout_ms: timeout_milliseconds)
}

/// Build the supervised groups actor with the default configuration.
///
/// Add the returned child specification to your application's supervisor.
/// The returned handle is name-backed, so it reaches the replacement actor
/// after a supervised restart. Group definitions are in-memory state and are
/// reset by a restart.
///
/// ## Examples
///
/// ```gleam
/// import beryl/group
/// import gleam/otp/static_supervisor
///
/// let #(groups, groups_spec) = group.supervised()
/// let assert Ok(_supervisor) =
///   static_supervisor.new(static_supervisor.OneForOne)
///   |> static_supervisor.add(groups_spec)
///   |> static_supervisor.start()
/// ```
pub fn supervised() -> #(
  Groups,
  supervision.ChildSpecification(Subject(Message)),
) {
  supervised_with_config(default_config())
}

/// Builds a `Groups` handle and OTP worker child specification using `config`.
///
/// The handle resolves the actor by a freshly generated process name, so it
/// remains valid across supervisor restarts on the same node.
pub fn supervised_with_config(
  config: Config,
) -> #(Groups, supervision.ChildSpecification(Subject(Message))) {
  let name = process.new_name("beryl_groups")
  #(
    Groups(
      origin: process.self(),
      subject: process.named_subject(name),
      call_timeout_ms: config.call_timeout_ms,
    ),
    supervision.worker(fn() { start_named(name) }),
  )
}

/// Starts an unsupervised `Groups` actor with `default_config()` for tests and
/// internal callers.
@internal
pub fn start() -> Result(Groups, actor.StartError) {
  let name = process.new_name("beryl_groups")
  start_named(name)
  |> result.map(fn(_started) {
    Groups(
      origin: process.self(),
      subject: process.named_subject(name),
      call_timeout_ms: default_config().call_timeout_ms,
    )
  })
}

fn start_named(
  name: process.Name(Message),
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  build_groups()
  |> actor.named(name)
  |> actor.start
}

/// Returns the named `Subject(Message)` backing `groups`.
@internal
pub fn subject(groups: Groups) -> Subject(Message) {
  groups.subject
}

fn build_groups() -> actor.Builder(State, Message, Subject(Message)) {
  actor.new(State(groups: dict.new()))
  |> actor.on_message(handle_message)
}

@external(erlang, "beryl_ffi", "actor_call")
fn call(
  subject: Subject(Message),
  timeout_ms: Int,
  request: fn(Subject(reply)) -> Message,
) -> Result(reply, error.CallError)

fn call_operation(
  groups: Groups,
  request: fn(Subject(Result(reply, GroupError))) -> Message,
) -> Result(reply, GroupError) {
  use <- bool.guard(
    when: !pubsub_native.is_local_pid(groups.origin),
    return: internal.result_error(GroupCallFailed(error.CallUnavailable)),
  )
  call(groups.subject, groups.call_timeout_ms, request)
  |> result.map_error(GroupCallFailed)
  |> result.flatten
}

/// Create a named group.
///
/// Returns `GroupCallFailed` if the actor is unavailable or does not reply within the
/// configured call timeout (5 seconds by default).
pub fn create(groups: Groups, name: String) -> Result(Nil, GroupError) {
  call_operation(groups, fn(reply) { Create(name, reply) })
}

/// Delete a group.
///
/// Returns `GroupCallFailed` if the actor is unavailable or does not reply within the
/// configured call timeout (5 seconds by default).
pub fn delete(groups: Groups, name: String) -> Result(Nil, GroupError) {
  call_operation(groups, fn(reply) { Delete(name, reply) })
}

/// Add a topic to a group.
///
/// Returns `GroupCallFailed` if the actor is unavailable or does not reply within the
/// configured call timeout (5 seconds by default).
pub fn add(
  groups: Groups,
  group_name: String,
  topic: String,
) -> Result(Nil, GroupError) {
  call_operation(groups, fn(reply) { Add(group_name, topic, reply) })
}

/// Remove a topic from a group.
///
/// Returns `GroupCallFailed` if the actor is unavailable or does not reply within the
/// configured call timeout (5 seconds by default).
pub fn remove(
  groups: Groups,
  group_name: String,
  topic: String,
) -> Result(Nil, GroupError) {
  call_operation(groups, fn(reply) { Remove(group_name, topic, reply) })
}

/// Return all topics in a group.
///
/// Returns `GroupCallFailed` if the actor is unavailable or does not reply within the
/// configured call timeout (5 seconds by default).
pub fn topics(
  groups: Groups,
  group_name: String,
) -> Result(Set(String), GroupError) {
  call_operation(groups, fn(reply) { GetTopics(group_name, reply) })
}

/// Return all group names.
///
/// Returns `GroupCallFailed` if the actor is unavailable or does not reply within the
/// configured call timeout (5 seconds by default).
pub fn list_groups(groups: Groups) -> Result(List(String), GroupError) {
  use <- bool.guard(
    when: !pubsub_native.is_local_pid(groups.origin),
    return: internal.result_error(GroupCallFailed(error.CallUnavailable)),
  )
  call(groups.subject, groups.call_timeout_ms, fn(reply) { ListGroups(reply) })
  |> result.map_error(GroupCallFailed)
}

/// Broadcast a message to all topics in a group.
///
/// This function sends the message to each topic through `beryl.broadcast`.
/// The groups actor performs the topic lookup. The caller performs the
/// fan-out. A missing group returns `GroupLookupFailed`. On admission failure,
/// `BroadcastRejected` reports the number of earlier topics admitted, the rejected
/// topic, and the not-yet-attempted topics from the original traversal. Those
/// earlier admissions remain valid; fan-out is not transactional. To retry only
/// the remainder, call `beryl.broadcast` for `[rejected_topic, ..remaining_topics]`
/// with the same event and payload. Do not look up the group again: its membership
/// may have changed, and retrying the full group can duplicate earlier admissions.
///
/// Success means router admission, not receipt by clients. An empty group succeeds.
///
/// Actor-call failures are returned inside `GroupLookupFailed`.
///
/// ## Examples
///
/// ```gleam
/// import beryl/group
/// import gleam/json
///
/// let assert Ok(Nil) = group.create(groups, "alerts")
/// let assert Ok(Nil) = group.add(groups, "alerts", "room:ops")
/// let assert Ok(Nil) =
///   group.broadcast(
///     groups,
///     sockets,
///     "alerts",
///     "notice",
///     json.object([#("severity", json.string("high"))]),
///   )
/// ```
pub fn broadcast(
  groups: Groups,
  channels: beryl.Sockets,
  group_name: String,
  event: String,
  payload: json.Json,
) -> Result(Nil, BroadcastError) {
  use topics <- result.try(
    topics(groups, group_name) |> result.map_error(GroupLookupFailed),
  )
  broadcast_to_topics(set.to_list(topics), channels, event, payload, 0)
}

// ── Actor loop ──────────────────────────────────────────────────────────────

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    Create(name, reply) -> {
      case dict.has_key(state.groups, name) {
        True -> {
          process.send(reply, Error(GroupAlreadyExists(name)))
          actor.continue(state)
        }
        False -> {
          let new_groups = dict.insert(state.groups, name, set.new())
          process.send(reply, Ok(Nil))
          actor.continue(State(groups: new_groups))
        }
      }
    }

    Delete(name, reply) -> {
      case dict.has_key(state.groups, name) {
        False -> {
          process.send(reply, Error(GroupNotFound(name)))
          actor.continue(state)
        }
        True -> {
          let new_groups = dict.delete(state.groups, name)
          process.send(reply, Ok(Nil))
          actor.continue(State(groups: new_groups))
        }
      }
    }

    Add(group_name, topic, reply) -> {
      case dict.get(state.groups, group_name) {
        Error(Nil) -> {
          process.send(reply, Error(GroupNotFound(group_name)))
          actor.continue(state)
        }
        Ok(topics) -> {
          let new_topics = set.insert(topics, topic)
          let new_groups = dict.insert(state.groups, group_name, new_topics)
          process.send(reply, Ok(Nil))
          actor.continue(State(groups: new_groups))
        }
      }
    }

    Remove(group_name, topic, reply) -> {
      case dict.get(state.groups, group_name) {
        Error(Nil) -> {
          process.send(reply, Error(GroupNotFound(group_name)))
          actor.continue(state)
        }
        Ok(topics) -> {
          let new_topics = set.delete(topics, topic)
          let new_groups = dict.insert(state.groups, group_name, new_topics)
          process.send(reply, Ok(Nil))
          actor.continue(State(groups: new_groups))
        }
      }
    }

    GetTopics(group_name, reply) -> {
      case dict.get(state.groups, group_name) {
        Error(Nil) -> {
          process.send(reply, Error(GroupNotFound(group_name)))
          actor.continue(state)
        }
        Ok(topics) -> {
          process.send(reply, Ok(topics))
          actor.continue(state)
        }
      }
    }

    ListGroups(reply) -> {
      let names = dict.keys(state.groups)
      process.send(reply, names)
      actor.continue(state)
    }
  }
}

fn broadcast_to_topics(
  topics: List(String),
  channels: beryl.Sockets,
  event: String,
  payload: json.Json,
  admitted: Int,
) -> Result(Nil, BroadcastError) {
  case topics {
    [] -> Ok(Nil)
    [topic, ..remaining] ->
      case beryl.broadcast(channels, topic, event, payload) {
        Ok(Nil) ->
          broadcast_to_topics(remaining, channels, event, payload, admitted + 1)
        Error(reason) ->
          Error(BroadcastRejected(admitted, topic, remaining, reason))
      }
  }
}
