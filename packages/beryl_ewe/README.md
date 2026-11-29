# beryl_ewe

[Ewe](https://hex.pm/packages/ewe) WebSocket transport for
[beryl](https://github.com/tylerbutler/beryl/tree/main/packages/beryl).

> [!IMPORTANT]
> beryl is not yet 1.0. Minor releases can change the API or remove features,
> and beryl is not ready for production. Try it and send feedback.

## Overview

The transport serves WebSocket upgrades and regular HTTP from one Ewe
listener. It runs an optional `on_connect` authentication hook before the
upgrade and validates the `Origin` header: same-authority by default, an
allow-list, or allow-all. It enforces beryl's frame-size, frame-rate, and
connection limits at the edge. The shared policy comes from
`beryl/transport/server`, so this package adds only the Ewe integration.

- `handler(sockets, config, http_fallback)` serves WebSocket upgrades and
  passes every other request to `http_fallback`.
- `upgrade(request, sockets, config, next)` upgrades a WebSocket request or
  calls `next`. Use it with `use <-` inside your own router.

Both take a `beryl/transport/server.TransportConfig`.

## Installation

beryl packages are distributed from GitHub, not Hex:

```toml
[dependencies]
beryl = { git = "https://github.com/tylerbutler/beryl.git", ref = "v0.6", path = "packages/beryl" }
beryl_ewe = { git = "https://github.com/tylerbutler/beryl.git", ref = "v0.6", path = "packages/beryl_ewe" }
ewe = ">= 9.0.0 and < 10.0.0"
```

`v0.6` pins one minor series. Use the same ref for beryl and beryl_ewe. The
[installation guide](https://beryl.tylerbutler.com/installation/) lists the
latest tag and how to pin a commit.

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
import gleam/otp/static_supervisor

fn lobby() -> channel.Handler {
  channel.handler("lobby", fn(_context: channel.JoinContext(Nil)) {
    channel.accept(Nil)
  })
}

pub fn main() -> Nil {
  let assert Ok(#(sockets, specification)) =
    channel.child_spec(beryl.config(wire.phoenix_codec()), handlers: [lobby()])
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

If your application uses Mist, use
[`beryl_mist`](https://github.com/tylerbutler/beryl/tree/main/packages/beryl_mist)
with the same transport configuration.

## Documentation

- [WebSocket transport guide](https://beryl.tylerbutler.com/guides/websocket/)
- [API reference](https://beryl.tylerbutler.com/reference/api/beryl_ewe/)
- [Source contract](./src/README.md): Ewe callbacks, lifecycle, and invariants
  for contributors

## Licence

MIT
