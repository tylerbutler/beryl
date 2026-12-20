# beryl_wisp

Use `beryl_wisp` to mount beryl channels inside a Wisp application on Ewe
or Mist. The adapter supports HTTP/1.1 WebSockets on the Erlang target.
For HTTP/2 extended `CONNECT`, use [beryl_ewe](../beryl_ewe/) directly.

## Try the experimental adapter

`beryl_wisp` is a workspace package with no release tag. Use Gleam 1.19.2
or later. Point both beryl dependencies at the same checkout. Pin Wisp and
your host to the same commit of
[gleam-wisp/wisp#144](https://github.com/gleam-wisp/wisp/pull/144):

```toml
[dependencies]
beryl = { path = "../beryl/packages/beryl" }
beryl_wisp = { path = "../beryl/packages/beryl_wisp" }
wisp = { git = "https://github.com/renatillas/wisp.git", ref = "b9cfea0e3c76594cf1c57df1606c061889eaee07" }
wisp_ewe = { git = "https://github.com/renatillas/wisp.git", ref = "b9cfea0e3c76594cf1c57df1606c061889eaee07", path = "wisp_ewe" }
ewe = ">= 9.0.0 and < 10.0.0"
```

Pass your Wisp router as the fallback. Apply any middleware that must run
on the handshake, such as session checks, around the combined handler.

```gleam
import beryl
import beryl/transport/server
import beryl_wisp
import ewe
import wisp
import wisp_ewe

pub fn start(
  sockets: beryl.Sockets,
  router: fn(wisp.Request) -> wisp.Response,
  secret_key_base: String,
) -> Nil {
  let assert Ok(_) =
    beryl_wisp.handler(sockets, server.default_config("/socket/websocket"), router)
    |> wisp_ewe.handler(secret_key_base)
    |> ewe.new
    |> ewe.listening(on: 8000)
    |> ewe.start
  Nil
}
```

For Mist, replace `ewe` with `mist` 6.x and `wisp_ewe` with `wisp_mist`
in both the dependency name and Git `path`. Pass the same combined handler
to `wisp_mist.handler(secret_key_base)`, then use `mist.new`, `mist.port`,
and `mist.start`.

## Admission and limits

- Both beryl and Wisp must accept the origin. To allow a second origin, use
  `server.with_allowed_origins` on the transport config and
  `wisp.set_websocket_origins` with `websocket.SameOriginAnd` on the request.
  Include the original origin in the beryl list if you need it. beryl checks
  its list even when the request has no `Origin` header.
- Wisp does not expose the TCP peer. Per-IP limits return HTTP 403 unless
  `server.with_client_ip_extractor` supplies a trusted address. The extractor
  receives `Error(Nil)` for the peer. Do not trust client-supplied headers.
  The total connection limit works without an address.
- beryl runs `on_connect` before Wisp checks the origin. Return the upgrade
  response to the host without replacing its body. The `custom` transport
  telemetry label reports Wisp's response, not the final network handshake.
- beryl checks frame size after the host assembles the message. Ewe enforces
  its own size limits. Mist does not limit message size before delivery.
- Mist 6.0.3 sends HTTP 101 before it starts the WebSocket worker. Run the
  handler in the HTTP request process. The adapter waits for Mist to hand
  off the socket before it runs app initialization, so the worker's 500 ms
  startup timeout does not apply to app code. If beryl cannot admit the
  socket, the client can receive a close frame after a successful handshake.

`wisp/simulate` runs the connection in the calling process. Run simulations
in a separate process because an outbound budget overflow stops that process.
Run `just test beryl_wisp` from the workspace root to exercise both hosts.
