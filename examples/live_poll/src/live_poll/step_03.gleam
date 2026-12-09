import beryl
import beryl/channel
import beryl/presence
import beryl/socket.{type ReplyReference}
import beryl/wire
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/otp/static_supervisor
import gleam/set.{type Set}
import live_poll/poll
import live_poll/server
import live_poll/store

// #region poll-state
type PollState {
  PollState(room: String, viewers: Set(String), viewer_count: Int)
}

// #endregion poll-state

// #region poll-channel
pub fn poll_channel(polls: store.Store) -> channel.Handler {
  channel.handler("poll:*", fn(context) {
    case poll.room_name(context.topic) {
      Error(Nil) ->
        channel.reject(json.object([#("reason", json.string("unknown_topic"))]))
      Ok(room) -> {
        let membership = store.join(polls, room)
        channel.accept(PollState(
          room: room,
          viewers: set.new(),
          viewer_count: 0,
        ))
        |> channel.with_actions([
          channel.presence_track(
            context.socket_id,
            json.object([#("room", json.string(room))]),
          ),
        ])
        |> channel.on_presence(fn(state, event) {
          let viewers = apply_presence(state.viewers, event)
          let count = set.size(viewers)
          case count == state.viewer_count {
            True -> channel.stay(PollState(..state, viewers: viewers))
            False ->
              channel.next(
                PollState(..state, viewers: viewers, viewer_count: count),
                [
                  channel.push(
                    "viewers",
                    json.object([#("count", json.int(count))]),
                  ),
                ],
              )
          }
        })
        |> channel.on_decoded_message(
          decode: poll.decode_command,
          handle: fn(state, command, reply) {
            handle_command(polls, state, command, reply)
          },
          on_error: handle_invalid_message,
        )
        // Presence entries are removed automatically when the channel closes.
        |> channel.on_terminate(fn(_state, _reason) {
          store.leave(membership)
          []
        })
      }
    }
  })
}

// #endregion poll-channel

// #region apply-presence
fn apply_presence(viewers: Set(String), event: presence.Event) -> Set(String) {
  case event {
    presence.Snapshot(entries) ->
      entries
      |> list.map(fn(entry) { entry.session_id })
      |> set.from_list
    presence.Changed(joins: joins, leaves: leaves) -> {
      // Apply leaves before joins so metadata updates keep the right entry.
      let after_leaves =
        list.fold(leaves, viewers, fn(current, entry) {
          set.delete(current, entry.session_id)
        })
      list.fold(joins, after_leaves, fn(current, entry) {
        set.insert(current, entry.session_id)
      })
    }
  }
}

// #endregion apply-presence

fn handle_command(
  polls: store.Store,
  state: PollState,
  command: poll.Command,
  reply: Option(ReplyReference),
) -> channel.Next(PollState) {
  case command {
    poll.GetState ->
      channel.next(state, [
        channel.reply_ok(reply, poll.to_json(store.get(polls, state.room))),
      ])
    poll.Vote(choice) ->
      case store.vote(polls, state.room, choice) {
        Ok(updated) ->
          channel.next(state, [
            channel.reply_ok(reply, poll.to_json(updated)),
            channel.broadcast_from("poll_state", poll.to_json(updated)),
          ])
        Error(error) ->
          channel.next(state, [
            channel.reply_error(reply, poll.error_to_json(error)),
          ])
      }
    poll.Close | poll.Unsupported ->
      channel.next(state, [channel.discard_reply(reply)])
  }
}

fn handle_invalid_message(
  state: PollState,
  error: poll.CommandError,
  reply: Option(ReplyReference),
) -> channel.Next(PollState) {
  case error {
    poll.UnknownEvent(_) | poll.InvalidChoice ->
      channel.next(state, [channel.discard_reply(reply)])
  }
}

pub fn main() -> Nil {
  // Store and Ewe stay unsupervised here; step_05 moves them under the root
  // RestForOne supervisor alongside presence and beryl.
  let assert Ok(polls) = store.start()
  // #region presence-setup
  let #(presence_handle, presence_specification) =
    presence.supervised(presence.default_config("node1"))

  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_presence_handle(presence_handle)

  let assert Ok(#(sockets, beryl_specification)) =
    channel.supervised(config, handlers: [poll_channel(polls)])

  // Presence starts before beryl so channel joins always find a live handle.
  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.add(presence_specification)
    |> static_supervisor.add(beryl_specification)
    |> static_supervisor.start()
  // #endregion presence-setup

  server.listen(
    sockets,
    "Step 03 - live viewers with presence",
    8103,
    server.HealthEndpointDisabled,
    server.Presence,
  )
}
