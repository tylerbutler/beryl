import beryl
import beryl/channel
import beryl/socket.{type ReplyReference}
import beryl/wire
import gleam/json
import gleam/option.{type Option}
import gleam/otp/static_supervisor
import live_poll/poll
import live_poll/server
import live_poll/store

// #region poll-channel
pub fn poll_channel(polls: store.Store) -> channel.Handler {
  channel.handler("poll:*", fn(context) {
    case poll.room_name(context.topic) {
      Error(Nil) ->
        channel.reject(json.object([#("reason", json.string("unknown_topic"))]))
      Ok(room) -> {
        let membership = store.join(polls, room)
        channel.accept(room)
        |> channel.on_decoded_message(
          decode: poll.decode_command,
          handle: fn(room, command, reply) {
            handle_command(polls, room, command, reply)
          },
          on_error: handle_invalid_message,
        )
        |> channel.on_terminate(fn(_room, _reason) {
          store.leave(membership)
          []
        })
      }
    }
  })
}

// #endregion poll-channel

fn handle_command(
  polls: store.Store,
  room: String,
  command: poll.Command,
  reply: Option(ReplyReference),
) -> channel.Next(String) {
  case command {
    poll.GetState ->
      channel.next(room, [
        channel.reply_ok(reply, poll.to_json(store.get(polls, room))),
      ])
    // #region vote
    poll.Vote(choice) ->
      case store.vote(polls, room, choice) {
        Ok(updated) ->
          channel.next(room, [
            // Reply to the voter first, then send the updated state to every
            // other socket on this channel's topic.
            channel.reply_ok(reply, poll.to_json(updated)),
            channel.broadcast_from("poll_state", poll.to_json(updated)),
          ])
        Error(error) ->
          channel.next(room, [
            channel.reply_error(reply, poll.error_to_json(error)),
          ])
      }
    // #endregion vote
    poll.Close | poll.Unsupported ->
      channel.next(room, [channel.discard_reply(reply)])
  }
}

fn handle_invalid_message(
  room: String,
  error: poll.CommandError,
  reply: Option(ReplyReference),
) -> channel.Next(String) {
  case error {
    poll.UnknownEvent(_) | poll.InvalidChoice ->
      channel.next(room, [channel.discard_reply(reply)])
  }
}

pub fn main() -> Nil {
  // Store and Ewe stay unsupervised in early steps; step_05 moves them into
  // the full five-child RestForOne supervision tree.
  let assert Ok(polls) = store.start()
  let assert Ok(#(sockets, beryl_specification)) =
    channel.supervised(beryl.config(wire.phoenix_codec()), handlers: [
      poll_channel(polls),
    ])

  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(beryl_specification)
    |> static_supervisor.start()

  server.listen(
    sockets,
    "Step 02 - vote and broadcast",
    8102,
    server.HealthEndpointDisabled,
    server.Voting,
  )
}
