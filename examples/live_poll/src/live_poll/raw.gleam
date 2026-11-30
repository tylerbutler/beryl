import beryl/overload
import beryl/socket
import gleam/dynamic.{type Dynamic}
import gleam/erlang/reference.{type Reference}
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None}
import gleam/set.{type Set}
import live_poll/poll
import live_poll/store
import live_poll/timer

// #region stage
pub type Stage {
  ReadOnly
  Voting
  Timed
}

// #endregion stage

// #region message
pub type Message {
  // `generation` identifies the poll that the timer was set for.
  ClosePoll(topic: String, generation: Reference)
}

// #endregion message

// #region model
pub type Model {
  // This socket's own sender, and the poll topics it has joined.
  Model(sender: socket.Sender(Message), topics: Set(String))
}

// #endregion model

// #region init
pub fn init(
  info: socket.ConnectInfo(Message),
) -> #(Model, List(socket.Effect)) {
  // Start with no topics and no effects.
  #(Model(sender: info.self, topics: set.new()), [])
}

// #endregion init

pub fn update(
  stage: Stage,
  polls: store.Store,
  clock: timer.Timer,
  duration_ms: Int,
) -> fn(Model, socket.Input(Message)) -> socket.Next(Model) {
  fn(model: Model, input: socket.Input(Message)) {
    case input {
      socket.Join(topic, _payload, reference) -> {
        case poll.room_name(topic) {
          Ok(room) -> {
            // #region join-timer
            let generation = store.join(polls, room)
            case stage {
              Timed ->
                timer.after(clock, duration_ms, fn() {
                  // This runs in the timer actor, not the socket actor. The
                  // socket may have closed by now, so `notify` can fail.
                  case
                    socket.notify(model.sender, ClosePoll(topic, generation))
                  {
                    Ok(Nil) -> Nil
                    Error(error) ->
                      io.println_error(
                        "[live_poll] timer notification rejected: "
                        <> overload.describe(error),
                      )
                  }
                })
              ReadOnly | Voting -> Nil
            }
            // #endregion join-timer
            // #region accept-join
            socket.Next(
              // Remember the topic in this socket's model...
              Model(..model, topics: set.insert(model.topics, topic)),
              // ...and accept the join, passing back the reference from
              // `Join`, with no reply payload.
              [socket.AcceptJoin(reference, None)],
            )
            // #endregion accept-join
          }
          Error(_) ->
            // #region reject-join
            socket.Next(model, [
              socket.RejectJoin(
                reference,
                // The client receives this payload in the join's error reply.
                json.object([#("reason", json.string("unknown_topic"))]),
              ),
            ])
          // #endregion reject-join
        }
      }
      socket.Message(topic, event, payload, reply) ->
        // #region message-branch
        case set.contains(model.topics, topic), poll.room_name(topic) {
          // A poll topic this socket joined: handle the command.
          True, Ok(room) ->
            handle_command(
              stage,
              polls,
              model,
              topic,
              room,
              event,
              payload,
              reply,
            )
          // Anything else: release the reply reference without answering.
          False, Ok(_) | False, Error(_) | True, Error(_) ->
            socket.Next(model, socket.discard_reply(reply))
        }
      // #endregion message-branch
      // #region info-branch
      socket.Info(ClosePoll(topic, generation)) ->
        case poll.room_name(topic) {
          Ok(room) -> {
            let effects = case store.expire(polls, room, generation) {
              // Only the first timer for this poll's generation closes it.
              Ok(state) -> [
                socket.Broadcast(topic, "poll_closed", poll.to_json(state)),
              ]
              // A stale or duplicate timer: send nothing.
              Error(Nil) -> []
            }
            socket.Next(model, effects)
          }
          Error(_) -> socket.Next(model, [])
        }
      // #endregion info-branch
      // #region closed-branch
      // Runs whenever a topic ends: leave, disconnect, kick, timeout, or
      // shutdown.
      socket.Closed(topic, _reason) -> {
        case poll.room_name(topic) {
          // The store deletes the room when its last member leaves.
          Ok(room) -> store.leave(polls, room)
          Error(_) -> Nil
        }
        socket.Next(Model(..model, topics: set.delete(model.topics, topic)), [])
      }
      // This poll does not use binary frames.
      socket.Binary(_, _) -> socket.Next(model, [])
      // #endregion closed-branch
    }
  }
}

fn handle_command(
  stage: Stage,
  polls: store.Store,
  model: Model,
  topic: String,
  room: String,
  event: String,
  payload: Dynamic,
  reply: Option(socket.ReplyReference),
) -> socket.Next(Model) {
  case poll.command(event, payload) {
    // #region get-state
    poll.GetState ->
      socket.Next(
        model,
        // `reply_ok` returns an empty list when `reply` is None.
        socket.reply_ok(reply, poll.to_json(store.get(polls, room))),
      )
    // #endregion get-state
    poll.Vote(choice) ->
      case stage {
        ReadOnly -> socket.Next(model, socket.discard_reply(reply))
        Voting | Timed ->
          // #region vote-reply
          case store.vote(polls, room, choice) {
            Ok(state) ->
              socket.Next(
                model,
                // Reply to the voter first, then send the new state to every
                // other socket on the topic.
                socket.reply_ok(reply, poll.to_json(state))
                  |> list.append([
                    socket.BroadcastFrom(
                      topic,
                      "poll_state",
                      poll.to_json(state),
                    ),
                  ]),
              )
            // The poll has closed: send the voter an error reply.
            Error(error) ->
              socket.Next(
                model,
                socket.reply_error(reply, poll.error_to_json(error)),
              )
          }
        // #endregion vote-reply
      }
    poll.Close ->
      case stage {
        // #region timed-close
        Timed -> {
          case store.close(polls, room) {
            // This call closed the poll: reply, then tell everyone.
            store.ClosedNow(state) ->
              socket.Next(
                model,
                list.append(socket.reply_ok(reply, poll.to_json(state)), [
                  socket.Broadcast(topic, "poll_closed", poll.to_json(state)),
                ]),
              )
            // The poll was already closed: reply without broadcasting again.
            store.AlreadyClosed(state) ->
              socket.Next(model, socket.reply_ok(reply, poll.to_json(state)))
            // The room no longer exists: release the reply reference.
            store.RoomNotFound ->
              socket.Next(model, socket.discard_reply(reply))
          }
        }
        // #endregion timed-close
        ReadOnly | Voting -> socket.Next(model, socket.discard_reply(reply))
      }
    poll.Unsupported -> socket.Next(model, socket.discard_reply(reply))
  }
}
