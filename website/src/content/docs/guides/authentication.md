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
clients often pass a short-lived ticket in a **query parameter**
(`?token=...`), while server and native clients send an
**`Authorization: Bearer`** header:

```gleam
import gleam/bool
import gleam/http/request.{type Request}
import gleam/list
import gleam/result
import gleam/string

/// Prefer Authorization: Bearer, falling back to a ?token= query parameter.
fn extract_token(http_request: Request(body)) -> Result(String, Nil) {
  case bearer_token(request.get_header(http_request, "authorization")) {
    Ok(token) -> Ok(token)
    Error(_) -> query_token(http_request)
  }
}

fn bearer_token(header: Result(String, Nil)) -> Result(String, Nil) {
  use header <- result.try(header)
  use #(scheme, token) <- result.try(string.split_once(header, " "))
  let token = string.trim(token)
  use <- bool.guard(
    when: string.lowercase(scheme) != "bearer" || token == "",
    return: Error(Nil),
  )
  Ok(token)
}

fn query_token(http_request: Request(body)) -> Result(String, Nil) {
  use query <- result.try(request.get_query(http_request))
  use token <- result.try(list.key_find(query, "token"))
  use <- bool.guard(when: token == "", return: Error(Nil))
  Ok(token)
}
```

:::caution[Protect tokens in query strings]
Query parameters appear in reverse-proxy access logs, browser history,
`Referer` headers, and `ConnectSeed.query` (which every channel `join`
callback receives). When browsers authenticate with `?token=`, issue
short-lived, single-use connection tickets rather than long-lived session
tokens or API keys, and strip query strings from proxy logs. If
authentication can wait until the first join, send the credential in the
`phx_join` payload instead (as in the portable channels example).
:::

## 3. Verify the token in `on_connect`

Configure `server.with_on_connect` on your transport config. The same builder
works with `beryl_ewe.handler` (`Request(ewe.Connection)`) and
`beryl_mist.handler` (`Request(mist.Connection)`). Implement `verify_token`
with a signature or JWT library such as
[`gleam_crypto`](https://hexdocs.pm/gleam_crypto/) for HMAC tokens to check
signature validity and expiry:

```gleam
import beryl/transport/server

pub fn websocket_config(
  verify_token: fn(String) -> Result(Claims, Nil),
) -> server.TransportConfig(body) {
  server.default_config("/socket/websocket")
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
}

/// ConnectSeed.metadata holds string pairs, so encode lists into one value.
fn claims_metadata(claims: Claims) -> List(#(String, String)) {
  [
    #("user_id", claims.user_id),
    #("username", claims.username),
    #("roles", string.join(claims.roles, ",")),
  ]
}
```

`server.ConnectError` has a single variant, `ConnectRejected`, which sends
HTTP `403` with an empty body before the WebSocket upgrade finishes (it does
not support custom status codes such as `401` or custom response headers).
Because `on_connect` runs synchronously on the HTTP request process after
origin, `?vsn=`, IP, and connection-limit checks (see
[Upgrade admission order](/guides/websocket/#upgrade-admission-order)), prefer
local signature verification over blocking external lookups, or give external
calls a strict timeout.

Returning `Ok(metadata)` admits the connection and attaches those verified
pairs to `ConnectSeed.metadata` while leaving `seed.headers` and `seed.query`
available for non-auth values such as locale or client version. Keep the
default `SameAuthority` policy above (or call `server.with_allow_all_origins()`
for a public cross-origin token endpoint) when non-browser clients connect
with `Authorization: Bearer`: `server.with_allowed_origins` rejects requests
that omit an `Origin` header before `on_connect` runs.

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

/// Shared policy across handlers (such as "lobby" and "room:*"): any signed-in
/// user can join "lobby", only the owner or an admin can join "room:<user_id>:*",
/// and every other topic is denied.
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
removed from the transport config. If your role names can contain commas,
serialize `roles` with JSON instead of `string.join(..., ",")`. See
[Read `JoinContext`](/guides/channels/#read-joincontext-and-use-its-typed-sender)
for all fields available during join.

### Authorize joins with raw dispatch

When using `beryl.supervised`, decode `info.seed.metadata` once in `init` into
an `Authenticated(Claims) | Anonymous` socket model, then check
`authorized_for_topic` inside the `socket.Join` branch of `update`. Match
`socket.Message` as well so unhandled client messages discard their reply
reference instead of leaving pending operations open:

```gleam
import beryl/socket
import gleam/option

pub type AuthModel {
  Authenticated(claims: Claims)
  Anonymous
}

fn init_auth(
  info: socket.ConnectInfo(message),
) -> #(AuthModel, List(socket.Effect)) {
  case claims_from_metadata(info.seed.metadata) {
    Ok(claims) -> #(Authenticated(claims), [])
    Error(_) -> #(Anonymous, [])
  }
}

fn update_auth(
  model: AuthModel,
  input: socket.Input(message),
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
    socket.Message(_topic, _event, _payload, reference) ->
      socket.Next(model, socket.discard_reply(reference))
    socket.Binary(..) | socket.Closed(..) | socket.Info(..) ->
      socket.Next(model, [])
  }
}
```

## Block cross-site WebSocket hijacking (CSWSH)

Because browsers attach cookies to cross-site WebSocket handshakes, a
malicious page can open a WebSocket to your server from a victim's browser if
you authenticate with cookies and skip `Origin` validation.

Configure `server.with_allowed_origins` to restrict handshakes to exact,
case-sensitive origin matches (scheme, host, and any explicit port, with no
trailing slash):

```gleam
pub fn cookie_websocket_config(
  validate_cookie_session: fn(Request(body)) ->
    Result(List(#(String, String)), server.ConnectError),
) -> server.TransportConfig(body) {
  server.default_config("/socket/websocket")
  |> server.with_allowed_origins(["https://app.example.com"])
  |> server.with_on_connect(validate_cookie_session)
}
```

`beryl/transport/server` supports three origin policies:

- **Default (`SameAuthority`):** compares the `Origin` authority (host and any
  explicit port, case-insensitively) against the request `Host` header, while
  ignoring scheme and not normalizing default ports such as `:443`. Admits
  requests that omit `Origin` (such as native and server clients).
- **`server.with_allowed_origins(origins)` (`AllowList`):** requires an exact,
  case-sensitive match against one of the listed origin strings. Rejects
  requests with a non-matching or missing `Origin` header with HTTP `403`
  before `on_connect` runs. Use this for cookie-authenticated browser sockets
  or when you must enforce HTTPS origins.
- **`server.with_allow_all_origins()` (`AllowAll`):** disables `Origin`
  checking for every request. Use this only when authentication relies on
  explicit tokens and never on ambient browser cookies.

Behind a reverse proxy, preserve the public `Host` header or configure an
explicit `with_allowed_origins` list; beryl never trusts `X-Forwarded-Host`
(Ewe's HTTP/2 extended `CONNECT` uses `:authority` when `Host` is absent). If
your app serves both cookie-authenticated browser clients and header-based
native clients, mount them on separate socket paths with separate transport
configs.

## Next steps

- [WebSocket transport](/guides/websocket/#upgrade-admission-order): see the full upgrade admission pipeline and `ConnectSeed` fields
- [Error handling](/guides/error-handling/#reject-a-connection-during-authentication): handle authentication rejections and join failures cleanly
- [Production hardening](/guides/production-hardening/): pair origin checks with rate limits, connection ceilings, and trusted-proxy IP extraction
- [Troubleshooting](/troubleshooting/#authentication-failures): diagnose rejected upgrades and missing metadata
