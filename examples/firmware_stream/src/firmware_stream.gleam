import beryl
import beryl/channel
import beryl/overload
import beryl/transport/server
import beryl/wire
import beryl_ewe
import ewe.{type Body, type Connection}
import firmware_stream/stream
import gleam/erlang/process
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor
import gleam/result

const token = "firmware-fixture"

/// Start the loopback fixture and its Phoenix WebSocket endpoint.
pub fn main() -> Nil {
  let assert Ok(stream) = stream.start()
  let assert Ok(#(sockets, specification)) =
    channel.supervised(beryl.config(wire.phoenix_codec()), handlers: [
      stream.handler(stream),
    ])
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()

  let websocket =
    server.default_config("/events-socket/websocket")
    |> server.with_on_connect(fn(req) {
      let query_token =
        request.get_query(req) |> result.try(list.key_find(_, "token"))
      case query_token {
        Ok(value) if value == token -> Ok([#("user", stream.fixture_user)])
        Ok(_) | Error(_) -> Error(server.ConnectRejected)
      }
    })
  let assert Ok(_) =
    fn(req) {
      use <- beryl_ewe.upgrade(req, sockets, websocket)
      fixture(req, stream)
    }
    |> ewe.new
    |> ewe.listening(on: 8106)
    |> ewe.bind(to: "127.0.0.1")
    |> ewe.start

  io.println("Firmware fixture: ws://127.0.0.1:8106/events-socket")
  process.sleep_forever()
}

fn fixture(req: Request(Connection), stream: stream.Stream) -> Response(Body) {
  case req.method, request.path_segments(req) {
    http.Get, ["healthz"] -> respond(200, json.string("ok"))
    method, ["fixture", ..path] ->
      case request.get_header(req, "authorization") {
        Ok("Bearer " <> value) if value == token -> control(method, path, stream)
        Ok(_) | Error(_) -> respond(403, json.string("fixture token required"))
      }
    _, _ -> respond(404, json.string("not found"))
  }
}

fn control(
  method: http.Method,
  path: List(String),
  stream: stream.Stream,
) -> Response(Body) {
  case method, path {
    http.Get, ["subscriptions"] ->
      case stream.subscriptions(stream) {
        Ok(subscriptions) ->
          respond(
            200,
            json.array(subscriptions, fn(subscription) {
              json.object([
                #("device", json.string(subscription.device)),
                #("notice", notice_json(subscription.notice)),
              ])
            }),
          )
        Error(Nil) -> unavailable()
      }
    http.Post, ["progress", device, stage]
      if device == "alpha" || device == "beta"
    ->
      case stage {
        "downloading" ->
          publish(stream, device, stream.Progress(stage, Some(45)))
        "updating" -> publish(stream, device, stream.Progress(stage, Some(80)))
        "received" | "completed" ->
          publish(stream, device, stream.Progress(stage, None))
        _ -> respond(400, json.string("unknown fixture stage"))
      }
    http.Post, ["revoke", device] if device == "alpha" || device == "beta" ->
      case stream.revoke(stream, device) {
        Ok(notices) ->
          respond(
            202,
            json.object([
              #("access", json.string("revoked")),
              #("notifications", json.array(notices, notice_json)),
            ]),
          )
        Error(Nil) -> unavailable()
      }
    _, _ -> respond(404, json.string("unknown fixture command"))
  }
}

fn publish(
  stream: stream.Stream,
  device: String,
  progress: stream.Progress,
) -> Response(Body) {
  case stream.publish(stream, device, progress) {
    Ok(deliveries) -> {
      let errors =
        list.filter_map(deliveries, fn(delivery) {
          case delivery {
            Ok(Nil) -> Error(Nil)
            Error(error) -> Ok(overload.describe(error))
          }
        })
      let status = case errors {
        [] -> 200
        [_, ..] -> 503
      }
      respond(
        status,
        json.object([
          #("admitted", json.int(list.length(deliveries) - list.length(errors))),
          #("errors", json.array(errors, json.string)),
        ]),
      )
    }
    Error(Nil) -> unavailable()
  }
}

fn notice_json(notice: stream.Notice) -> json.Json {
  let #(status, error) = case notice {
    stream.Active -> #("active", None)
    stream.Admitted -> #("admitted", None)
    stream.Retrying -> #("retrying", None)
    stream.SenderUnavailable(error) -> #(
      "sender_unavailable",
      Some(overload.describe(error)),
    )
    stream.Unconfirmed(error) -> #(
      "unconfirmed",
      Some(overload.describe(error)),
    )
  }
  json.object([
    #("status", json.string(status)),
    #("error", json.nullable(error, json.string)),
  ])
}

fn unavailable() -> Response(Body) {
  respond(503, json.string("fixture store did not confirm the request"))
}

fn respond(status: Int, body: json.Json) -> Response(Body) {
  response.new(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(ewe.Text(json.to_string(body)))
}
