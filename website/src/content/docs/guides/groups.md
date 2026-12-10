---
title: Broadcast to groups of topics
description: Name sets of topics and send one event to every topic in a set.
---

Groups are **named sets of topics on the server** that let you broadcast one
event across many rooms without tracking individual subscriptions, much like
Socket.IO rooms or SignalR groups.

:::note[Server-side only]
Only the server knows about groups; clients still join individual topics with
`phx_join` and never see group names.
:::

## Start the groups actor

Start `group.supervised()` under your application supervisor before using the
returned `Groups` handle:

```gleam
import beryl/group
import gleam/otp/static_supervisor

let #(groups, groups_specification) = group.supervised()
let assert Ok(_root) =
  static_supervisor.new(static_supervisor.OneForOne)
  |> static_supervisor.add(groups_specification)
  |> static_supervisor.start()
```

Synchronous calls wait up to 5 seconds by default; pass a custom timeout
(`1..4_294_967_295` ms) via `group.supervised_with_config`:

```gleam
let custom_config =
  group.default_config()
  |> group.with_call_timeout(10_000)
let #(custom_groups, custom_spec) = group.supervised_with_config(custom_config)
let assert Ok(_custom_root) =
  static_supervisor.new(static_supervisor.OneForOne)
  |> static_supervisor.add(custom_spec)
  |> static_supervisor.start()
```

## Create and delete groups

All group operations share the single `group.GroupError` type
(`GroupAlreadyExists`, `GroupNotFound`, and `GroupCallFailed`), so exhaustive
matches handle every variant even when a specific call cannot produce one of
them:

```gleam
import beryl/error
import beryl/group

// Create a group
let assert Ok(Nil) = group.create(groups, "team:engineering")

// Delete a group and all of its topic memberships
let assert Ok(Nil) = group.delete(groups, "team:engineering")

fn describe_group_error(failure: group.GroupError) -> String {
  case failure {
    group.GroupAlreadyExists(name) -> "group already exists: " <> name
    group.GroupNotFound(name) -> "group not found: " <> name
    group.GroupCallFailed(reason) -> error.describe_call_error(reason)
  }
}
```

## Add and remove topics

Groups store plain topic strings in a set without checking whether any socket
is subscribed. Adding the same topic twice or removing a topic that is absent
from an existing group both return `Ok(Nil)`, while calling `add` or `remove`
for a missing group returns `Error(group.GroupNotFound(name))`:

```gleam
let assert Ok(Nil) = group.create(groups, "team:engineering")
let assert Ok(Nil) = group.add(groups, "team:engineering", "room:frontend")
let assert Ok(Nil) = group.add(groups, "team:engineering", "room:backend")
let assert Ok(Nil) = group.add(groups, "team:engineering", "room:infra")

// Remove one topic (removing an absent topic from an existing group is also Ok(Nil))
let assert Ok(Nil) = group.remove(groups, "team:engineering", "room:infra")
```

## Read groups

```gleam
import gleam/set

// List all topics in a group
let team_topics = case group.topics(groups, "team:engineering") {
  Ok(topic_set) -> set.to_list(topic_set)
  Error(_reason) -> []
}

// List all group names
let assert Ok(names) = group.list_groups(groups)
```

## Send an event to every topic in a group

`group.broadcast` looks up the group's topics in the groups actor and then
calls `beryl.broadcast` for each topic from the calling process without waiting
for client delivery:

```gleam
import beryl
import beryl/group
import gleam/json

pub fn announce_deploy(
  groups: group.Groups,
  sockets: beryl.Sockets,
  environment: String,
) -> Result(Nil, group.BroadcastError) {
  group.broadcast(
    groups,
    sockets,
    "team:engineering",
    "deploy_started",
    json.object([#("env", json.string(environment))]),
  )
}
```

An empty group returns `Ok(Nil)`, while a missing group or actor failure
returns `GroupLookupFailed(GroupNotFound(name))` or
`GroupLookupFailed(GroupCallFailed(reason))`.

:::note[Fan-out can be partial]
`BroadcastRejected(admitted_topics, rejected_topic, remaining_topics, reason)`
reports how many earlier topics entered the router, which topic failed, and
which topics have not been attempted yet (keeping traversal order and excluding
`rejected_topic`). Earlier admissions remain valid, so retry only
`[rejected_topic, ..remaining_topics]` with `beryl.broadcast` instead of
retrying the whole group. See [Overload handling](/guides/overload/).
:::

### Connect groups to channels

Because `group.supervised()` runs before `channel.supervised(...)`, channel
handlers can capture the `Groups` handle to register topics as clients join,
while HTTP endpoints or background jobs hold both `groups` and `sockets` to
broadcast across the group:

```gleam
import beryl/channel
import beryl/group

pub fn room_handler(groups: group.Groups) -> channel.Handler {
  channel.handler("room:*", fn(context) {
    case group.add(groups, "team:engineering", context.topic) {
      Ok(Nil) -> channel.accept(context.topic)
      Error(reason) -> {
        // Log `describe_group_error(reason)` on the server.
        let _detail = describe_group_error(reason)
        channel.reject(
          json.object([#("reason", json.string("group_unavailable"))]),
        )
      }
    }
  })
}
```

## Group errors

| Error | When |
|-------|------|
| `GroupAlreadyExists(name)` | `create` called for a name already in use |
| `GroupNotFound(name)` | `delete`, `add`, `remove`, or `topics` called for an unknown group name |
| `GroupCallFailed(reason)` | The timeout is invalid, or the actor is unavailable, exits during a call, or misses its call deadline |

`beryl/error.CallError` has four variants: `CallUnavailable`,
`CallDown(reason)` (retaining the exit reason), `CallTimedOut`, and
`CallInvalidTimeout(timeout_milliseconds)` (when the configured timeout is
outside `1..4_294_967_295` ms). Exhaustive matches must cover all four
variants, even when your timeout is a valid constant; pass the error to
`error.describe_call_error` for logs, and keep in mind that a timed-out
mutation may still complete in the actor.

## Restarts and node limits

Because the `Groups` handle uses a stable local registered name, it reaches the
replacement actor after a supervised restart, though in-memory group
definitions and memberships clear on restart.

Keep each `Groups` handle on the node where its child specification runs:
group state is not replicated across nodes, and calls from another BEAM node
fail with `GroupCallFailed(error.CallUnavailable)` (wrapped in
`GroupLookupFailed` by `broadcast`). See
[Supervise beryl](/guides/supervision/) for supervision setup.

## Next steps

- [Supervise beryl](/guides/supervision/): wire `group.supervised()` alongside `channel.supervised()` in your supervisor tree
- [Overload handling](/guides/overload/): retry partial `BroadcastRejected` results and tune router limits
- [Handle errors](/guides/error-handling/): match beryl's typed errors across subsystems
