# LiveDebugger browser channel

This loopback-only example ports the browser-channel routing from
[LiveDebugger](https://github.com/software-mansion/live-debugger). Two fixture
pages use the official Phoenix JavaScript client with beryl's Phoenix codec.
Each page joins one `client:<socketID>` topic. Its root ID is different from
its socket ID, so a root-targeted push cannot use the wire topic directly.

| Direction | Internal PubSub route | Receiver |
|---|---|---|
| Browser `window-initialized` | `client:receive` and `client:<socketID>:receive` | Fixture debugger |
| Operator `highlight` | `client:<rootID>` | Only the relay for that root |
| Global fixture probe | `client:*` (literal topic) | Both relays |

The app validates the fixture's `socketID` and `rootSocketIDs` query parameters
and owns the internal routes. The fixture debugger and each join's relay
subscribe using `beryl/pubsub`. `beryl/channel` does not expose the channel
worker's PubSub selector: the relay monitors the worker and calls
`channel.notify` with its join-specific sender. The worker's `on_info` returns
`channel.push`, which sends the event on the joined wire topic.

## Run the fixture

From the repository root:

```sh
pnpm -C examples install --frozen-lockfile
cd examples/live_debugger_browser
gleam run
```

Open `http://127.0.0.1:8110/` and open both browser links in separate tabs.
`/debugger/receipts` shows the events that the debugger processed. Send one
highlight to root A:

```sh
curl -i -X POST -H 'Content-Type: application/json' \
  http://127.0.0.1:8110/operator/highlight/root-a
```

The probe appears in both tabs; the highlight payload appears only in
browser A. The probe follows the highlight from the same publisher, so the
browser test can check the non-target after both tabs have received it.
Run `pnpm -C examples/live_debugger_browser test` from the repository root
with the manual server stopped. Playwright starts its own fixture server.

The root ID is only routing data, not a credential. The example does not
implement production authorization, LiveView instrumentation, element
highlighting, or the browser extension. It limits WebSocket connections and
frames, but the internal PubSub mailboxes are not production queues. If the
PubSub registry loses its state, restart the fixture.

## Upstream attribution

LiveDebugger is Copyright 2025 Software Mansion, licensed under
[Apache License 2.0](./LICENSE). This example reimplements the routing in
Gleam and replaces LiveView and DOM discovery with two fixed fixtures. The
upstream references are pinned to `fc8f01b2268d044a679a66b5a827d14695e08fec`:

- [Browser socket setup](https://github.com/software-mansion/live-debugger/blob/fc8f01b2268d044a679a66b5a827d14695e08fec/assets/client/services/debug_socket.js) and [window notification](https://github.com/software-mansion/live-debugger/blob/fc8f01b2268d044a679a66b5a827d14695e08fec/assets/client/services/window_identifier.js)
- [Socket parameters](https://github.com/software-mansion/live-debugger/blob/fc8f01b2268d044a679a66b5a827d14695e08fec/lib/live_debugger/client/socket.ex) and [channel bridge](https://github.com/software-mansion/live-debugger/blob/fc8f01b2268d044a679a66b5a827d14695e08fec/lib/live_debugger/client/channel.ex)
- [Operator publisher](https://github.com/software-mansion/live-debugger/blob/fc8f01b2268d044a679a66b5a827d14695e08fec/lib/live_debugger/app/debugger/components_tree/web/components_tree_live.ex#L158-L169) and [PubSub adapter](https://github.com/software-mansion/live-debugger/blob/fc8f01b2268d044a679a66b5a827d14695e08fec/lib/live_debugger/client.ex#L63-L78)
