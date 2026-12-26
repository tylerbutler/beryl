# Lustre presence

## Overview

This example shows authenticated online users in a Lustre dashboard with
`beryl/presence`.

The HTTP server has two demo users. A login route sets an HMAC-signed,
HTTP-only session cookie. The same-origin WebSocket handshake sends that
cookie automatically. The transport validates it once in `on_connect` and
stores the verified user fields in `ConnectSeed.metadata`. The dashboard
channel authorizes the join from that metadata; the client sends no second
token.

The supervision tree starts presence before the channel runtime.
Presence starts its PubSub sync scope from its supervised initializer.
The dashboard uses `channel.with_presence` to track the authenticated `user.id`
with `name` and `avatar_url` metadata. beryl assigns a distinct `phx_ref` to
each tab, sends `presence_state` on join, and broadcasts `presence_diff` on
join and leave. The Lustre client groups tabs by user ID and shows each user's
name and avatar once.

```mermaid
flowchart LR
  Login["Demo login"] --> Cookie["Signed HTTP-only cookie"]
  Cookie --> Ewe["Ewe on_connect"]
  Ewe --> Channel["Authenticated dashboard channel"]
  Channel --> Presence["Supervised presence + PubSub sync"]
  Presence --> Events["presence_state / presence_diff"]
  Events --> Lustre["Lustre online-user list"]
```

Run the example from this directory:

```sh
pnpm start
```

Then open <http://localhost:8002> and select a user.

Open a second tab to see another session for the same user. To sign in as the
other demo user, use a separate browser profile or private window. Close that
tab or select **Disconnect** to remove its presence from the other dashboard.
Channel leave also removes presence without closing the WebSocket.

The default transport origin policy rejects cross-origin browser WebSocket
handshakes. The session secret is generated at startup, so restarting the
example invalidates all demo sessions. A production HTTPS deployment must
also add the `Secure` cookie attribute.

## Subdirectories and boundaries

- [Server source](./src/README.md): startup, cookie authentication, and dashboard channel.
- [Client package](./client/README.md): Lustre model, Phoenix adapters, and presence decoding.
- [Bundler](./scripts/README.md): builds the browser asset from the compiled client.

## Interface

`src/lustre_presence.gleam:main` starts the Erlang server.
The nested `client/gleam.toml` owns the JavaScript-targeted
`lustre_presence_client` package. `package.json:scripts.start` builds the
client before starting the server.

## Invariants

- `src/lustre_presence.gleam:main` shares one startup secret between HTTP
  sessions and WebSocket authentication.
- `src/lustre_presence/auth.gleam:session_cookie` omits `Secure` in this
  local demo. `router.gleam:handle_request` lets you select a known demo user
  without credential verification.
- `src/lustre_presence/dashboard.gleam:channel` uses authenticated metadata;
  `client/src/lustre_presence_client.gleam:main` joins `page:dashboard`.
- Presence keys use authenticated user IDs; each tab has its own server reference.
- `RestForOne` starts presence before beryl and restarts beryl if presence exits.
  The presence sync scope is separate from JSON broadcast scopes.

## Side effects

The server creates a secret, starts presence and channel supervision, and listens on port 8002.
Login/logout responses change cookies; the browser starts Lustre and a
WebSocket. `scripts/bundle-client.mjs` writes the browser bundle.

## Verification

From the repository root: `cd examples/lustre_presence && gleam build`;
`pnpm -C examples/lustre_presence build:client` checks bundling.
`pnpm -C examples/lustre_presence test` runs Node tests followed by Gleam tests.
`cd examples/lustre_presence/client && gleam test` runs the client model tests.
`pnpm -C examples/lustre_presence test:e2e` builds the client, starts the server,
and runs Chromium tests for cookie authentication, snapshots, two-tab diffs,
channel leave, and dashboard rendering.
The root workspace test task excludes the nested client, not the server.
