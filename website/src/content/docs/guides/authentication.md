---
title: Authenticate WebSocket connections
description: Verify tokens in on_connect, block cross-site WebSocket hijacking, and authorize topic joins.
---

beryl authenticates each connection once inside the transport's `on_connect`
hook before the WebSocket handshake completes, much like Phoenix
`UserSocket.connect/3`. Verified identity pairs travel into your application
through `ConnectSeed.metadata`, where channel handlers (or raw dispatch `init`
and `update`) use them to authorize individual topic joins without re-verifying
credentials.

## 1. Define verified identity claims

Model verified credentials as a typed Gleam record instead of passing raw
tokens through handler code:

```gleam
pub type Claims {
  Claims(user_id: String, username: String, roles: List(String))
}
```

## 2. Extract the token from the handshake request

Because browsers cannot set custom headers on a WebSocket handshake, browser
clients typically pass a token in a **query parameter** (`?token=...`), while
server and native clients can send an **`Authorization: Bearer`** header:

```gleam
import gleam/http/request.{type Request}
import gleam/list
import gleam/result
import gleam/string

/// Prefer Authorization: Bearer, falling back to a ?token= query parameter.
fn extract_token(http_request: Request(body)) -> Result(String, Nil) {
  case bearer_token(request.get_header(http_request, "authorization")) {
    Ok(token) -> Ok(token)
    Error(_) ->
      request.get_query(http_request)
      |> result.try(list.key_find(_, "token"))
  }
}

fn bearer_token(header: Result(String, Nil)) -> Result(String, Nil) {
  use header <- result.try(header)
  case string.split(header, " ") {
    ["Bearer", token] -> Ok(token)
    _ -> Error(Nil)
  }
}
```

## 3. Verify the token in `on_connect`

Configure `server.with_on_connect` on your transport config (the same builder
works with `beryl_ewe.handler` using `Request(ewe.Connection)` and
`beryl_mist.handler` using `Request(mist.Connection)`). Implement
`verify_token` with your chosen signature or JWT library (such as
[`gleam_crypto`](https://hexdocs.pm/gleam_crypto/) for HMAC tokens) to check
signature validity and expiry:

```gleam
import beryl/transport/server

// let verify_token: fn(String) -> Result(Claims, Nil)

let websocket_config =
  server.default_config("/socket/websocket")
  // Reject cross-site handshakes when auth relies on ambient credentials.
  |> server.with_allowed_origins(["https://app.example.com"])
  |> server.with_on_connect(fn(http_request) {
    case extract_token(http_request) {
      Ok(token) ->
        case verify_token(token) {
          Ok(claims) -> Ok(claims_metadata(claims))
          Error(_) -> Error(server.ConnectRejected)
        }
      Error(_) -> Error(server.ConnectRejected)
    }
  })

/// ConnectSeed.metadata holds string pairs, so encode lists into one value.
fn claims_metadata(claims: Claims) -> List(#(String, String)) {
  [
    #("user_id", claims.user_id),
    #("username", claims.username),
    #("roles", string.join(claims.roles, ",")),
  ]
}
```

Returning `Error(server.ConnectRejected)` sends HTTP 403 before the WebSocket
upgrade completes, so unauthenticated clients never reach your handlers.
Returning `Ok(metadata)` admits the connection and attaches those verified
pairs to `ConnectSeed.metadata` (keeping `seed.headers` and `seed.query`
available for non-auth values such as locale or client version).

## 4. Authorize topic joins in channel handlers

In `beryl/channel`, every handler's `join` callback receives the socket's
`ConnectSeed` as `context.seed`. Decode the verified claims from
`context.seed.metadata`, check whether those claims allow the requested topic,
and store the `Claims` record in the channel's private state:

```gleam
import beryl/channel
import gleam/json

pub fn room_handler() -> channel.Handler {
  channel.handler("room:*", fn(context) {
    case claims_from_metadata(context.seed.metadata) {
      Ok(claims) ->
        case authorized_for_topic(claims, context.topic) {
          True -> channel.accept(claims)
          False -> channel.reject(forbidden())
        }
      // Fail closed if on_connect metadata is ever absent.
      Error(_) -> channel.reject(forbidden())
    }
  })
}

fn claims_from_metadata(metadata: List(#(String, String))) -> Result(Claims, Nil) {
  use user_id <- result.try(list.key_find(metadata, "user_id"))
  use username <- result.try(list.key_find(metadata, "username"))
  Ok(Claims(user_id:, username:, roles: decode_roles(metadata)))
}

fn decode_roles(metadata: List(#(String, String))) -> List(String) {
  case list.key_find(metadata, "roles") {
    Ok("") | Error(_) -> []
    Ok(roles) -> string.split(roles, ",")
  }
}

/// Example policy: "lobby" is open to any signed-in user, "room:<user_id>:*"
/// is private to that user (or an admin), and every other topic is denied.
fn authorized_for_topic(claims: Claims, topic: String) -> Bool {
  case string.split(topic, ":") {
    ["lobby"] -> True
    ["room", owner, ..] -> owner == claims.user_id || has_role(claims, "admin")
    _ -> False
  }
}

fn has_role(claims: Claims, role: String) -> Bool {
  list.contains(claims.roles, role)
}

fn forbidden() -> json.Json {
  json.object([#("reason", json.string("forbidden"))])
}
```

Reading only verified metadata inside `join` keeps signature and expiry checks
in one place (`on_connect`), while failing closed if `on_connect` is ever
removed from the transport config. See
[Read `JoinContext`](/guides/channels/#read-joincontext-and-use-its-typed-sender)
for all fields available during join.

### Authorize joins with raw dispatch

When using `beryl.supervised`, decode `info.seed.metadata` once in `init` into
an `Authenticated(Claims) | Anonymous` socket model, then check
`authorized_for_topic` inside the `socket.Join` branch of `update`:

```gleam
import beryl
import beryl/socket
import gleam/option

pub type AuthModel {
  Authenticated(claims: Claims)
  Anonymous
}

fn init_auth(info: socket.ConnectInfo(Message)) -> #(AuthModel, List(socket.Effect)) {
  case claims_from_metadata(info.seed.metadata) {
    Ok(claims) -> #(Authenticated(claims), [])
    Error(_) -> #(Anonymous, [])
  }
}

fn update_auth(
  model: AuthModel,
  input: socket.Input(Message),
) -> socket.Next(AuthModel) {
  case input {
    socket.Join(topic, _payload, reference) ->
      case model {
        Authenticated(claims) ->
          case authorized_for_topic(claims, topic) {
            True -> socket.Next(model, [socket.AcceptJoin(reference, option.None)])
            False -> socket.Next(model, [socket.RejectJoin(reference, forbidden())])
          }
        Anonymous -> socket.Next(model, [socket.RejectJoin(reference, forbidden())])
      }
    _ -> socket.Next(model, [])
  }
}
```

## Block cross-site WebSocket hijacking (CSWSH)

Because browsers send cookies automatically on WebSocket handshakes, a
malicious page can open a WebSocket to your server from a victim's browser if
you authenticate with cookies and skip `Origin` validation.

Configure `server.with_allowed_origins` to restrict handshakes to exact
origin matches (scheme, host, and explicit port):

```gleam
let cookie_websocket_config =
  server.default_config("/socket/websocket")
  |> server.with_allowed_origins(["https://app.example.com"])
  |> server.with_on_connect(fn(http_request) {
    validate_cookie_session(http_request)
  })
```

With an explicit allow-list, requests that omit `Origin` or supply a
non-matching origin receive HTTP 403 before the handshake. Without an
allow-list, beryl applies its default `SameAuthority` policy: it compares the
`Origin` authority (host and explicit port, case-insensitively) against the
request `Host` header (ignoring scheme and not normalizing default ports such
as `:443`), while admitting requests that omit `Origin` (such as
native clients).

Behind a reverse proxy, preserve the public `Host` header or configure an
explicit `with_allowed_origins` list; beryl never trusts `X-Forwarded-Host`
(Ewe's HTTP/2 extended CONNECT uses `:authority` when `Host` is absent). If
you need strict scheme matching, always set `with_allowed_origins`; if you
cannot maintain an origin allow-list, use explicit tokens instead of cookies.

## Authentication rules

- **Verify once per connection:** check signatures and expiry in `on_connect`,
  and keep join callbacks focused purely on topic authorization.
- **Pair cookies with explicit origin checks:** use `with_allowed_origins` for
  browser cookie sessions to block CSWSH and enforce HTTPS.
- **Inspect errors and diagnostics:** see
  [Reject a connection during authentication](/guides/error-handling/#reject-a-connection-during-authentication)
  and [Authentication failures](/troubleshooting#authentication-failures).
