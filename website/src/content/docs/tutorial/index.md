---
title: Build a live poll
description: Build a live poll with raw dispatch, channel handlers, typed messages, and supervised processes.
---

Learn beryl by building one app: a live poll. Browsers vote on one question,
and every open tab sees the totals change as votes arrive. Start with
[chapter 1](/tutorial/the-elm-architecture-without-a-dom/).
To download the app and run its first checkpoint, follow
[Run the live poll](/quick-start/).

We begin with raw dispatch, beryl's core API, because it shows how state,
inputs, and effects fit together. For most new apps, use channel handlers. In
[chapter 4](/tutorial/composition-raw-dispatch-and-channels/), you move the same
poll to `beryl/channel` and see which routing work it takes over.

The prose and code excerpts refer to the runnable
[`examples/live_poll/`](https://github.com/tylerbutler/beryl/tree/main/examples/live_poll)
project. beryl is pre-1.0. Expect the API to change.

## Chapters

1. [The Elm architecture, without a DOM](/tutorial/the-elm-architecture-without-a-dom/)
2. [One update function, many socket events](/tutorial/one-update-function-many-socket-events/)
3. [Typed messages from your Gleam system](/tutorial/typed-messages-from-your-gleam-system/)
4. [Move from raw dispatch to channel handlers](/tutorial/composition-raw-dispatch-and-channels/)
5. [Where the analogy ends](/tutorial/where-the-analogy-ends/)
6. [Supervising beryl](/tutorial/supervising-beryl/)

You can read each chapter on its own. The checkpoints build on each other. They
start with a read-only poll and end with a supervised channel system.

## Runnable checkpoints

Run each command from the repository root:

| Chapter | Command | URL |
|---|---|---|
| 1 | `cd examples/live_poll && gleam run -m live_poll/step_01` | `http://localhost:8101` |
| 2 | `cd examples/live_poll && gleam run -m live_poll/step_02` | `http://localhost:8102` |
| 3 | `cd examples/live_poll && gleam run -m live_poll/step_03` | `http://localhost:8103` |
| 4 | `cd examples/live_poll && gleam run -m live_poll/step_04` | `http://localhost:8104` |
| 5 and 6 | `cd examples/live_poll && gleam run -m live_poll/step_05` | `http://localhost:8105` |

Chapter 6 adds no new code. It explains how the step 5 checkpoint is
supervised.

Stop a checkpoint with Ctrl-C before you start the next one. The browser client
loads Phoenix JavaScript 1.7.20 from unpkg, so the first page load needs
internet access. The Gleam server and the beryl runtime run on your machine.

## Files used by every chapter

The five `step_0N.gleam` files are short entry modules. Each one picks a
configuration and starts the shared modules in
[`src/live_poll/`](https://github.com/tylerbutler/beryl/tree/main/examples/live_poll/src/live_poll):

- [`raw.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/raw.gleam)
  has the raw `init`, `Model`, `Message`, and `update` function used by steps
  1 through 3.
- [`channel_handler.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/channel_handler.gleam)
  has the two `channel.Handler` values used by steps 4 and 5.
- [`poll.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/poll.gleam)
  defines the poll types and turns client `Dynamic` payloads into poll
  commands.
- [`store.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/store.gleam)
  keeps poll state in a Gleam OTP actor.
- [`timer.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/timer.gleam)
  runs delayed callbacks from its own actor.
- [`server.gleam`](https://github.com/tylerbutler/beryl/blob/main/examples/live_poll/src/live_poll/server.gleam)
  starts the beryl child specification and the Ewe transport, serves the
  browser client, and can serve `/healthz`.
- `test/live_poll_test.gleam` tests the poll types and the protocol decoder.

Code excerpts in each chapter are titled with the file they come from. Read
each step module together with the shared files. A step file shows which
behavior is on. It does not repeat the runtime, poll, or browser code.

## Terms used in this tutorial

Each of these terms names a different part of the system:

- A **socket** is one client connection that the beryl runtime knows about.
- A **topic** is a string that a socket subscribes to, such as `poll:demo`.
- A **room** is one named copy of the poll. In the topic `poll:demo`, the room
  is `demo`. Sockets that join the same room share one set of totals.
- **Raw dispatch** is the core API. Your app defines a **Model** and an update
  function. The update function receives a `socket.Input` and returns a
  `socket.Next` with a list of `socket.Effect` values. A `socket.Sender` lets
  other code send typed messages to one socket.
- A **channel** is one accepted topic on one socket, managed by
  `beryl/channel`. A **handler** matches a topic pattern and builds that
  channel: its private **state**, its callbacks, and its typed info messages.
- A channel callback returns a list of **actions**. Each action applies to the
  callback's own topic.
- The **runtime** is one router actor, one actor for each connected socket,
  and, with channel handlers, one worker process for each joined topic. The
  socket actor holds the model and runs effects. The router keeps the socket
  index and sends broadcasts to subscribers.
- A Gleam OTP `process.Subject` is a typed address for a process mailbox. A
  beryl `socket.Sender` is narrower. It delivers typed `Info` only to the
  socket that owns it, and it returns an error after that socket disconnects.

## Related Gleam concepts

- [Lustre](https://lustre.hexdocs.pm/index.html)
- [Lustre for Elm developers](https://lustre.hexdocs.pm/cheatsheets/elm.html)
- [Gleam OTP actors](https://gleam-otp.hexdocs.pm/gleam/otp/actor.html)
- [Gleam Erlang processes and subjects](https://gleam-erlang.hexdocs.pm/gleam/erlang/process.html)
