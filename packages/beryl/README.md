# beryl

Type-safe real-time channels and presence for Gleam, compatible with Phoenix
clients.

> [!IMPORTANT]
> beryl is not yet 1.0. Minor releases can change the API or remove features,
> and beryl is not ready for production. Try it and send feedback.

## Overview

beryl is the core real-time library. Register one channel handler for each
topic pattern with `beryl/channel`, the recommended API. Each channel keeps
private, typed state. For full control of routing, use raw dispatch: one
`init` and `update` pair for every socket. Both APIs share the
Phoenix-compatible wire protocol, topic matching, broadcasts, CRDT-backed
presence, `pg`-based PubSub, and built-in abuse controls.

beryl runs only on the **Erlang (BEAM)** target.

## Installation

beryl packages are distributed from GitHub, not Hex. Add beryl and a
WebSocket transport to `gleam.toml`:

```toml
[dependencies]
beryl = { git = "https://github.com/tylerbutler/beryl.git", ref = "v0.6", path = "packages/beryl" }
beryl_ewe = { git = "https://github.com/tylerbutler/beryl.git", ref = "v0.6", path = "packages/beryl_ewe" }
ewe = ">= 9.0.0 and < 10.0.0"
```

`v0.6` pins one minor series. Use the same ref for beryl and its transport.
The [installation guide](https://beryl.tylerbutler.com/installation/) lists
the latest tag, Mist setup, and how to pin a commit.

## Usage

```gleam
import beryl
import beryl/channel
import beryl/transport/server
import beryl/wire
import beryl_ewe
import ewe
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/otp/static_supervisor

fn room() -> channel.Handler {
  channel.handler("room:*", fn(context: channel.JoinContext(Nil)) {
    channel.accept(Nil)
    |> channel.on_message(fn(state, message: channel.Message) {
      // Relay each client event to the other sockets in the room.
      channel.next(state, [
        channel.broadcast_from(
          message.event,
          json.object([#("from", json.string(context.socket_id))]),
        ),
        channel.discard_reply(message.reply),
      ])
    })
  })
}

pub fn main() -> Nil {
  let assert Ok(#(sockets, specification)) =
    channel.child_spec(beryl.config(wire.phoenix_codec()), handlers: [room()])
  let assert Ok(_supervisor) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()

  // The Phoenix JS client connects to "/socket" plus "/websocket".
  let assert Ok(_) =
    beryl_ewe.handler(
      sockets,
      server.default_config("/socket/websocket"),
      not_found,
    )
    |> ewe.new
    |> ewe.listening(on: 8000)
    |> ewe.start

  process.sleep_forever()
}

fn not_found(
  _request: request.Request(ewe.Connection),
) -> response.Response(ewe.Body) {
  response.new(404)
  |> response.set_body(ewe.Empty)
}
```

## Documentation

- [Build a live poll](https://beryl.tylerbutler.com/tutorial/): learn beryl
  through one runnable app
- [Documentation site](https://beryl.tylerbutler.com): guides for channels,
  presence, PubSub, authentication, and production setup
- [API reference](https://beryl.tylerbutler.com/reference/api/beryl/)
- [Source contracts](./src/README.md): module interfaces, invariants, and side
  effects for contributors

## Write a custom transport

The `beryl/transport` module is the public SPI for transport authors: socket
lifecycle announcements, inbound routing, codec access, and per-connection
rate limiting. `beryl_ewe` and `beryl_mist` are working implementations. See
[Build your own transport](https://beryl.tylerbutler.com/architecture/wire-and-transport/#build-your-own-transport).

## Licence

MIT
