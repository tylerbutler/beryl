---
title: 3. Track live viewers with presence
description: Add a live viewer count to every poll room using beryl/presence, channel.presence_track, and channel.on_presence.
---

You already have live votes flowing across tabs, but voters still have no idea
whether they are alone in a room or watching alongside a dozen peers. You could
try to count viewers inside `store.Store`, yet presence tracking is a classic
distributed-state problem: once an application runs across more than one BEAM
node, local member counts diverge.

beryl ships a CRDT-backed [`beryl/presence`](/guides/presence/) actor that
solves this cleanly and integrates directly with `beryl/channel`. In this
chapter, you will wire presence into the supervisor, track every viewer on join,
and stream live **Viewers online** updates to every browser tab with zero
manual untrack code.

## Supervise the presence actor before beryl

Like `channel.supervised`, `presence.supervised` returns an opaque handle and a
child specification. Pass the handle to `beryl.with_presence_handle`, and add
the presence child specification *before* beryl in a `RestForOne` supervisor:

```gleam file="examples/live_poll/src/live_poll/step_03.gleam#presence-setup"
```

Starting `presence` before `beryl` guarantees the presence actor is already
running when the first channel joins. Using `RestForOne` means that if the
presence actor ever restarts, OTP automatically restarts beryl afterward so
clients reconnect and re-track their entries cleanly instead of holding stale
presence state.

## Track viewers and react to presence events

To keep track of who is currently watching a room, expand the channel's private
state from a bare room name into a `PollState` record holding the room name,
the set of active presence session IDs, and the last `viewer_count` pushed to
the browser:

```gleam file="examples/live_poll/src/live_poll/step_03.gleam#poll-state"
```

Next, add two pipeline calls to `poll_channel`: `channel.with_actions` with
`channel.presence_track` to register this socket when the join is accepted, and
`channel.on_presence` to receive typed presence updates for this topic:

```gleam file="examples/live_poll/src/live_poll/step_03.gleam#poll-channel"
```

Look closely at what those two hooks handle for you:

- **`channel.presence_track(context.socket_id, metadata)`** tracks this channel
  session in the presence actor immediately after the join acknowledgment.
  Because beryl ties the tracked entry to the channel's lifecycle, leaving the
  topic, closing the browser tab, or crashing the channel worker all untrack
  the viewer automatically—you do not need any presence cleanup inside
  `on_terminate`. (Our page only renders a custom `"viewers"` count, so calling
  `presence_track` avoids pushing an unused `presence_state` snapshot on every
  join; if your client uses Phoenix's JavaScript `Presence` helper, use
  `channel.with_presence` instead to track and push `presence_state` together.)
- **`channel.on_presence`** subscribes the channel worker to typed
  `presence.Event` values for `poll:<room>` (beryl requires
  `with_presence_handle` on the config whenever a handler attaches
  `on_presence`). Each event runs `apply_presence` and compares the new set
  size with `state.viewer_count`, pushing `{"count": N}` only when the count
  actually changes—which avoids flashing `0` before the socket's own join diff
  arrives.

## Handle snapshots and diffs by `session_id`

`presence.Event` has two variants: an initial `presence.Snapshot(entries)`
listing everyone already present on the topic, followed by incremental
`presence.Changed(joins:, leaves:)` diffs whenever anyone enters, updates
metadata, or departs:

```gleam file="examples/live_poll/src/live_poll/step_03.gleam#apply-presence"
```

Two details here are worth remembering for any presence-backed channel:

1. **Index by `entry.session_id`, not `entry.key`.** In real applications, one
   user (sharing a single presence `key` like `"user:42"`) often opens multiple
   browser tabs. Each tab gets its own unique `session_id`, so keying your set
   by `session_id` counts open tabs accurately and avoids dropping a user when
   only one of their tabs closes.
2. **Apply `leaves` before `joins`.** When a client updates its presence
   metadata without disconnecting, presence emits both a leave for the old
   version and a join for the new version in the same `Changed` event. Folding
   `leaves` first ensures the updated `session_id` remains in the set.

## Try checkpoint 3

Stop Step 2 with Ctrl-C, then start Step 3:

```sh
cd examples/live_poll && gleam run -m live_poll/step_03
```

Open `http://localhost:8103` in one tab and join `demo`. You should see
**Viewers online: 1** right below the vote totals. Open a second tab on `demo`:
both tabs immediately update to **Viewers online: 2**, and voting still syncs
across both tabs.

Now open a third tab, join a different room such as `team-a`, and verify it
shows **Viewers online: 1** without changing the `demo` tabs—presence rosters
are scoped per topic. Finally, close one of the two `demo` tabs: the remaining
`demo` tab drops back to **Viewers online: 1** automatically, without any
explicit untrack call in your code.

So far, every state change in our poll has been triggered by a browser frame or
a presence diff. In the next chapter, you will drive channel updates from your
own Gleam processes using timers, typed `channel.on_info` messages, and a
second channel sharing the same WebSocket connection.

Next: [4. Timers and multiple channels](/tutorial/timers-and-multiple-channels/).
