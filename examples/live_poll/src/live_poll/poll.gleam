import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/result
import gleam/string

pub type Choice {
  Gleam
  Erlang
}

pub type Status {
  Open
  Closed
}

pub type Poll {
  Poll(
    generation: Int,
    revision: Int,
    gleam_votes: Int,
    erlang_votes: Int,
    status: Status,
  )
}

pub type VoteError {
  PollClosed
}

// #region close-result
// `ClosedNow` means this call closed the poll, so only that caller broadcasts.
pub type CloseResult {
  ClosedNow(Poll)
  AlreadyClosed(Poll)
}

// #endregion close-result

pub type Command {
  GetState
  Vote(Choice)
  Close
  Unsupported
}

pub type CommandError {
  UnknownEvent(String)
  InvalidChoice
}

pub fn new() -> Poll {
  Poll(
    generation: 0,
    revision: 0,
    gleam_votes: 0,
    erlang_votes: 0,
    status: Open,
  )
}

/// Accept one non-empty room segment in a `poll:<room>` topic.
pub fn room_name(topic: String) -> Result(String, Nil) {
  case string.split(topic, ":") {
    ["poll", room] if room != "" -> Ok(room)
    _ -> Error(Nil)
  }
}

// #region command
// The raw handler calls `command`, which turns any decoding failure into
// `Unsupported`.
pub fn command(event: String, payload: Dynamic) -> Command {
  decode_command(event, payload) |> result.unwrap(Unsupported)
}

/// Decode client events for the typed channel; raw tutorial steps keep `command`.
pub fn decode_command(
  event: String,
  payload: Dynamic,
) -> Result(Command, CommandError) {
  case event {
    "get_state" -> Ok(GetState)
    "close_poll" -> Ok(Close)
    "vote" -> {
      // Read the payload's "option" field as a string.
      let option = {
        use value <- decode.field("option", decode.string)
        decode.success(value)
      }
      case decode.run(payload, option) {
        Ok("gleam") -> Ok(Vote(Gleam))
        Ok("erlang") -> Ok(Vote(Erlang))
        // A missing field or an unknown choice is an error, not a vote.
        Ok(_) | Error(_) -> Error(InvalidChoice)
      }
    }
    _ -> Error(UnknownEvent(event))
  }
}

// #endregion command

pub fn vote(poll: Poll, choice: Choice) -> Result(Poll, VoteError) {
  case poll.status, choice {
    Closed, Gleam | Closed, Erlang -> Error(PollClosed)
    Open, Gleam ->
      Ok(
        Poll(
          ..poll,
          revision: poll.revision + 1,
          gleam_votes: poll.gleam_votes + 1,
        ),
      )
    Open, Erlang ->
      Ok(
        Poll(
          ..poll,
          revision: poll.revision + 1,
          erlang_votes: poll.erlang_votes + 1,
        ),
      )
  }
}

// #region close
pub fn close(poll: Poll) -> CloseResult {
  case poll.status {
    Open -> ClosedNow(Poll(..poll, revision: poll.revision + 1, status: Closed))
    Closed -> AlreadyClosed(poll)
  }
}

// #endregion close

pub fn to_json(poll: Poll) -> json.Json {
  json.object([
    #("generation", json.int(poll.generation)),
    #("revision", json.int(poll.revision)),
    #("question", json.string("Which BEAM language are you using today?")),
    #("gleam", json.int(poll.gleam_votes)),
    #("erlang", json.int(poll.erlang_votes)),
    #("open", json.bool(poll.status == Open)),
  ])
}

pub fn error_to_json(error: VoteError) -> json.Json {
  case error {
    PollClosed -> json.object([#("reason", json.string("poll_closed"))])
  }
}
