import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import lattice_maps/or_map.{type ORMap}

const receive_timeout_ms = 1000

pub opaque type Store {
  Store(subject: Subject(Message))
}

type Message {
  GetState(key: String, reply: Subject(Result(String, Nil)))
  MergeState(key: String, encoded: String)
}

type State {
  State(documents: Dict(String, Document))
}

type Document {
  Document(or_map: ORMap, encoded: Option(String))
}

pub type GetError {
  NotFound
  Timeout
}

pub fn start() -> Result(Store, actor.StartError) {
  actor.new(State(documents: dict.new()))
  |> actor.on_message(handle_message)
  |> actor.start
  |> result.map(fn(started) { Store(subject: started.data) })
}

pub fn get_state(store: Store, key: String) -> Result(String, GetError) {
  let reply = process.new_subject()
  process.send(store.subject, GetState(key: key, reply: reply))

  case process.receive(from: reply, within: receive_timeout_ms) {
    Ok(Ok(encoded)) -> Ok(encoded)
    Ok(Error(Nil)) -> Error(NotFound)
    Error(_) -> Error(Timeout)
  }
}

pub fn merge_state(store: Store, key: String, encoded: String) -> Nil {
  process.send(store.subject, MergeState(key: key, encoded: encoded))
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    GetState(key, reply) -> {
      case dict.get(state.documents, key) {
        Error(_) -> {
          process.send(reply, Error(Nil))
          actor.continue(state)
        }
        Ok(Document(_, Some(cached))) -> {
          process.send(reply, Ok(cached))
          actor.continue(state)
        }
        Ok(Document(stored_map, None)) -> {
          let encoded = stored_map |> or_map.to_json |> json.to_string
          process.send(reply, Ok(encoded))
          let new_documents =
            dict.insert(
              state.documents,
              key,
              Document(stored_map, Some(encoded)),
            )
          actor.continue(State(documents: new_documents))
        }
      }
    }

    MergeState(key, encoded) -> {
      let documents = case or_map.from_json(encoded) {
        Error(_) -> {
          // Decode failure is silent at the wire level (callers don't await),
          // so surface it on stderr to aid debugging schema/version skew.
          io.println_error(
            "[collab_document.document_store] discarded MergeState for key="
            <> key
            <> " (or_map.from_json failed)",
          )
          state.documents
        }
        Ok(remote) -> merge_document(state.documents, key, remote)
      }
      actor.continue(State(documents: documents))
    }
  }
}

fn merge_document(
  documents: Dict(String, Document),
  key: String,
  remote: ORMap,
) -> Dict(String, Document) {
  case dict.get(documents, key) {
    Error(_) -> dict.insert(documents, key, Document(remote, None))
    Ok(Document(local, _)) ->
      case or_map.merge(local, remote) {
        Ok(merged) -> dict.insert(documents, key, Document(merged, None))
        Error(_) -> {
          // ORMap merges should be commutative — failure indicates a real
          // bug worth seeing rather than silently dropping remote edits.
          io.println_error(
            "[collab_document.document_store] or_map.merge failed for key="
            <> key
            <> "; remote edits discarded",
          )
          documents
        }
      }
  }
}
