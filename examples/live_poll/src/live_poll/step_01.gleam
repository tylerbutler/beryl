import beryl
import beryl/channel
import beryl/wire
import gleam/json
import gleam/otp/static_supervisor
import live_poll/poll
import live_poll/server

// #region handler
pub fn poll_channel() -> channel.Handler {
  channel.handler("poll:*", fn(context) {
    case poll.room_name(context.topic) {
      Error(Nil) ->
        channel.reject(json.object([#("reason", json.string("unknown_topic"))]))
      Ok(_room) ->
        channel.accept(poll.new())
        |> channel.on_message(fn(current, message) {
          case message.event {
            "get_state" ->
              channel.next(current, [
                channel.reply_ok(message.reply, poll.to_json(current)),
              ])
            _ -> channel.next(current, [channel.discard_reply(message.reply)])
          }
        })
    }
  })
}

// #endregion handler

pub fn main() -> Nil {
  // #region start
  let assert Ok(#(sockets, beryl_specification)) =
    channel.supervised(beryl.config(wire.phoenix_codec()), handlers: [
      poll_channel(),
    ])

  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(beryl_specification)
    |> static_supervisor.start()
  // #endregion start

  server.listen(
    sockets,
    "Step 01 - join a poll channel",
    8101,
    server.HealthEndpointDisabled,
    server.ReadOnly,
  )
}
