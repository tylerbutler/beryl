# Live-poll checkpoints

## Overview

Five channel checkpoints progress from a single read-only poll channel to
shared voting, live viewer presence, timers with multiple channels, and a
five-child `RestForOne` supervision tree with explicit runtime limits.

## Interface

- `poll.gleam:Choice`, `Status`, `Poll`, `VoteError`, `CloseResult`, `Command`,
  `CommandError`, `new`, `room_name`, `command`, `decode_command`, `vote`,
  `close`, `to_json`, and `error_to_json` expose the poll model.
- `store.gleam:Store`, `Membership`, `Message`, `CloseResult`, `start`,
  `supervised`, `join`, `expiry_token`, `leave`, `get`, `vote`, `close`, and
  `expire` expose the actor-backed room store.
- `timer.gleam:Timer`, `TimerRef`, `Message`, `start`, `supervised`, `after`,
  and `cancel` expose scheduled actions.
- `channel_handler.gleam:PollInfo` and `handlers` supply the full composed
  poll and guide channel handlers.
- `raw.gleam:Message`, `Model`, `init`, and `update` supply the raw-dispatch
  reference implementation used by the Elm and Lustre guide.
- `server.gleam:HealthEndpoint`, `UiMode`, `http_handler`, `listen`, and
  `announce` configure the Ewe HTTP and WebSocket server.
- `step_01.gleam:main` through `step_05.gleam:main` start checkpoints on
  ports 8101–8105:
  1. `step_01` (8101): self-contained read-only `poll:*` channel
  2. `step_02` (8102): shared `store.Store`, voting, and `broadcast_from`
  3. `step_03` (8103): live viewers with `beryl/presence` (`presence_track` and `on_presence`)
  4. `step_04` (8104): timers, manual close, and a second `guide` channel
  5. `step_05` (8105): runtime limits, `/healthz`, and five-child `RestForOne` supervision

## Invariants

- `poll.gleam:vote` increments only open polls; `close` is idempotent.
- `store.gleam:leave` removes poll and membership state after the last member.
- `store.gleam:join` returns the same `expiry_token` for members of an existing
  poll. A replacement poll gets a new `expiry_token`; `expire` ignores old timers.
- All handlers use `poll.gleam:room_name` to reject empty or multi-segment room
  names.
- `channel_handler.gleam:PollInfo` and `GuideInfo` keep private-info messages
  distinct between handlers.

## Side effects

- `store.gleam:start` and `store.gleam:supervised` run an actor; `join`, `get`,
  `vote`, `close`, and `expire` use synchronous calls with 1,000 ms timeouts.
- `timer.gleam:after` schedules actions. Handlers notify senders, track
  presence, and broadcast poll updates.
- `server.gleam:listen` starts Ewe, prints the URL, and sleeps indefinitely.
  `step_05.gleam:main` supervises presence, store, timer, beryl, and Ewe under
  `RestForOne` with `/healthz` and runtime limits enabled.

## Verification

From the repository root: `cd examples/live_poll && gleam test`.
For an interactive checkpoint, run `gleam run -m live_poll/step_01` from that
package; substitute `step_02` through `step_05` as needed.
