<table><tr>
<td><img src="website/src/assets/beryl.webp" alt="beryl logo" width="128"></td>
<td><h1>beryl</h1>Type-safe real-time channels and presence for Gleam, compatible with Phoenix clients.</td>
</tr></table>

> [!IMPORTANT]
> beryl is not yet 1.0. Minor releases can change the API or remove features,
> and beryl is not ready for production. Try it and send feedback.

beryl runs real-time channels for Gleam applications on the BEAM. Clients join
topics over WebSockets. Your handlers keep typed state for each joined topic
and reply, push, or broadcast. beryl manages the socket processes, presence,
PubSub across nodes, and abuse controls.

## Features

- **Phoenix client compatibility:** The built-in Phoenix codec speaks the
  Phoenix Channels wire protocol, so the official JavaScript client connects
  without an adapter.
- **Channels:** Register typed handlers by topic pattern. Each joined topic has
  private state and its own typed server-message type.
- **Raw dispatch:** Route every socket input in one typed `update` function
  when you need full control of routing and effect order.
- **Presence:** Track who is online across Erlang nodes with an add-wins
  observed-remove set CRDT.
- **PubSub:** Broadcast across Erlang nodes with `pg`, without a separate
  message broker.
- **Groups:** Broadcast to named groups of topics.
- **Typed server messages:** Send a typed message to one socket or one joined
  channel through its `Sender`. Raw dispatch receives it as `socket.Info`;
  channels receive it in `on_info`. See
  [Send typed updates to one socket](https://beryl.tylerbutler.com/guides/backend-integration/#send-typed-updates-to-one-socket).
- **Connect hook:** Authenticate each socket once with `on_connect`, similar to
  Phoenix `UserSocket.connect/3`. The hook can reject the connection before
  any join, and `ConnectSeed` passes request data to your code.
- **Abuse controls:** Frame, message, join, channel, and per-topic rate limits,
  connection limits, origin checks, and frame-size limits.
- **WebSocket transports:** Serve sockets with Ewe or Mist, and plug in another
  wire codec if you need one.
- **Portable protocol:** `beryl_protocol` runs the channel lifecycle on Erlang
  or JavaScript hosts, such as a Cloudflare Durable Object.

## Install

beryl packages install as Git dependencies from GitHub; they are not on Hex.
The [installation guide](https://beryl.tylerbutler.com/installation/) shows the `gleam.toml`
entries for the latest release, the Gleam and Erlang/OTP versions beryl needs,
and how to pin a commit.

`beryl` includes the recommended `beryl/channel` API and raw dispatch. The
examples serve HTTP and WebSockets with [Ewe](https://hex.pm/packages/ewe)
and `beryl_ewe`. If your application uses Mist, use
[`beryl_mist` instead](https://beryl.tylerbutler.com/guides/websocket/#mist).

`beryl`, `beryl_ewe`, and `beryl_mist` run only on the Erlang (BEAM) target.
`beryl_protocol` also runs on JavaScript; see
[Host the channel protocol yourself](https://beryl.tylerbutler.com/guides/portable-host/).

## Quick start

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
    channel.supervised(beryl.config(wire.phoenix_codec()), handlers: [room()])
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

`beryl_ewe.handler` serves WebSockets and HTTP on one Ewe listener. It sends
WebSocket requests on `/socket/websocket` to beryl. Other requests go to the
HTTP fallback, which returns 404 here.

To run a full example with a Phoenix JavaScript client, follow
[Run the live poll](https://beryl.tylerbutler.com/quick-start/).
Then use the [live-poll tutorial](https://beryl.tylerbutler.com/tutorial/)
to learn how it works.

## Examples

| Example | What it demonstrates |
|---------|----------------------|
| [`examples/showcase`](examples/showcase/) | Cursor, chat, and document handlers in one `beryl/channel` app, with per-pattern rate limits |
| [`examples/cursors`](examples/cursors/) | Raw dispatch, topic wildcards, session presence, `BroadcastFrom`, rate limiting |
| [`examples/chatrooms`](examples/chatrooms/) | Channel handlers, auth, join rejection, replies, broadcasts, groups, validation, typing indicators |
| [`examples/collab_docs`](examples/collab_docs/) | Channel handlers, client-side CRDT document blocks, tenant/document topic validation, conflict resolution |
| [`examples/lustre_presence`](examples/lustre_presence/) | Cookie sessions checked in `on_connect`, join authorization from connect metadata, a Lustre client |
| [`examples/portable_channels`](examples/portable_channels/) | `beryl_protocol` in a Cloudflare Durable Object, with the Phoenix JavaScript client |

The `examples/` directory also holds the [live-poll tutorial app](examples/live_poll/),
a load-test server, and shared helpers. The
[example contracts](./examples/README.md) describe each directory, and the
[Examples page](https://beryl.tylerbutler.com/examples/) compares the apps.

## Documentation

- **Guides and tutorial**: <https://beryl.tylerbutler.com>
- **Generated API reference**: <https://beryl.tylerbutler.com/reference/api/>
- **Release notes**: <https://github.com/tylerbutler/beryl/releases>

## Ecosystem

beryl is a server runtime for real-time applications. It has a pluggable wire
codec. Shared conformance fixtures keep its Phoenix codec compatible with Roost
and Aquamarine.

```mermaid
flowchart TD
    fixtures["phoenix_channel_fixtures\ncanonical wire test data"]
    roost["roost\nPhoenix channel wire protocol"]
    protocol["beryl_protocol\nportable channel lifecycle"]
    beryl["beryl\nserver runtime"]
    aquamarine["aquamarine\nclient runtime"]
    gluegun["gluegun\nclient WebSocket transport"]
    transport["beryl_ewe or beryl_mist\nserver WebSocket transport"]

    fixtures -. "test fixtures" .-> roost
    fixtures -. "test fixtures" .-> beryl
    fixtures -. "test fixtures" .-> aquamarine

    roost --> aquamarine
    protocol --> beryl
    transport --> beryl
    gluegun --> aquamarine

    aquamarine <-- "Phoenix channel wire" --> beryl
```

| Package | Responsibility |
|---------|----------------|
| [`phoenix_channel_fixtures`](https://github.com/tylerbutler/phoenix_channel_fixtures) | Shared test fixtures for Phoenix channel wire compatibility |
| [`roost`](https://github.com/tylerbutler/roost) | Phoenix channel frame constants, encode/decode helpers, and reply helpers |
| `beryl_protocol` | Portable channel lifecycle transitions; beryl runs on them, and the Durable Object example pairs them with Roost |
| `beryl` | Server-side runtime with a pluggable codec; its Phoenix codec is fixture-tested |
| `beryl_ewe`, `beryl_mist` | Ewe and Mist WebSocket transports for beryl |
| [`aquamarine`](https://github.com/tylerbutler/aquamarine) | Client-side channel runtime that uses Roost for Phoenix compatibility |
| [`gluegun`](https://hex.pm/packages/gluegun) | WebSocket client transport for Aquamarine |

## Security

beryl uses **Erlang distribution** for PubSub and presence replication. You
must trust **every node in the cluster**. Application and channel authorization
protect against untrusted WebSocket clients. They do **not** protect against a
hostile Erlang distribution peer. Such a peer can inject internal beryl
traffic and presence state.

Read **[SECURITY.md](SECURITY.md)** before you run beryl in production. It
explains:

- The Erlang distribution **trust boundary** and what a compromised peer can
  do.
- The client controls beryl provides and the settings for each.
- Why beryl trusts internal PubSub and presence messages but validates and
  rate-limits client WebSocket messages.
- Which functions create atoms. Call them at startup with fixed values, never
  with values from users or requests.

### Required: an edge proxy frame-size limit

beryl applies `with_max_inbound_frame_bytes` only after the transport has
assembled a frame and performed any decompression. It limits message
processing cost, **not transport memory**.

The locked transports have different buffering limits. Ewe 9.0.0 / websocks
4.0.1 enforce [dependency limits](https://hexdocs.pm/websocks/4.0.1/websocks.html#default_limits)
of 16 MiB per frame and 64 MiB per reassembled message, independent of beryl's
setting. Mist 6.0.3 / gramps 6.0.1 have no pre-buffer size cap: a large declared
payload sent slowly or accumulated continuation fragments can exhaust node
memory before beryl's callback runs. Connection-count limits and post-assembly
rate limits do not prevent those allocations. Neither transport provides a
total-memory guarantee.

In production, you **must** configure an edge proxy or load balancer to reject
oversized WebSocket frames and aggregate messages **before the BEAM node
buffers them**, at or below `with_max_inbound_frame_bytes`. Also limit the
HTTP upgrade request size. An HTTP body-size limit or a proxy product name
alone does not establish WebSocket protection. If you negotiate compression,
verify limits on decompressed messages too. See
[Limit frame size at an edge proxy](https://beryl.tylerbutler.com/guides/production-hardening/#limit-frame-size-at-an-edge-proxy).

The [frame-buffering follow-up](docs/security/frame-buffering-followup.md)
records the Mist gap. Pre-buffer limits and upstream adoption remain tracked
in [#198](https://github.com/tylerbutler/beryl/issues/198) and
[#242](https://github.com/tylerbutler/beryl/issues/242); compression limitations
remain tracked in [#243](https://github.com/tylerbutler/beryl/issues/243).

For rate limits, connection limits, and origin checks against client abuse,
see the
[production hardening guide](https://beryl.tylerbutler.com/guides/production-hardening/).

### Compression requires explicit opt-in

Mist and Ewe decline `permessage-deflate` by default without rejecting the
handshake. Use `server.with_compression` on the transport config to opt in.
With Mist 6.0.3 / gramps 6.0.1, this accepts unbounded inflation before beryl's
size check. Ewe 9.0.0 / websocks 4.0.1 use limited inflation under their
separate dependency limits. Neither gives a beryl transport-memory guarantee.
When compression is enabled, verify that your proxy also limits decompressed
messages, not only wire bytes.

Disabling compression does not establish a beryl bound for uncompressed
streamed or fragmented messages. See the
[compression policy and risks](https://beryl.tylerbutler.com/guides/websocket/#websocket-compression).

## Contributing

[DEV.md](DEV.md) covers setup, commands, testing, and releases. Install Node.js
and pnpm as described in its [prerequisites](DEV.md#prerequisites), then install
the pinned tools with [mise](https://mise.jdx.dev/) and download dependencies:

```sh
mise install
just deps
```

Follow the [daily workflow](DEV.md#daily-workflow) for checks before committing.
The directory contracts below describe their additional checks and side effects.

### Repository layout

| Directory | Contract |
|---|---|
| [Packages](./packages/README.md) | Portable protocol, BEAM runtime, and Ewe/Mist adapters, with each package's interfaces, invariants, and side effects |
| [Examples](./examples/README.md) | Runnable servers, browser clients, tutorial checkpoints, and a Durable Object host |
| [Website](./website/README.md) | Astro/Starlight site, interactive demos, and documentation generators |
| [Scripts](./scripts/README.md) | Dependency preparation, portable dependency checks, and Erlang FFI analysis |
| [Load testing](./load/README.md) | k6 workloads, client lifecycle, and result reporting |
| [Benchmarks](./benchmarks/README.md) | Opt-in codec fixtures and measurements |
| [Design documentation](./docs/README.md) | Design notes and the Marp rendering hook |

### Commits and releases

Use [Conventional Commits](https://www.conventionalcommits.org/) for PR titles.
[trellis](https://trellis.tylerbutler.com) selects versions from changelog
fragments; see [When a fragment is required](DEV.md#when-a-fragment-is-required).
The [release process](DEV.md#release-process) creates package tags and GitHub
releases through a release PR. Hex.pm publishing is disabled.

For automation settings, see the [workflow definitions](.github/workflows/).
The release workflow uses `RELEASE_APP_ID` and `RELEASE_APP_PRIVATE_KEY` for
its GitHub App. CI and release jobs use `HEXPM_API_KEY` only to read dependencies.

## License

MIT. See [LICENSE](LICENSE).
