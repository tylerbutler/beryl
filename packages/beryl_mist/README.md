# beryl_mist

[Mist](https://hex.pm/packages/mist) WebSocket transport for
[beryl](https://github.com/tylerbutler/beryl/tree/main/packages/beryl).

> [!IMPORTANT]
> beryl is not yet 1.0. Minor releases can change the API or remove features,
> and beryl is not ready for production. Try it and send feedback.

## Overview

The transport serves WebSocket upgrades and regular HTTP from one Mist
listener. It runs an optional `on_connect` authentication hook before the
upgrade and validates the `Origin` header: same-authority by default, an
allow-list, or allow-all. It enforces beryl's frame-size, frame-rate, and
connection limits at the edge. The shared policy comes from
`beryl/transport/server`, so this package adds only the Mist integration.

- `handler(sockets, config, http_fallback)` serves WebSocket upgrades and
  passes every other request to `http_fallback`.
- `upgrade(request, sockets, config, next)` upgrades a WebSocket request or
  calls `next`. Use it with `use <-` inside your own router.

Both take a `beryl/transport/server.TransportConfig`.

## Installation

beryl packages install as Git dependencies from GitHub; they are not on Hex.
Follow the [installation guide](https://beryl.tylerbutler.com/installation/), with
`path = "packages/beryl_mist"` in place of `beryl_ewe` and your `mist`
dependency in place of `ewe`. Use the same ref for beryl and beryl_mist.

## Usage

```gleam
import beryl
import beryl/channel
import beryl/transport/server
import beryl/wire
import beryl_mist
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/otp/static_supervisor
import mist

fn lobby() -> channel.Handler {
  channel.handler("lobby", fn(_context: channel.JoinContext(Nil)) {
    channel.accept(Nil)
  })
}

pub fn main() -> Nil {
  let assert Ok(#(sockets, specification)) =
    channel.supervised(beryl.config(wire.phoenix_codec()), handlers: [lobby()])
  let assert Ok(_supervisor) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()

  // The Phoenix JS client connects to "/socket" plus "/websocket".
  let assert Ok(_) =
    beryl_mist.handler(
      sockets,
      server.default_config("/socket/websocket"),
      not_found,
    )
    |> mist.new
    |> mist.port(8000)
    |> mist.start

  process.sleep_forever()
}

fn not_found(
  _request: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  response.new(404)
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}
```

If your application uses Ewe, use
[`beryl_ewe`](https://github.com/tylerbutler/beryl/tree/main/packages/beryl_ewe)
with the same transport configuration.

## Documentation

- [WebSocket transport guide](https://beryl.tylerbutler.com/guides/websocket/#mist)
- [API reference](https://beryl.tylerbutler.com/reference/api/beryl_mist/)
- [Source contract](./src/README.md): Mist callbacks, lifecycle, and invariants
  for contributors

## License

MIT
