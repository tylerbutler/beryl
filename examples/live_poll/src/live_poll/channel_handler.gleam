import beryl/channel
import beryl/overload
import beryl/presence
import beryl/socket.{type ReplyReference}
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import live_poll/poll
import live_poll/store
import live_poll/timer

// #region poll-info
pub type PollInfo {
  ClosePoll
}

// #endregion poll-info

// #region guide-info
type GuideInfo {
  Ready(String)
}

// #endregion guide-info

type PollState {
  PollState(
    room: String,
    viewers: Set(String),
    viewer_count: Int,
    expiry_timer: Option(timer.TimerRef),
  )
}

type GuideState {
  GuideState(deliveries: Int, welcome_timer: Option(timer.TimerRef))
}

// #region server-events
type ServerEvent {
  StateChanged(poll.Poll)
  PollClosed(poll.Poll)
  ViewersChanged(count: Int)
  GuideTip(text: String, delivery: Int)
}

fn encode_event(event: ServerEvent) -> #(String, json.Json) {
  case event {
    StateChanged(state) -> #("poll_state", poll.to_json(state))
    PollClosed(state) -> #("poll_closed", poll.to_json(state))
    ViewersChanged(count) -> #(
      "viewers",
      json.object([#("count", json.int(count))]),
    )
    GuideTip(text, delivery) -> #(
      "tip",
      json.object([
        #("text", json.string(text)),
        #("delivery", json.int(delivery)),
      ]),
    )
  }
}

// #endregion server-events

// #region handlers
pub fn handlers(
  polls: store.Store,
  clock: timer.Timer,
  duration_ms: Int,
) -> List(channel.Handler) {
  [poll_channel(polls, clock, duration_ms), guide_channel(clock)]
}

// #endregion handlers

// #region poll-channel
fn poll_channel(
  polls: store.Store,
  clock: timer.Timer,
  duration_ms: Int,
) -> channel.Handler {
  channel.handler("poll:*", fn(context) {
    case poll.room_name(context.topic) {
      // Not a `poll:<room>` topic: refuse the join.
      Error(Nil) ->
        channel.reject(json.object([#("reason", json.string("unknown_topic"))]))
      Ok(room) -> {
        // The store monitors this worker; cleanup also happens if it is killed.
        let membership = store.join(polls, room)
        let expiry_token = store.expiry_token(membership)
        // `context.self` reaches only this channel, and only while this join
        // lasts.
        let expiry_timer =
          timer.after(clock, duration_ms, fn() {
            case channel.notify(context.self, ClosePoll) {
              Ok(Nil) | Error(overload.Closed) | Error(overload.Unavailable) ->
                Nil
              Error(error) ->
                io.println_error(
                  "[live_poll] timer notification rejected: "
                  <> overload.describe(error),
                )
            }
          })

        channel.accept(PollState(
          room: room,
          viewers: set.new(),
          viewer_count: 0,
          expiry_timer: Some(expiry_timer),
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
            False -> {
              let #(name, payload) = encode_event(ViewersChanged(count))
              channel.next(
                PollState(..state, viewers: viewers, viewer_count: count),
                [channel.push(name, payload)],
              )
            }
          }
        })
        // Invalid events go to `on_error` instead of `handle`.
        |> channel.on_decoded_message(
          decode: poll.decode_command,
          handle: fn(state, command, reply) {
            handle_command(polls, state, command, reply)
          },
          on_error: handle_invalid_message,
        )
        // #region on-info
        |> channel.on_info(fn(state, message) {
          let ClosePoll = message
          let next_state = PollState(..state, expiry_timer: None)
          case store.expire(polls, state.room, expiry_token) {
            Ok(updated) -> {
              let #(event, payload) = encode_event(PollClosed(updated))
              channel.next(next_state, [
                channel.broadcast(event, payload),
              ])
            }
            // A stale or duplicate timer: keep the state and do nothing.
            Error(Nil) -> channel.stay(next_state)
          }
        })
        // #endregion on-info
        // Runs when the channel closes, for any reason. Presence entries are
        // removed automatically by beryl.
        |> channel.on_terminate(fn(state, _reason) {
          cancel_timer(state.expiry_timer)
          store.leave(membership)
          []
        })
      }
    }
  })
}

// #endregion poll-channel

fn apply_presence(viewers: Set(String), event: presence.Event) -> Set(String) {
  case event {
    presence.Snapshot(entries) ->
      entries
      |> list.map(fn(entry) { entry.session_id })
      |> set.from_list
    presence.Changed(joins: joins, leaves: leaves) -> {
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
        // #region vote
        Ok(updated) -> {
          let #(event, payload) = encode_event(StateChanged(updated))
          channel.next(state, [
            // Reply to the voter first, then send the new state to every
            // other socket on this channel's topic.
            channel.reply_ok(reply, poll.to_json(updated)),
            channel.broadcast_from(event, payload),
          ])
        }
        // #endregion vote
        Error(error) ->
          channel.next(state, [
            channel.reply_error(reply, poll.error_to_json(error)),
          ])
      }
    // #region close
    poll.Close -> {
      cancel_timer(state.expiry_timer)
      let next_state = PollState(..state, expiry_timer: None)
      let actions = case store.close(polls, state.room) {
        store.ClosedNow(updated) -> {
          let #(event, payload) = encode_event(PollClosed(updated))
          [
            channel.reply_ok(reply, poll.to_json(updated)),
            channel.broadcast(event, payload),
          ]
        }
        store.AlreadyClosed(updated) -> [
          channel.reply_ok(reply, poll.to_json(updated)),
        ]
        store.RoomNotFound -> [channel.discard_reply(reply)]
      }
      channel.next(next_state, actions)
    }
    // #endregion close
    poll.Unsupported -> channel.next(state, [channel.discard_reply(reply)])
  }
}

fn handle_invalid_message(
  state: PollState,
  error: poll.CommandError,
  reply: Option(ReplyReference),
) -> channel.Next(PollState) {
  // Keep the tutorial's policy: ignore unsupported input, with or without a ref.
  case error {
    poll.UnknownEvent(_) | poll.InvalidChoice ->
      channel.next(state, [channel.discard_reply(reply)])
  }
}

// #region guide-channel
fn guide_channel(clock: timer.Timer) -> channel.Handler {
  channel.handler("guide", fn(context) {
    // Schedule a welcome tip from the timer actor into this channel's worker.
    let welcome_timer =
      timer.after(clock, 50, fn() { send_welcome_tip(context.self) })
    // The state counts the tips delivered so far.
    channel.accept(GuideState(deliveries: 0, welcome_timer: Some(welcome_timer)))
    |> channel.on_info(fn(state, message) {
      let Ready(text) = message
      let next_count = state.deliveries + 1
      // `encode_event` builds the "tip" event name and its JSON payload.
      let #(event, payload) = encode_event(GuideTip(text, next_count))
      channel.next(GuideState(deliveries: next_count, welcome_timer: None), [
        channel.push(event, payload),
      ])
    })
    |> channel.on_terminate(fn(state, _reason) {
      cancel_timer(state.welcome_timer)
      []
    })
  })
}

// #endregion guide-channel

fn send_welcome_tip(sender: channel.Sender(GuideInfo)) -> Nil {
  case
    channel.notify(
      sender,
      Ready("Tip: a second channel handler owns this private message type."),
    )
  {
    Ok(Nil) | Error(overload.Closed) | Error(overload.Unavailable) -> Nil
    Error(error) ->
      io.println_error(
        "[live_poll] guide notification rejected: " <> overload.describe(error),
      )
  }
}

fn cancel_timer(ref: Option(timer.TimerRef)) -> Nil {
  case ref {
    Some(handle) -> timer.cancel(handle)
    None -> Nil
  }
}
