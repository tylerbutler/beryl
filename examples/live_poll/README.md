# Live-poll tutorial

## Overview

Five runnable checkpoints progress from raw socket callbacks to composed
channels and explicit runtime limits.

## Subdirectories and boundaries

- [Source](./src/README.md): poll model, shared actors, handlers, and checkpoints.

## Interface

`gleam.toml:name` identifies the Erlang package `live_poll`.
`src/live_poll/step_01.gleam:main` through `step_05.gleam:main` start the
stages on ports 8101–8105. `server.gleam:run` hosts each checkpoint.

## Invariants

- `src/live_poll/poll.gleam:vote` requires an open poll; `close` is idempotent.
- `src/live_poll/raw.gleam:update` gates commands by stage and joined topic.
- `src/live_poll/store.gleam:leave` removes state when the last member leaves.
- `src/live_poll/store.gleam:expire` closes only the timer's poll generation.
- The store assigns each new poll a generation. Accepted votes and the first
  close advance its revision in store order. Both handlers send this metadata
  in replies and broadcasts; the client ignores old or duplicate snapshots.
- Both handler styles reject empty or multi-segment room names before store
  registration or timer scheduling.

## Side effects

`src/live_poll/server.gleam:run` starts supervision and Ewe and blocks
indefinitely. The store and timer actors send messages; handlers broadcast
state and closure events.

## Verification

From the repository root: `cd examples/live_poll && gleam build`.
For an interactive stage, run `gleam run -m live_poll/step_01` from that
directory, substituting `step_02` through `step_05` for later checkpoints.
The manifest declares `unitest`. From `examples/live_poll`, run browser tests
with `node ../node_modules/@playwright/test/cli.js test`. Set
`LIVE_POLL_MODE=raw` to check the raw timed checkpoint on port 8103; the
default checks composed channels on port 8104. The tests use the examples'
existing Playwright dependency. `just examples-test` runs both modes, including
in the existing Examples CI job.

`channel_handler.gleam` registers `poll.decode_command` with
`channel.on_decoded_message` for typed `GetState`, `Vote`, and `Close` commands.
Its required error callback discards unsupported input with or without a reply
reference. The application-owned `ServerEvent` type and total `encode_event`
function supply event names and JSON to `push`, `broadcast`, and
`broadcast_from`; reply encoders return JSON.
