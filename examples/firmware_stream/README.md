# Firmware progress stream

This loopback fixture exercises device access revocation on a Phoenix Channels
socket. The fixture user starts with access to `device:alpha` and `device:beta`.
It uses synthetic events, not real devices or firmware.

Run `gleam run` from this directory. Point the official `phoenix` JavaScript
client at `ws://127.0.0.1:8106/events-socket` with the socket parameter
`token: "firmware-fixture"`. Use one `Socket` to join both device topics. The
client appends `/websocket` to the endpoint. Listen for `firmware_update` and
register `onClose` on each channel.

Use a separate shell to publish fixture progress and revoke access:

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

Run `gleam test` for the queue-admission tests and
`pnpm -C examples/firmware_stream test` from the repository root for the
WebSocket test. The WebSocket test runs the stock npm client on Node 22 or
later and starts the fixture itself.

The fixture follows NervesHub's [event stream](https://docs.nerves-hub.org/outbound/event-stream),
including its [socket authentication](https://github.com/nerves-hub/nerves_hub_web/blob/b01aaca6be15ed16f1b275544f21e6111bf48506/lib/nerves_hub_web/channels/event_stream_socket.ex#L9-L40)
and [device channel revocation](https://github.com/nerves-hub/nerves_hub_web/blob/b01aaca6be15ed16f1b275544f21e6111bf48506/lib/nerves_hub_web/channels/device_events_stream_channel.ex#L25-L70).
NervesHub's source is [Apache-2.0](https://github.com/nerves-hub/nerves_hub_web/blob/b01aaca6be15ed16f1b275544f21e6111bf48506/LICENSE);
this fixture is an independent implementation under beryl's license.
