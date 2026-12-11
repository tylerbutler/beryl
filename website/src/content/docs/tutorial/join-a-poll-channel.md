---
title: 1. Join a poll channel
description: Build a read-only poll channel with beryl/channel, wire it into Ewe, and connect from a Phoenix JavaScript client.
---

Every real-time feature in beryl starts by accepting a topic subscription and
exchanging typed messages over it. In this first chapter, you will write a
self-contained `poll:*` channel handler that validates room names, answers
`get_state` requests with the current poll snapshot, and connects to a browser
through `beryl_ewe` and the standard Phoenix JavaScript client.

## Define your first channel handler

A channel handler pairs a topic pattern with a join callback. When a browser
asks to join `poll:demo`, beryl matches `"poll:*"` once at join time, runs your
join callback inside a dedicated worker process for that subscription, and
routes every later message on `poll:demo` straight to that worker.

Here is the complete handler from Step 1:

```gleam file="examples/live_poll/src/live_poll/step_01.gleam#handler"
```

Walk through what happens on each frame:

1. **Validate the topic at join time.** `poll.room_name(context.topic)` checks
   that the topic has a non-empty room segment with no extra colons. If a
   client tries to join `poll:` or `poll:a:b`, `channel.reject(...)` sends an
   error reply with `{"reason": "unknown_topic"}` and never starts a channel
   session.
2. **Initialize private state with `channel.accept`.** Returning
   `channel.accept(poll.new())` acknowledges the join and stores a fresh
   `poll.Poll` as this channel worker's private state. Notice that beryl has no
   `view` function—storing or changing state never writes a frame to the wire
   until a callback returns an action.
3. **Return ordered actions from `channel.on_message`.** When the client sends
   `"get_state"`, the handler returns `channel.next(current, [...])` with
   `channel.reply_ok(message.reply, poll.to_json(current))`. Because `message.reply`
   is an `Option(socket.ReplyReference)` representing the wire request token,
   `reply_ok` correlates the JSON snapshot back to that exact push.
4. **Release unused reply references.** Any unrecognized event falls into the
   wildcard branch and calls `channel.discard_reply(message.reply)`. Pending
   reply references consume per-socket capacity until answered or discarded, so
   explicitly discarding unhandled references prevents a misbehaving client
   from filling that budget.

## Start beryl and mount the WebSocket transport

Defining a handler does not start any processes on its own. Call
`channel.supervised` with your `beryl.Config` (which takes an explicit wire
codec—here `wire.phoenix_codec()`) and your handler list. It validates the
configuration and returns a `#(beryl.Sockets, supervision.ChildSpecification)`
tuple that you add to an OTP supervisor:

```gleam file="examples/live_poll/src/live_poll/step_01.gleam#start"
```

Because `sockets` is an opaque handle backed by registered process names, you
can pass it directly into your HTTP router before traffic arrives. In
`server.gleam`, `beryl_ewe.upgrade` intercepts WebSocket upgrades on
`/socket/websocket` and lets ordinary HTTP requests fall through to serve the
HTML page:

```gleam file="examples/live_poll/src/live_poll/server.gleam#upgrade"
```

## Connect with the Phoenix JavaScript client

With `wire.phoenix_codec()` enabled, beryl speaks the Phoenix V2 wire protocol
out of the box, so the browser uses the unmodified `phoenix.js` client without
custom adapters or serializers:

```js
const socket = new Phoenix.Socket('/socket')
socket.connect()

const channel = socket.channel('poll:demo', {})
channel.join()
  .receive('ok', () => {
    channel.push('get_state', {})
      .receive('ok', state => {
        console.log(state.question, state.gleam, state.erlang)
      })
  })
  .receive('error', error => {
    console.error('Join rejected:', error)
  })
```

Notice the URL detail that trips up many first-time Phoenix clients: passing
`'/socket'` to `new Phoenix.Socket('/socket')` causes the client library to
append `/websocket` automatically, connecting to `/socket/websocket`. That is
why `server.gleam` matches `["socket", "websocket"]` on the server side.

## Try checkpoint 1

Run Step 1 from the repository root:

```sh
cd examples/live_poll && gleam run -m live_poll/step_01
```

Open `http://localhost:8101`, leave the room name as `demo`, and click **Join
poll**. The page joins `poll:demo`, fetches `get_state`, and displays the poll
question with `Gleam 0 / Erlang 0` and status `Poll open`. Voting and closing
controls are hidden in this read-only checkpoint.

To verify join rejection, replace `demo` with `bad:room` and click **Join
poll** again. The handler's `channel.reject` path fires immediately and the
status line shows `{"reason":"unknown_topic"}`.

In Step 1, each joined channel owns its own isolated `poll.Poll` value, so two
browser tabs cannot yet share votes. In the next chapter, you will move shared
poll state into an OTP actor and broadcast votes across every tab in the room.

Next: [2. Vote and broadcast across tabs](/tutorial/vote-and-broadcast/).
