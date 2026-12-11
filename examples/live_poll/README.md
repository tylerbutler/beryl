# Live-poll tutorial

## Overview

Five runnable checkpoints build a room-scoped live poll with `beryl/channel`
and `beryl/presence`, progressing from a single read-only channel to voting,
live viewer presence, timers, multiple channels, and a five-child
`RestForOne` supervision tree with explicit runtime limits. `raw.gleam`
retains the raw-dispatch poll reference used by the Elm and Lustre guide.

## Subdirectories and boundaries

- [Source](./src/README.md): poll model, shared actors, handlers, and checkpoints.

## Interface

`gleam.toml:name` identifies the Erlang package `live_poll`.
`src/live_poll/step_01.gleam:main` through `step_05.gleam:main` start the
checkpoints on ports 8101–8105. `server.gleam:http_handler` and
`server.gleam:listen` host HTTP and WebSocket upgrades with Ewe.

## Invariants

- `src/live_poll/poll.gleam:vote` requires an open poll; `close` is idempotent.
- `src/live_poll/store.gleam:leave` removes state when the last member leaves;
  process monitors also clean up rooms when a worker crashes.
- `src/live_poll/store.gleam:expire` closes only the timer's poll `expiry_token`.
- The store assigns each new poll an integer `generation`. Accepted votes and
  the first close advance its `revision` in store order. Both handlers send
  this metadata in replies and broadcasts; the client ignores old or duplicate
  snapshots.
- All handlers reject empty or multi-segment room names before store
  registration or timer scheduling.

## Side effects

`src/live_poll/step_01.gleam:main` through `step_04.gleam:main` start
supervision and call `server.gleam:listen`, which starts Ewe and blocks
indefinitely. `step_05.gleam:main` supervises presence, store, timer, beryl,
and Ewe together under `RestForOne`.

## Verification

From the repository root: `cd examples/live_poll && gleam test`.
For an interactive checkpoint, run `gleam run -m live_poll/step_01` from
`examples/live_poll`, substituting `step_02` through `step_05` for later
checkpoints.

From `examples/live_poll`, run browser tests with
`node ../node_modules/@playwright/test/cli.js test`. Set `LIVE_POLL_STEP=4`
to test checkpoint 4 on port 8104; the default tests checkpoint 5 on port
8105 (including `/healthz`). `just examples-test` runs both steps, including
in the Examples CI job.

`channel_handler.gleam` uses `channel.presence_track` and `channel.on_presence`
to track and push live viewer counts, and registers `poll.decode_command` with
`channel.on_decoded_message` for typed `GetState`, `Vote`, and `Close`
commands. Its required error callback discards unsupported input with or
without a reply reference. The application-owned `ServerEvent` type and total
`encode_event` function supply event names and JSON to `push`, `broadcast`,
and `broadcast_from`; reply encoders return JSON.
