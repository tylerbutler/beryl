---
title: Build a live poll
description: Build a live poll step by step with beryl channel handlers, presence, OTP actors, and supervision.
---

Learn beryl by building one complete application: a live poll where browsers
join named rooms, vote on a question, watch live viewer counts update as tabs
open and close, receive a server-pushed tip on a second channel, and stay
protected by rate limits and OTP supervision.

This tutorial uses `beryl/channel` from the start because channel handlers are
the recommended API for most applications. If you already know Elm or Lustre
and want to see how beryl's lower-level raw dispatch (`beryl.supervised`) maps
onto `Model`, `Msg`, `init`, `update`, and `Effect`, read
[Coming from Elm and Lustre](/guides/coming-from-elm-and-lustre/). If you are
migrating from Phoenix Channels, read
[Coming from Phoenix](/guides/coming-from-phoenix/).

To run the finished poll before reading the code, follow
[Run the live poll](/quick-start/). Every code excerpt in this tutorial comes
directly from the runnable
[`examples/live_poll/`](https://github.com/tylerbutler/beryl/tree/main/examples/live_poll)
project. beryl is pre-1.0, so expect the API to evolve.

## How the app fits together

Each browser opens a single WebSocket connection to Ewe, which upgrades
`/socket/websocket` into beryl. Inside beryl, a socket actor owns the
connection, while each joined topic runs in its own isolated worker process
backed by your application's shared OTP actors:

```mermaid
flowchart LR
  Browser["Browser (Phoenix JS)"] <-->|WebSocket| Ewe["beryl_ewe"]
  Ewe <--> Socket["beryl socket actor"]
  Socket --> PollWorker["poll:* worker"]
  Socket --> GuideWorker["guide worker"]
  PollWorker --> Store["store.Store actor"]
  PollWorker --> Presence["beryl/presence actor"]
  PollWorker --> Timer["timer.Timer actor"]
  GuideWorker --> Timer
```

## Chapters and runnable checkpoints

Every chapter corresponds to one runnable checkpoint module in
`examples/live_poll`, and each step adds visible behavior in the browser. Run
each command from the repository root and stop the previous server with Ctrl-C
before starting the next one:

| Chapter | Checkpoint command | URL | What it adds |
| --- | --- | --- | --- |
| [1. Join a poll channel](/tutorial/join-a-poll-channel/) | `cd examples/live_poll && gleam run -m live_poll/step_01` | `http://localhost:8101` | Read-only `poll:*` channel, room validation, `beryl_ewe.upgrade`, and Phoenix JS join |
| [2. Vote and broadcast across tabs](/tutorial/vote-and-broadcast/) | `cd examples/live_poll && gleam run -m live_poll/step_02` | `http://localhost:8102` | Shared `store.Store` actor, typed command decoding, `reply_ok` + `broadcast_from`, and room cleanup |
| [3. Track live viewers with presence](/tutorial/track-live-viewers-with-presence/) | `cd examples/live_poll && gleam run -m live_poll/step_03` | `http://localhost:8103` | Live **Viewers online** badge with `beryl/presence`, `presence_track`, and `on_presence` |
| [4. Timers and multiple channels](/tutorial/timers-and-multiple-channels/) | `cd examples/live_poll && gleam run -m live_poll/step_04` | `http://localhost:8104` | 60-second automatic close, manual close, typed `on_info`, and a second `guide` channel |
| [5. Limits and supervision](/tutorial/limits-and-supervision/) | `cd examples/live_poll && gleam run -m live_poll/step_05` | `http://localhost:8105` | Heartbeat, connection caps, rate limits, `/healthz`, and a 5-child `RestForOne` supervision tree |

The browser page loads Phoenix JavaScript 1.7.20 from unpkg, so the first page
load requires internet access while the Gleam server runs locally.

## Files in `examples/live_poll`

The five `step_01.gleam` through `step_05.gleam` entry points pair with shared
domain and transport modules in
[`examples/live_poll/src/live_poll/`](https://github.com/tylerbutler/beryl/tree/main/examples/live_poll/src/live_poll):

- [`poll.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/poll.gleam):
  pure poll state, room-name validation, command decoding, and JSON encoders.
- [`store.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/store.gleam):
  OTP actor that serializes poll state per room, monitors member workers, and
  exposes both `store.start()` and `store.supervised()`.
- [`timer.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/timer.gleam):
  small OTP actor that runs delayed callbacks outside channel workers, with
  `timer.start()` and `timer.supervised()`.
- [`channel_handler.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/channel_handler.gleam):
  complete `poll:*` and `guide` channel handlers used in steps 4 and 5.
- [`server.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/server.gleam):
  `beryl_ewe.upgrade` wiring, `/healthz` handler, and the browser HTML/JS client.
- [`raw.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/raw.gleam):
  raw-dispatch reference implementation covered in
  [Coming from Elm and Lustre](/guides/coming-from-elm-and-lustre/).
- [`test/live_poll_test.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/test/live_poll_test.gleam)
  and
  [`test/tutorial_demos_test.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/test/tutorial_demos_test.gleam):
  unit and integration tests for domain logic, presence, timers, and supervision.

## Terms used in this tutorial

- **Socket**: one WebSocket connection managed by a beryl socket actor.
- **Topic**: a colon-delimited subscription name inside a connection, such as
  `poll:demo` or `guide`. One socket can join several topics simultaneously.
- **Room**: one named poll instance. In `poll:demo`, the room is `demo`, and
  every tab joining `poll:demo` shares one set of totals and one presence roster.
- **Channel handler**: a `channel.Handler` matched against a topic pattern at
  join time. Once accepted, beryl runs that topic in its own worker with
  private state and a private server-side `info` type.
- **Action**: a `channel.Action` value returned in an ordered list from a
  channel callback, such as `reply_ok`, `push`, or `broadcast_from`.
- **Presence**: a CRDT-backed actor (`beryl/presence`) that tracks active
  sessions per topic and cleans them up automatically when channels close or
  crash.

Start with [Chapter 1: Join a poll channel](/tutorial/join-a-poll-channel/).
