# Presence server source

## Overview

The server wires signed-cookie authentication into the Ewe WebSocket transport
and tracks dashboard users with supervised presence.

## Interface

- `lustre_presence.gleam:main` starts the application.
- [Server modules](./lustre_presence/README.md) own cookies, users, channel
  authorization, and HTTP routing.

## Invariants

- `lustre_presence.gleam:main` shares one startup secret between HTTP cookie
  validation and WebSocket `on_connect`.
- Rejected handshakes do not receive authenticated channel metadata.
- The entry point configures frame/message/join/connection rates and caps.
- Presence starts its PubSub sync scope in its initializer. `RestForOne` starts
  presence before beryl and restarts beryl when presence exits.

## Side effects

`lustre_presence.gleam:main` generates the secret, starts presence, beryl, and Ewe
on port 8002, prints startup URLs, and sleeps indefinitely.

## Verification

From the repository root: `cd examples/lustre_presence && gleam build`.
`pnpm -C examples/lustre_presence test` runs Node tests and Gleam tests.
