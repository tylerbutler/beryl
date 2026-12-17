# Firmware progress stream

This loopback fixture exercises device access revocation on a Phoenix Channels
socket. The fixture user starts with access to `device:alpha` and `device:beta`.
It uses synthetic events, not real devices or firmware.

## Run the demo

Use Node.js 22 or later. From the repository root, install the JavaScript
dependencies and start the server:

```sh
pnpm -C examples install
cd examples/firmware_stream
gleam run
```

From the repository root in another terminal, run the included Phoenix client:

```sh
pnpm -C examples/firmware_stream demo
```

It joins both devices, prints progress for each, revokes alpha, and shows beta
still receiving progress over the same connection. It then tries to rejoin alpha
and prints `unauthorized`. Restart the server before running the demo again to
restore both grants.

## Drive the stream manually

Point an official `phoenix` JavaScript client at
`ws://127.0.0.1:8106/events-socket` with the socket parameter
`token: "firmware-fixture"`. The client appends `/websocket` to the endpoint.
Join both device topics on one `Socket`, listen for `firmware_update`, and
register `onClose` on each channel. Publish fixture progress and revoke access:

```sh
curl -fsS -X POST -H 'Authorization: Bearer firmware-fixture' \
  http://127.0.0.1:8106/fixture/progress/alpha/downloading
curl -fsS -X POST -H 'Authorization: Bearer firmware-fixture' \
  http://127.0.0.1:8106/fixture/revoke/alpha
curl -fsS -X POST -H 'Authorization: Bearer firmware-fixture' \
  http://127.0.0.1:8106/fixture/progress/beta/completed
```

Alpha closes; beta stays joined and receives progress. A new join for alpha
returns `{"reason":"unauthorized"}`. To inspect the app's registrations and
notification status, send an authenticated GET to `/fixture/subscriptions`.
Restart the fixture to restore both grants.

The permission store revokes access before it submits the close notification.
`admitted` means the notification entered the worker queue, not that the channel
closed. The store retries a full queue up to ten times. If the retry budget runs
out, the status is `unconfirmed`: progress routing and rejoins remain denied,
but the channel may not have closed. A frame already authorized or handed to
the transport can still arrive. The registry removes subscriptions on graceful
termination or monitored worker exit.

Run `gleam test` from this directory for the queue-admission tests and
`pnpm -C examples/firmware_stream test` from the repository root for the
WebSocket test. The WebSocket test runs the stock npm client on Node 22 or
later and starts the fixture itself.

The fixture follows NervesHub's [event stream](https://docs.nerves-hub.org/outbound/event-stream),
including its [socket authentication](https://github.com/nerves-hub/nerves_hub_web/blob/b01aaca6be15ed16f1b275544f21e6111bf48506/lib/nerves_hub_web/channels/event_stream_socket.ex#L9-L40)
and [device channel revocation](https://github.com/nerves-hub/nerves_hub_web/blob/b01aaca6be15ed16f1b275544f21e6111bf48506/lib/nerves_hub_web/channels/device_events_stream_channel.ex#L25-L70).
NervesHub's source is [Apache-2.0](https://github.com/nerves-hub/nerves_hub_web/blob/b01aaca6be15ed16f1b275544f21e6111bf48506/LICENSE);
this fixture is an independent implementation under beryl's license.
