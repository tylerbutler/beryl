# Livebook widget channel

This loopback-only example runs one Livebook `js_view` channel through Ewe.
The pinned Livebook JavaScript client joins with a fixture session token.
Its `connect` request goes to a fixture widget actor, which sends the channel
a typed message on a later turn. The channel pushes `init:<ref>:<id>` with
the suggested filename. Select **Download** to request a file and
**Leave channel** to leave that join.

From the repository root:

```sh
pnpm -C examples install
pnpm -C examples/livebook_widget build
cd examples/livebook_widget
gleam run
```

Open `http://127.0.0.1:8011`. The Gleam tests cover pending init, actor death,
and leave followed by a fresh join. The Playwright test checks the actual
WebSocket frame and the bytes saved by Chromium. Run `gleam test` and
`pnpm test` in this directory after installing Playwright's Chromium.

If the fixture actor stops, the server stays up. The channel reports
failed initialization or sends an example-specific `unavailable` event
that disables downloads. Restart the example to get a new fixture actor.

## What beryl can send

`channel.notify` and `channel.on_info` handle the actor response without an
adapter. `channel.push` can carry the init payload as JSON, but the default
Phoenix push encoder omits the join reference and always sends text.

The example's codec keeps the join reference from the inbound join and
passes it through a private JSON envelope. The same envelope carries
annotated download bytes to the codec, which calls `wire.binary_push`.
The browser receives a Phoenix V2 kind-0 binary push with the actual join
reference and no message reference. Livebook first reads a 32-bit big-endian
annotation length, then JSON `[["download_content"],{}]`, then the file
bytes. The private envelope is never sent over the WebSocket.

The public codec can return a binary frame, but the channel push API does
not pass either the join reference or raw bytes directly to its encoder.
This example shows the adapter needed for scoped pushes without changing
the library. It does not implement notebook execution, LiveView, iframe
integration, or production authentication.

## Upstream code

- `client/upstream/hooks/js_view/channel.js` and `client/upstream/lib/codec.js`
  are unchanged from [Livebook at `cdc0890`](https://github.com/livebook-dev/livebook/tree/cdc0890a230203c6c0762335e9474b6d63eb7b3d/assets/js).
  They are distributed under [Apache-2.0](./priv/static/Livebook.LICENSE.txt).
- The bundle uses [Phoenix JS 1.8.17](https://github.com/phoenixframework/phoenix/tree/v1.8.17),
  with its [MIT notice](./priv/static/Phoenix.LICENSE.txt).
- The fixture follows the wire behavior of
  [Kino.Download at `4e34078`](https://github.com/livebook-dev/kino/blob/4e3407885f20634abf80f7179aa271b37e6e3f99/lib/kino/download.ex#L57-L67).
  It does not include Kino source.
