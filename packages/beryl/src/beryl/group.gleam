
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

pub opaque type Groups {
  Groups(origin: process.Pid, subject: Subject(Message), call_timeout_ms: Int)
}

pub opaque type Config {
  Config(call_timeout_ms: Int)
}

pub type GroupError {
  GroupAlreadyExists(name: String)
  GroupNotFound(name: String)
  GroupCallFailed(error.CallError)
}

pub type BroadcastError {
  GroupLookupFailed(GroupError)
  BroadcastRejected(
    admitted_topics: Int,
    rejected_topic: String,
    remaining_topics: List(String),
    reason: overload.AdmissionError,
  )
}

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

type State {
  State(groups: Dict(String, Set(String)))
}

pub fn default_config() -> Config {
  Config(call_timeout_ms: 5000)
}

pub fn with_call_timeout(config: Config, timeout_milliseconds: Int) -> Config {
  // Exhaustive destructuring makes new fields a compile-time obligation;
  // record update warns when Config has only one field.
  let Config(call_timeout_ms: _) = config
  Config(call_timeout_ms: timeout_milliseconds)
}

pub fn supervised() -> #(
  Groups,
  supervision.ChildSpecification(Subject(Message)),
) {
  supervised_with_config(default_config())
}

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

pub fn create(groups: Groups, name: String) -> Result(Nil, GroupError) {
  call_operation(groups, fn(reply) { Create(name, reply) })
}

pub fn delete(groups: Groups, name: String) -> Result(Nil, GroupError) {
  call_operation(groups, fn(reply) { Delete(name, reply) })
}

pub fn add(
  groups: Groups,
  group_name: String,
  topic: String,
) -> Result(Nil, GroupError) {
  call_operation(groups, fn(reply) { Add(group_name, topic, reply) })
}

pub fn remove(
  groups: Groups,
  group_name: String,
  topic: String,
) -> Result(Nil, GroupError) {
  call_operation(groups, fn(reply) { Remove(group_name, topic, reply) })
}

pub fn topics(
  groups: Groups,
  group_name: String,
) -> Result(Set(String), GroupError) {
  call_operation(groups, fn(reply) { GetTopics(group_name, reply) })
}

pub fn list_groups(groups: Groups) -> Result(List(String), GroupError) {
  use <- bool.guard(
    when: !pubsub_native.is_local_pid(groups.origin),
    return: internal.result_error(GroupCallFailed(error.CallUnavailable)),
  )
  call(groups.subject, groups.call_timeout_ms, fn(reply) { ListGroups(reply) })
  |> result.map_error(GroupCallFailed)
}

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
