---
title: Host the channel protocol yourself
description: Run the channel protocol on Erlang or JavaScript with host-owned I/O.
---

`beryl_protocol` provides pure channel lifecycle transitions for both Erlang
and JavaScript. The host supplies decoded inputs and timestamps, then executes
the returned actions in order; the protocol core itself never reads a clock,
writes to a socket, authenticates a user, or runs application callbacks.

The `beryl` BEAM package builds on these exact transitions and layers OTP
actors, supervision, queue budgets, PubSub, and presence on top. Use
`beryl_protocol` directly when you write your own host runtime. For a complete
reference implementation, see the
[Durable Object example](https://github.com/tylerbutler/beryl/tree/main/examples/portable_channels),
which runs one Cloudflare Durable Object per match with a counter, a persistent
roster, and full compatibility with the official Phoenix JavaScript client.

## Execute actions in order

Keep one protocol state per connection: process an input, save the next state,
execute its returned actions in order, and feed application decisions and host
cleanup completions back through the core without letting a later input
overtake unfinished cleanup.

Finish cleaning up any closed topic instance before authorizing a replacement
join, and send successful join replies ahead of initial pushes. Handle
subscription admission, callback failure, send failure, and persistence failure
explicitly rather than continuing through a partially executed action list
after an error.

While the portable pending-operation limit caps the core's internal ledger,
your host is still responsible for capping inbound frames, application queues,
and retained bytes. On the BEAM, beryl enforces count and byte admission
budgets; see [Handle overload](/guides/overload/).

## Framing

Because the protocol core operates on normalized messages rather than raw
bytes, your host owns framing. On the BEAM, beryl uses its pluggable codec API
(including Phoenix text and binary frames); the JavaScript Durable Object
example uses Roost for Phoenix framing.

## Configure limits

Adjust individual limits with focused builders while preserving the remaining
defaults:

```gleam
import beryl_protocol as protocol

let assert Ok(config) =
  protocol.config()
  |> protocol.with_heartbeat_timeout(timeout_milliseconds: 15_000)
```

`with_max_topic_bytes`, `with_max_event_bytes`, `with_max_channels`, and
`with_max_pending` follow the same builder pattern, preserving earlier
overrides and the topicless-event setting. Use `with_limits` to configure all
five together; both forms return `Error(InvalidConfig(limit, value))` with a
typed `ConfigLimit` when a value is unsupported.

## Reply capabilities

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

## Deadlines and restoration

Your host schedules the next required deadline and passes the current time when
running expiry transitions. Application messages never extend the heartbeat
deadline, so delayed or duplicate timers must always check current protocol
state before acting.

When hibernating or persisting state, store the core's versioned export
alongside a host save timestamp so you can restore connection identity, channel
generations, and operation counters before admitting new work. Account for
elapsed hibernation time and rebase deadlines onto the new runtime clock
instead of comparing monotonic timestamps across runtime instances.

Never serialize callbacks, credentials, process handles, or queue reservations.
Invalidate any in-flight application work the host cannot recover, require
affected channels to rejoin and reauthorize with a fresh snapshot, and force a
reconnect if saved attachments are invalid.

## Application authority and command retries

A channel leave or transport disconnect does not automatically mean a user left
an application roster; your application owns that rule.

Phoenix references correlate protocol replies, whereas durable mutations need a
stable application command ID stored alongside a deduplication record in the
same transaction so retries after a lost reply or reconnect stay safe. The
protocol core cannot provide exactly-once application execution or replace
authorization and sequence checks. See the Durable Object example for a
working pattern covering hibernation, command retries, and rejoin recovery.
