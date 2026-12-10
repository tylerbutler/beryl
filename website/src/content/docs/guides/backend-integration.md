---
title: Connect beryl to an existing backend
description: Keep authentication and database writes in your backend, then send real-time updates through beryl.
---

beryl does not have to replace your application backend. An existing Phoenix,
Rails, Go, or Gleam service can stay the source of truth for **authentication
and database writes**, while beryl maintains live WebSocket connections and
fans out updates:

1. Your backend authenticates users and issues a signed token.
2. beryl verifies that token in `on_connect` when the browser connects.
3. Whenever domain data changes, your backend posts to a private publish endpoint.
4. That endpoint pushes the change to subscribers with `beryl.broadcast`.

```text
Browser ──WebSocket──► beryl ◄──HTTP POST /internal/publish── Backend
                         │                                      │
                         └── broadcasts to topic subscribers     └── owns auth + DB
```

Any trusted HTTP handler, background worker, or webhook consumer can publish
through the same `beryl.Sockets` handle from either `channel.supervised` or
`beryl.supervised`. In a multi-node deployment wired with `beryl.with_pubsub`,
your backend posts to **any single** beryl node (for example, behind an
internal load balancer), and PubSub distributes that `beryl.broadcast` call to
subscribers on every connected node.

## Add a private publish endpoint

Serve the publish endpoint on the same Ewe listener that handles WebSocket
upgrades, passing in your shared secret so only your backend can call it
(Mist applications use the same layout with `beryl_mist.handler` and
`mist.read_body`):

```gleam
import beryl
import beryl/transport/server
import beryl_ewe
import ewe
import gleam/http.{Post}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}

fn handler(
  sockets: beryl.Sockets,
  websocket_config: server.TransportConfig(ewe.Connection),
  expected_secret: String,
) -> fn(Request(ewe.Connection)) -> Response(ewe.Body) {
  use http_request <- beryl_ewe.handler(sockets, websocket_config)
  case request.path_segments(http_request), http_request.method {
    ["internal", "publish"], Post ->
      case authorized_internal(http_request, expected_secret) {
        True -> publish(http_request, sockets)
        False -> empty_response(403)
      }
    _, _ -> empty_response(404)
  }
}

fn empty_response(status: Int) -> Response(ewe.Body) {
  response.new(status) |> response.set_body(ewe.Empty)
}
```

Validate incoming topic names before calling `beryl.broadcast`, because
`beryl.broadcast` accepts any string without checking topic syntax or
prefixes. Map admission and validation outcomes to clear HTTP statuses: `400`
for malformed JSON or disallowed topics, `413` if the body or broadcast
exceeds limits, `503` when beryl is unavailable or overloaded, and `202` once
beryl admits the broadcast:

```gleam
import beryl/overload
import beryl/topic
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/result
import gleam/string

pub type PublishRequest {
  PublishRequest(topic: String, order_id: String, status: String)
}

fn publish(
  http_request: Request(ewe.Connection),
  sockets: beryl.Sockets,
) -> Response(ewe.Body) {
  case ewe.read_body(http_request, limit: 1_000_000) {
    Error(ewe.BodyTooLarge) -> empty_response(413)
    Error(ewe.InvalidBody) -> empty_response(400)
    Ok(request) ->
      case json.parse_bits(request.body, publish_request_decoder()) {
        Error(_) -> empty_response(400)
        Ok(update) -> broadcast_update(sockets, update)
      }
  }
}

fn publish_request_decoder() -> decode.Decoder(PublishRequest) {
  use topic <- decode.field("topic", decode.string)
  use order_id <- decode.field("order_id", decode.string)
  use status <- decode.field("status", decode.string)
  decode.success(PublishRequest(topic:, order_id:, status:))
}

fn broadcast_update(
  sockets: beryl.Sockets,
  update: PublishRequest,
) -> Response(ewe.Body) {
  use <- bool.guard(
    when: result.is_error(topic.validate(update.topic))
      || !string.starts_with(update.topic, "orders:"),
    return: empty_response(400),
  )
  let payload = json.object([
    #("order_id", json.string(update.order_id)),
    #("status", json.string(update.status)),
  ])
  case beryl.broadcast(sockets, update.topic, "order_updated", payload) {
    Ok(Nil) -> empty_response(202)
    Error(overload.ItemTooLarge(_)) -> empty_response(413)
    Error(overload.Unavailable)
    | Error(overload.Closed)
    | Error(overload.Overloaded(_)) -> empty_response(503)
  }
}
```

`Ok(Nil)` confirms router admission, not client receipt, and succeeds even when
no sockets are subscribed to `update.topic`. Because broadcasts reach only
currently connected subscribers, clients that reconnect after a missed update
should fetch current state from your backend or during channel `join`.

If your backend knows the initiating `socket_id` to exclude, call
`beryl.broadcast_from(sockets, socket_id, topic, event, payload)` instead. To
fan out to several related topics in one step from the same publish route, use
`group.broadcast`.

## Protect the endpoint

Compare the shared secret in constant time with `crypto.secure_compare`, fail
closed if the configured secret is empty, and keep the route on a private
network or behind a reverse proxy that blocks public browser traffic:

```gleam
import gleam/crypto

fn authorized_internal(
  http_request: Request(body),
  expected_secret: String,
) -> Bool {
  use <- bool.guard(when: expected_secret == "", return: False)
  case request.get_header(http_request, "x-internal-secret") {
    Ok(provided) ->
      crypto.secure_compare(
        <<provided:utf8>>,
        <<expected_secret:utf8>>,
      )
    Error(_) -> False
  }
}
```

## Send typed updates to one socket

Use `beryl.broadcast` when your backend publishes JSON updates by topic. When
a long-lived process in the same BEAM node needs to send a typed message to
one specific connection, pass `channel.JoinContext.self` and call
`channel.notify(sender, message)` so it arrives in that join's `on_info`
callback (or pass `socket.ConnectInfo.self` and call `socket.notify` for raw
dispatch `socket.Info`).

Both notification functions return an admission `Result(Nil, overload.AdmissionError)`
and are not BEAM `Subject` handles, so adapt Subject-only producers inside an
application-owned forwarder that handles conversion, admission errors, and
cleanup when the join or socket ends. See
[Read `JoinContext`](/guides/channels/#read-joincontext-and-use-its-typed-sender)
and [Handle send results](/guides/overload/#handle-send-results).

## Next steps

- [Authentication](/guides/authentication/): verify tokens issued by your backend during WebSocket upgrade
- [PubSub](/guides/pubsub/#connect-beryl-to-pubsub): distribute `beryl.broadcast` across multiple BEAM nodes
- [Overload handling](/guides/overload/#handle-send-results): handle router and socket admission errors cleanly
- [Production hardening](/guides/production-hardening/): tune limits and protect internal routes in production
