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

Synchronous calls wait up to 5 seconds by default; pass a custom timeout via
`group.supervised_with_config`:

```gleam
let config =
  group.default_config()
  |> group.with_call_timeout(10_000)
let #(groups, groups_specification) = group.supervised_with_config(config)
let assert Ok(_root) =
  static_supervisor.new(static_supervisor.OneForOne)
  |> static_supervisor.add(groups_specification)
  |> static_supervisor.start()
```

## Create and delete groups

```gleam
// Create a group
let assert Ok(Nil) = group.create(groups, "team:engineering")

// Creating a duplicate returns the conflicting name
case group.create(groups, "team:engineering") {
  Ok(Nil) -> Nil
  Error(group.GroupAlreadyExists(name)) -> Nil
  Error(group.GroupNotFound(_)) -> Nil  // cannot occur for create
  Error(group.GroupCallFailed(reason)) -> handle_call_failure(reason)
}

// Delete a group and all of its topic memberships
let assert Ok(Nil) = group.delete(groups, "team:engineering")

case group.delete(groups, "team:gone") {
  Ok(Nil) -> Nil
  Error(group.GroupNotFound(name)) -> Nil
  Error(group.GroupAlreadyExists(_)) -> Nil  // cannot occur for delete
  Error(group.GroupCallFailed(reason)) -> handle_call_failure(reason)
}
```

## Add and remove topics

Groups store plain topic strings in a set without checking whether any socket
is subscribed, so adding the same topic twice is idempotent and both `add` and
`remove` return `Error(GroupNotFound)` if the group does not exist:

```gleam
let assert Ok(Nil) = group.add(groups, "team:engineering", "room:frontend")
let assert Ok(Nil) = group.add(groups, "team:engineering", "room:backend")
let assert Ok(Nil) = group.add(groups, "team:engineering", "room:infra")

// Remove one topic
let assert Ok(Nil) = group.remove(groups, "team:engineering", "room:infra")
```

## Read groups

```gleam
// List all topics in a group
case group.topics(groups, "team:engineering") {
  Ok(topic_set) -> set.to_list(topic_set)  // ["room:frontend", "room:backend"]
  Error(group.GroupNotFound(_)) -> []
  Error(group.GroupAlreadyExists(_)) -> []  // cannot occur for topics
  Error(group.GroupCallFailed(reason)) -> handle_lookup_failure(reason)
}

// List all group names
let assert Ok(names) = group.list_groups(groups)  // ["team:engineering", "team:design"]
```

## Send an event to every topic in a group

`group.broadcast` synchronously looks up the group's topics in the groups
actor, then calls `beryl.broadcast` for each topic from the calling process
without waiting for client delivery:

```gleam
let assert Ok(Nil) = group.broadcast(
  groups,
  sockets,
  "team:engineering",
  "deploy_started",
  json.object([#("env", json.string("production"))]),
)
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

## Group errors

| Error | When |
|-------|------|
| `GroupAlreadyExists(name)` | `create` called for a name already in use |
| `GroupNotFound(name)` | `delete`, `add`, `remove`, or `topics` called for an unknown group name |
| `GroupCallFailed(reason)` | The actor is unavailable, exits during a call, or exceeds its call timeout |

`beryl/error.CallError` distinguishes `CallUnavailable`, `CallDown(reason)`
(retaining the exit reason), and `CallTimedOut`. Keep in mind that a timed-out
mutation may still complete in the actor.

## Restarts and node limits

Because the `Groups` handle uses a stable local registered name, it reaches the
replacement actor after a supervised restart, though in-memory group
definitions and memberships clear on restart.

Keep each `Groups` handle on the node where its child specification runs:
group state is not replicated across nodes, and calls from another BEAM node
fail with `GroupCallFailed` (wrapped in `GroupLookupFailed` by `broadcast`).
See [Supervise beryl](/guides/supervision/) for supervision setup.
