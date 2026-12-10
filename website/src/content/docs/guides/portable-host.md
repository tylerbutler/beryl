---
title: Host the channel protocol yourself
description: Run the channel protocol on Erlang or JavaScript with host-owned I/O.
---

`beryl_protocol` provides pure channel lifecycle transitions for both Erlang
and JavaScript. The host supplies decoded inputs and timestamps, then executes
the returned actions in order; the protocol core itself never reads a clock,
writes to a socket, authenticates a user, or runs application callbacks.

The `beryl` BEAM package builds on these transitions and layers OTP actors,
supervision, queue budgets, PubSub, and presence on top. Use `beryl_protocol`
when you write your own host runtime on Erlang or JavaScript (it ships as a
workspace package at `packages/beryl_protocol` rather than a separate Hex
release; see [Installation](/installation/)). For a full reference host, see
the [Durable Object example](https://github.com/tylerbutler/beryl/tree/main/examples/portable_channels),
which runs one Cloudflare Durable Object per match with a counter, a
persistent roster, and compatibility with the official Phoenix JavaScript
client.

## Drive the state machine

Keep one `protocol.State` per connection. Start each connection with a unique,
host-issued `epoch` string (1 to 256 UTF-8 bytes, never reused on reconnect)
and the current host timestamp in milliseconds. For each decoded frame,
application decision, or timer tick, call `protocol.step`, store the new
state, and execute the returned `List(protocol.Action)` in order:

```gleam
import beryl_protocol as protocol
import gleam/json
import gleam/list
import gleam/result

pub fn open_connection(
  epoch: String,
  now_milliseconds: Int,
) -> Result(protocol.State, protocol.Error) {
  use config <- result.try(
    protocol.config()
    |> protocol.with_heartbeat_timeout(timeout_milliseconds: 15_000),
  )
  protocol.new(config, epoch, now_milliseconds)
}

pub fn handle_frame(
  state: protocol.State,
  decoded: protocol.Decoded,
  now_milliseconds: Int,
) -> Result(#(protocol.State, List(protocol.Action)), protocol.Error) {
  protocol.step(state, protocol.Receive(decoded), now_milliseconds)
}

pub fn accept_and_admit(
  state: protocol.State,
  operation: protocol.Operation(protocol.JoinKind),
  now_milliseconds: Int,
) -> Result(#(protocol.State, List(protocol.Action)), protocol.Error) {
  use #(next, actions) <- result.try(
    protocol.step(
      state,
      protocol.AcceptJoin(
        operation,
        json.object([]),
        protocol.InvalidateImmediately,
      ),
      now_milliseconds,
    ),
  )
  list.try_fold(actions, #(next, []), fn(acc, action) {
    let #(current, emitted) = acc
    case action {
      protocol.AdmitJoin(_channel, admission, _topic) -> {
        use #(admitted, more) <- result.map(
          protocol.step(
            current,
            protocol.AdmissionFinished(admission, True),
            now_milliseconds,
          ),
        )
        #(admitted, list.append(emitted, more))
      }
      protocol.DeliverJoin(..)
      | protocol.Joined(..)
      | protocol.DeliverMessage(..)
      | protocol.CloseChannel(..)
      | protocol.Send(..)
      | protocol.CloseConnection(..)
      | protocol.Deadline(..) -> Ok(#(current, list.append(emitted, [action])))
    }
  })
}
```

Feed admission and cleanup barrier completions (`AdmissionFinished`,
`DrainFinished`, `CleanupFinished`) back into `protocol.step` before allowing
later external input to overtake unfinished cleanup. Finish cleaning up a
closed topic instance before authorizing a replacement join, and send
successful join replies ahead of initial pushes. Handle subscription
admission, callback failure, send failure, and persistence failure at the
point of error rather than continuing through a partially executed action
list.

While `max_pending` caps the core's internal operation ledger, your host still
caps inbound frame sizes, application queues, and retained bytes. On the BEAM,
beryl enforces count and byte admission budgets; see
[Handle overload](/guides/overload/).

## Framing

Because the protocol core operates on `protocol.Decoded` and
`protocol.Outbound` values rather than raw bytes, your host owns framing. On
the BEAM, beryl uses its pluggable codec API (including Phoenix text and
binary frames); the JavaScript Durable Object example uses Roost for Phoenix
framing.

## Configure limits and handle errors

`protocol.config()` starts with these defaults:

| Limit | Builder | Default | Valid range |
| --- | --- | --- | --- |
| Topic size | `with_max_topic_bytes` | `256` bytes | `0..9_007_199_254_740_991` |
| Event size | `with_max_event_bytes` | `64` bytes | `0..9_007_199_254_740_991` |
| Channels | `with_max_channels` | `1000` | `1..9_007_199_254_740_991` |
| Pending ops | `with_max_pending` | `1024` | `1..9_007_199_254_740_991` |
| Heartbeat | `with_heartbeat_timeout` | `60_000` ms | `1..9_007_199_254_740_990` |
| Topicless events | `with_topicless_events` | `False` | `Bool` |

The upper bound matches JavaScript's safe integer limit (`2^53 - 1`) so limits
and clocks behave the same on Erlang and JavaScript. Use individual builders
to adjust one setting while preserving earlier overrides, or `with_limits` to
set all five numeric limits together. All numeric builders return
`Result(Config, Error)` with `InvalidConfig(limit, value)` on out-of-range
inputs, while `with_topicless_events(config, enabled)` returns `Config` with
no `Result` wrapper.

Rejected transitions commit no state or actions and return a typed
`protocol.Error` (format any variant for logs with `protocol.describe_error`):

- `InvalidConfig(limit, value)`: a numeric limit is outside its valid range.
- `InvalidIdentity`: the connection `epoch` is empty or exceeds 256 UTF-8 bytes.
- `InvalidClock`: a timestamp falls outside the safe range or moves backward
  relative to the last heartbeat or checkpoint.
- `CounterExhausted`: allocating another channel or operation would overflow
  the safe-integer counter.
- `InvalidSnapshot`, `UnsupportedVersion(version)`, `SnapshotTooLarge`:
  snapshot export or restore failed validation, used an unknown format
  version, or exceeded the 1 MiB snapshot ceiling (`1_048_576` bytes).

## Reply capabilities and close modes

Join and reply handles identify one specific operation within one channel
generation and connection rather than relying on client-supplied wire
references. Reply handles are single-use capabilities whose capacity is
released when you complete, discard, or clean up the topic.

`Operation(kind)` separates four capability kinds at compile time:

- Return the `JoinKind` handle from `DeliverJoin` in `AcceptJoin`,
  `RejectJoin`, or `CallbackFinished`.
- Return the `AdmissionKind` handle from `AdmitJoin` in `AdmissionFinished`.
- Return the optional `ReplyKind` handle from `DeliverMessage` in `Reply` or
  `Discard`.
- Return the `CleanupKind` handle from `CloseChannel` in `DrainFinished` and
  `CleanupFinished`.

The compiler rejects mismatched handle kinds, and a stale handle of the right
kind is a safe no-op. On the BEAM, applications interact with these handles as
the opaque `JoinReference` and `ReplyReference` types, preventing stale
completions from consuming newer requests even if a client reuses wire refs.

`AcceptJoin` also chooses a `CloseMode` for that channel:

- **`InvalidateImmediately`:** drops pending replies and blocks pushes as soon
  as channel close starts. Use this in synchronous or raw-callback hosts such
  as the Durable Object example (and report unanswered joins with
  `CallbackFinished`).
- **`DrainBeforeCleanup`:** allows committed worker replies and pushes to
  finish while the channel drains. When draining ends, report
  `DrainFinished(operation, reason)` to lock in the final close reason and
  drop remaining replies, then report `CleanupFinished(operation)` once host
  cleanup is complete. BEAM beryl uses this mode for its per-socket workers.

## Deadlines and restoration

Every `protocol.step` result ends with a `Deadline(Option(Int))` action (also
readable via `protocol.next_deadline(state)`). Schedule a host timer for that
instant and pass `protocol.CheckDeadline` with the current timestamp when it
fires. Application messages never extend the heartbeat deadline, so delayed or
duplicate timers always let `step` check current state before acting.

When hibernating or persisting state, export the core's versioned JSON with
`protocol.export(state, now_milliseconds)` (capped at 1 MiB) and store it
alongside a trusted host wall-clock save timestamp. On wake-up, compute the
non-negative `elapsed_milliseconds` from that wall-clock timestamp and call
`protocol.restore(snapshot, elapsed_milliseconds, now_milliseconds)`:

```gleam
pub fn checkpoint(
  state: protocol.State,
  now_milliseconds: Int,
) -> Result(String, protocol.Error) {
  protocol.export(state, now_milliseconds)
}

pub fn wake_up(
  snapshot: String,
  elapsed_milliseconds: Int,
  now_milliseconds: Int,
) -> Result(#(protocol.State, List(protocol.Action)), protocol.Error) {
  protocol.restore(snapshot, elapsed_milliseconds, now_milliseconds)
}

pub fn on_alarm(
  state: protocol.State,
  now_milliseconds: Int,
) -> Result(#(protocol.State, List(protocol.Action)), protocol.Error) {
  protocol.step(state, protocol.CheckDeadline, now_milliseconds)
}
```

`restore` keeps clean `Established` channels with their original generations
and counters, while rebasing the heartbeat deadline onto `now_milliseconds`
(never compare monotonic timestamps across runtime instances). For any channel
that had in-flight authorization, admission, pending replies, or cleanup when
exported, `restore` drops that channel and emits
`Send(TerminalMessage(join_reference, topic, Fault("work_lost")))` so the
client rejoins and reauthorizes with fresh state.

Never serialize callbacks, credentials, process handles, or queue reservations
into attachments. If a saved attachment fails validation or the wall clock
moves backward, close the socket and force a reconnect rather than resuming.

## Application authority and command retries

A channel leave or transport disconnect does not mean a user left an
application roster; your application owns that rule.

Phoenix references correlate protocol replies, whereas durable mutations need
a stable application command ID stored alongside a deduplication record in the
same transaction so retries after a lost reply or reconnect stay safe. The
protocol core cannot provide exactly-once application execution or replace
authorization and sequence checks.

## Next steps

- [`beryl_protocol` API reference](/reference/api/beryl_protocol/): full list of types, queries, inputs, and actions
- [Durable Object example](https://github.com/tylerbutler/beryl/tree/main/examples/portable_channels): complete JavaScript host covering Roost framing, hibernation, command retries, and rejoin recovery
- [Handle overload](/guides/overload/): see how BEAM beryl enforces count and byte budgets around the protocol core
- [Installation](/installation/): check workspace and package setup options
