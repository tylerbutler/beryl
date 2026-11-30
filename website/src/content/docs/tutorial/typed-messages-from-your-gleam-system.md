---
title: Typed messages from your Gleam system
description: Send typed server-side events from actors and timers into the socket update loop.
---

This chapter makes the poll close. A poll now closes by itself 60 seconds
after the first tab joins, and **Close poll now** lets a voter close it early.
The timer needs something the earlier chapters did not have: an event that
starts on the server, not in a browser.

Client frames are not the only source of socket work. A database worker can
finish. A timer can expire. An actor in your app can publish an event. beryl
calls these server-side events. It routes them through a
`socket.Sender(Message)`. The socket's update function receives them as
`socket.Info(Message)`.

This looks like a typed OTP send. But a beryl sender can do less than a
`process.Subject`. This chapter shows the difference.

## Start with an OTP actor

A Gleam OTP actor is a process with a mailbox. It receives typed messages
through a `process.Subject`. The example's store keeps its subject inside an
opaque type, so callers cannot use the subject directly:

```gleam file="examples/live_poll/src/live_poll/store.gleam#store-type,message,stored-poll"
```

The `Subject(Message)` is the address of the actor's mailbox.

- `Join` and `Leave` track which socket processes are members of a room.
  `Join` replies with the poll's generation, which
  [the timer section](#the-timer-stays-outside-the-runtime) explains.
- `OwnerDown` removes a member whose process exits without calling `Leave`.
- `Get`, `Vote`, `Close`, and `Expire` carry a `reply` subject. The caller
  waits for an answer on that subject.

The actor's handler receives its current state and one `Message`. It returns
`actor.Next`:

```gleam file="examples/live_poll/src/live_poll/store.gleam#vote"
```

A subject can carry any message type the actor accepts. It knows nothing about
beryl sockets or when they close.

## A socket sender has one destination

When a socket connects, beryl calls your raw `init` with a
`socket.ConnectInfo(Message)`. Its `self` field is a `socket.Sender(Message)`:

```gleam file="examples/live_poll/src/live_poll/raw.gleam#model,init"
```

You define `Message`. It is the set of server-side events your update function
can receive. The poll defines one event. It tells a socket that the timer for
one topic has expired:

```gleam file="examples/live_poll/src/live_poll/raw.gleam#message"
```

Do not confuse this `Message` with `socket.Message`. `socket.Message` is an
input variant that holds a decoded client event. Your own `Message` holds
events from your actors and workers. A chat app might define `NewChatMessage`
or `UserBanned` here.

The example stores `info.self` in the socket's `Model`. beryl makes the sender
when the socket connects. It knows which socket actor it belongs to. If that
socket has closed, the sender rejects the message. You never see the subject
inside it.

Your `Message` type appears at each step of the path:

<!-- snippet-check: skip -->
```gleam
socket.ConnectInfo(Message)
socket.Sender(Message)
socket.Input(Message)
socket.Info(ClosePoll(topic, generation))
```

To submit an event, call `socket.notify(sender, ClosePoll(topic, generation))` and handle
its result. `Ok(Nil)` confirms admission to the socket queue. When beryl
processes the event, the update function receives `Info(ClosePoll(topic, generation))`.

The update function handles it like this:

```gleam file="examples/live_poll/src/live_poll/raw.gleam#info-branch"
```

`ClosePoll` keeps its type from `socket.notify` to the `Info` match. It never
becomes `Dynamic`.

A sender can do less than a `process.Subject`:

- It accepts only values of your `Message` type.
- It sends only to the socket that made it.
- beryl wraps each value as `socket.Info(Message)`.
- It reports rejection if the socket has disconnected or cannot admit work.
- It has no request/reply protocol and no mailbox selection.

Use a `Subject` when you define an actor's protocol. Use a `socket.Sender`
when another process must send a typed event into one socket.

## The timer stays outside the runtime

The example has a small timer actor:

```gleam file="examples/live_poll/src/live_poll/timer.gleam#timer-type,message,after"
```

The timer actor runs the callback after the delay. The socket actor does not
wait 60 seconds. It stays free to handle other work.

Each checkpoint module passes a stage to `raw.update`. `step_01` passes
`raw.ReadOnly`, `step_02` passes `raw.Voting`, and `step_03` passes
`raw.Timed`. The `Timed` stage
turns on the timer and the `close_poll` command. In that stage, the join
branch from chapter 2 also schedules a callback:

```gleam file="examples/live_poll/src/live_poll/raw.gleam#join-timer"
```

The callback sends `ClosePoll(topic, generation)`, where `generation` is the
value `store.join` returned. Each time the store creates a room, it gives the
room's poll a new generation, an Erlang reference. Chapter 2 showed that the
store deletes a room when its last member leaves. A later join with the same
room name creates a new poll with a new generation. A timer set for the old
poll can still fire, for example when a socket leaves the room and joins it
again. Its generation no longer matches, so it cannot close the new poll.

`step_03` sets `duration_ms` to `60_000`. After 60 seconds, the timer actor
runs the callback. The callback calls `socket.notify`. beryl then calls the
socket's update function with `Info(ClosePoll(topic, generation))` if the event is admitted
and the socket stays open long enough to process it.

`socket.notify` returns `Result(Nil, overload.AdmissionError)`. Success does
not confirm callback completion. A closed socket or a full queue returns an
error. This timer logs the rejection without retrying. See
[Handle overload](/guides/overload/) for queue limits and error meanings.

## Keep shared poll state in the store actor

Client commands and timer events both go through the shared `store.Store`.
The store handles one message at a time, so a vote and a timer's close for the
same room cannot interleave. `store.expire` checks the timer's generation and
closes the poll in the same actor turn.

Each part has one job:

- The socket `Model` holds facts about one connection.
- The store actor applies poll changes one at a time for each room.
- The timer actor runs delayed work.
- The `socket.Sender` sends the result back into one socket.

`store.Store` also hides where the data lives. Socket code calls `get`, `vote`,
`close`, and `expire`. It does not know that the actor keeps a `Dict` in memory. The
actor could keep polls in [Stóráil](https://hexdocs.pm/storail/) or a database
instead. The actor still puts the updates in order. The storage decides if
the data survives a restart. A real backend also needs a plan for slow I/O and
failed writes.

Closing starts in `poll.close`, which returns a result that says what
happened:

```gleam file="examples/live_poll/src/live_poll/poll.gleam#close-result,close"
```

`ClosedNow` tells the caller to broadcast `poll_closed`. `AlreadyClosed` tells
the caller not to broadcast again. The store calls `poll.close` and reports
the outcome as its own `store.CloseResult`. That type also has `ClosedNow` and
`AlreadyClosed`, plus `RoomNotFound` for a room the store has already deleted.

Each socket that joins sets its own timer, so two tabs in the same room set
two timers with the same generation. `store.expire` returns `Ok(state)` only
for the first timer to fire. It returns `Error(Nil)` for an old generation, a
missing poll, or an already closed poll. So the poll closes 60 seconds after
the earliest join whose tab is still open. If tab B joins 30 seconds after
tab A, B sees the poll close 30 seconds later. If A closes before its timer
fires, that timer's `socket.notify` fails, and B's timer closes the poll 60
seconds after B joined.

## Reuse the same close operation

In the `Timed` stage, a client can send `close_poll`. The raw handler calls the
`store.close` function, which closes the current poll without a timer token.
Both store operations use the same close transition. The client command
returns effects in order:

```gleam file="examples/live_poll/src/live_poll/raw.gleam#timed-close"
```

The reply comes before the broadcast in the list. beryl runs effects in list
order. The wire sees them in that order too. The timer can still send a later
`Info`. But `store.expire` ignores a closed poll, so there is no second
broadcast.

This order guarantee is a beryl rule. Lustre effects and OTP sends have their
own rules. Do not assume they order work the same way.

## Include the topic in each `Info` message

An `Info(Message)` does not carry a topic. Your message must carry the routing
data it needs. The example includes the topic in `ClosePoll` because one raw
socket can join several poll topics. The generation says which poll in that
room the timer was set for.

This has one effect on crashes. When a `Message` or `Binary` callback crashes,
beryl knows the topic. It closes only that topic. When an `Info` callback
crashes, beryl has no topic. It closes the whole socket. Chapter 5 explains the
full crash behavior.

It also has a cost when you compose. If several topic families need different
server-side events, you must put them all in one `Message` type. Your update
function must route each variant. `beryl/channel` removes this shared type.
Each channel gets its own private info type.

## Keep slow work outside socket callbacks

Keep slow work in your own processes. Keep work that needs its own supervisor
there too. Send a small typed result into beryl when the socket must decide on
new state or effects. Each socket actor runs its update callbacks one at a
time. If `update` sleeps, blocks on I/O, or does long work, that socket's
messages, effects, and heartbeat checks wait. Other sockets are not affected.

`socket.Sender` gives you a typed way back into the socket. beryl does not
become the owner of your job, store, or timer. Your app still decides how to
supervise those processes.

The next chapter moves from one socket-wide `Model` and `Message` to channel
handlers. Each handler keeps its own state and info types.

## Sources and further reading

- [Gleam OTP actor module](https://gleam-otp.hexdocs.pm/gleam/otp/actor.html)
- [Gleam Erlang process module](https://gleam-erlang.hexdocs.pm/gleam/erlang/process.html)
- [`beryl/socket` source](https://github.com/tylerbutler/beryl/blob/main/packages/beryl/src/beryl/socket.gleam)
- [beryl runtime architecture](/architecture/runtime/)

## Runnable checkpoint: step 03

```sh
cd examples/live_poll && gleam run -m live_poll/step_03
```

Open `http://localhost:8103`, join `demo`, and vote. Select **Close poll now**
to close the poll at once, or wait 60 seconds. In both cases, the client
receives the closed state and voting stops. If you close the browser before
the timer fires, the timer's `socket.notify` call returns an error, and the
timer logs it.

To see that each tab has its own timer, join a new room, such as `later`, in
one tab. About 30 seconds later, join the same room in a second tab. Both tabs
show the poll close about 30 seconds after that, when the first tab's timer
fires.

Next: [Move from raw dispatch to channel handlers](/tutorial/composition-raw-dispatch-and-channels/).
