import beryl
import beryl/channel
import beryl/transport/server
import beryl_ewe
import envoy
import ewe
import example_helper/static
import gleam/erlang/process
import gleam/http/request.{Request}
import gleam/int
import gleam/otp/static_supervisor
import gleam/result
import livebook_widget/widget
import livebook_widget/widget_wire

/// Run the single-widget fixture on the loopback interface.
pub fn main() -> Nil {
  let assert Ok(directory) = static.priv_static("livebook_widget")
  let assert Ok(fixture) = widget.start()
  let assert Ok(#(sockets, specification)) =
    channel.supervised(beryl.config(widget_wire.new()), handlers: [
      widget.handler(fixture.data),
    ])
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()
  let port = envoy.get("PORT") |> result.try(int.parse) |> result.unwrap(8011)
  let assert Ok(_) =
    fn(request) {
      use <- beryl_ewe.upgrade(
        request,
        sockets,
        server.default_config("/socket/websocket"),
      )
      let request = case request.path {
        "/" -> Request(..request, path: "/static/index.html")
        _ -> request
      }
      static.serve_static(
        request,
        under: "/static/",
        from: directory,
        next: static.not_found,
      )
    }
    |> ewe.new
    |> ewe.listening(on: port)
    |> ewe.bind(to: "127.0.0.1")
    |> ewe.start
  process.sleep_forever()
}
