# Live-poll source

## Overview

This source tree groups the tutorial checkpoints and their shared poll runtime.

## Subdirectories and boundaries

- [Poll modules](./live_poll/README.md): model, actor store, timer, channel
  and raw handlers, server helpers, and five runnable checkpoints.

## Interface

`live_poll/step_01.gleam:main` through `step_05.gleam:main` start the checkpoints.
`live_poll/server.gleam:http_handler` and `live_poll/server.gleam:listen` host
each checkpoint with Ewe.

## Invariants

`live_poll/poll.gleam:vote` requires an open poll; `close` is idempotent.
All handlers require non-empty, single-segment poll room names.

## Side effects

`live_poll/server.gleam:listen` starts Ewe and blocks; `step_05.gleam:main`
supervises Ewe alongside presence, store, timer, and beryl. Store and timer
modules send actor messages and schedule work.

## Verification

From the repository root: `cd examples/live_poll && gleam test`.
This source tree has explicit checkpoint modules rather than a default
`live_poll.gleam` executable; use `gleam run -m live_poll/step_01` to run a checkpoint.
