//// `ReplyReference` validity and single-use semantics for app-side dispatch. A
//// reply reference is single-use (a second reply against it is dropped) and stops
//// being valid once its topic closes — a stored reference replied to after the
//// topic left, or after a leave+rejoin, is dropped rather than sent as a
//// stale/duplicate reply. A reference stored while its topic stays open can still
//// be answered from a later turn (deferred reply).

import app_test_helper
import beryl
import beryl/socket.{
  type ReplyReference, AcceptJoin, Info, Join, Message, Next, ReplyError,
  ReplyOk,
}
import beryl/wire
import gleam/erlang/process
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should
import test_helper

pub type AppMessage {
  Barrier(process.Subject(Nil))
  DiscardPrevious
  DiscardStashed
  ReplyStashed
  ReplyPrevious
}

type Model {
  Model(stashed: Option(ReplyReference), previous: Option(ReplyReference))
}

/// - "double": reply to the same reference twice in one effects list (single-use).
/// - "stash": store the reference without replying (deferred reply).
/// - `Info(DiscardStashed)`: discard the stored ref without a wire reply.
/// - `Info(DiscardPrevious)`: attempt to discard the previous reference.
/// - `Info(ReplyStashed)`: reply with the stored reference later.
/// - `Info(ReplyPrevious)`: attempt both reply effects with the previous reference.
fn start_system(
  senders: process.Subject(socket.Sender(AppMessage)),
) -> beryl.Sockets {
  let assert Ok(channels) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: fn(info) {
        process.send(senders, info.self)
        #(Model(None, None), [])
      },
      update: fn(model: Model, event) {
        case event {
          Join(_, _, reference) -> Next(model, [AcceptJoin(reference, None)])
          Info(Barrier(done)) -> {
            process.send(done, Nil)
            Next(model, [])
          }
          Message(_topic, "double", _payload, Some(reference)) ->
            Next(model, [
              ReplyOk(reference, json.object([#("n", json.int(1))])),
              ReplyOk(reference, json.object([#("n", json.int(2))])),
            ])
          Message(_topic, "stash", _payload, Some(reference)) ->
            Next(Model(Some(reference), model.stashed), [])
          Info(DiscardStashed) ->
            Next(model, socket.discard_reply(model.stashed))
          Info(DiscardPrevious) ->
            Next(model, socket.discard_reply(model.previous))
          Info(ReplyStashed) ->
            case model.stashed {
              Some(reference) ->
                Next(model, [
                  ReplyOk(reference, json.object([#("late", json.bool(True))])),
                ])
              None -> Next(model, [])
            }
          Info(ReplyPrevious) ->
            case model.previous {
              Some(reference) ->
                Next(model, [
                  ReplyOk(reference, json.string("stale ok")),
                  ReplyError(reference, json.string("stale error")),
                ])
              None -> Next(model, [])
            }
          Message(..) | socket.Binary(..) | socket.Closed(..) -> Next(model, [])
        }
      },
    )
  channels
}

fn start() -> #(beryl.Sockets, process.Subject(socket.Sender(AppMessage))) {
  let senders = process.new_subject()
  #(start_system(senders), senders)
}

pub fn optional_reply_helpers_ignore_absent_references_test() -> Nil {
  socket.reply_error(None, json.string("error")) |> should.equal([])
  socket.discard_reply(None) |> should.equal([])
}

pub fn optional_reply_helpers_preserve_exact_reference_test() -> Nil {
  let reference =
    socket.make_reply_reference(
      topic: "room:a",
      join_reference: Some("jr-1"),
      message_reference: Some("r-2"),
    )
  let payload = json.object([#("reason", json.string("denied"))])

  socket.reply_error(Some(reference), payload)
  |> should.equal([ReplyError(reference, payload)])
  socket.discard_reply(Some(reference))
  |> should.equal([socket.DiscardReply(reference)])
}

pub fn message_ref_is_single_use_test() -> Nil {
  let #(channels, _senders) = start()
  let frames = app_test_helper.connect(channels, "s1")
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _join_reply = app_test_helper.recv(frames)

  app_test_helper.push(channels, "s1", "room:a", "double", "r-2")

  // Only the first ReplyOk reaches the wire; the second is dropped because
  // the reference was already answered.
  let reply = app_test_helper.recv(frames)
  reply |> string.contains("phx_reply") |> should.be_true
  reply |> string.contains("r-2") |> should.be_true
  reply |> string.contains("\"n\":1") |> should.be_true
  app_test_helper.recv_none(frames)
}

pub fn deferred_reply_from_info_is_delivered_test() -> Nil {
  let #(channels, senders) = start()
  let frames = app_test_helper.connect(channels, "s1")
  let assert Ok(sender) = process.receive(senders, 500)
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _join_reply = app_test_helper.recv(frames)

  // Stash the reference without replying; the topic stays open.
  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")
  app_test_helper.recv_none(frames)

  // A later turn answers the stored reference — still valid.
  let assert Ok(_) = socket.notify(sender, ReplyStashed)
  let reply = app_test_helper.recv(frames)
  reply |> string.contains("phx_reply") |> should.be_true
  reply |> string.contains("r-2") |> should.be_true
  reply |> string.contains("\"late\":true") |> should.be_true
}

pub fn duplicate_outstanding_ref_is_rejected_then_reusable_test() -> Nil {
  let senders = process.new_subject()
  let channels = start_system(senders)
  let frames = app_test_helper.connect(channels, "s1")
  let assert Ok(sender) = process.receive(senders, 500)
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _join_reply = app_test_helper.recv(frames)

  // The first request stays outstanding. An explicit join_ref on the second
  // frame is the same effective key as the first frame's omitted join_ref.
  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")
  app_test_helper.route(
    channels,
    "s1",
    "[\"jr-1\",\"r-2\",\"room:a\",\"stash\",{}]",
  )
  let duplicate = app_test_helper.recv(frames)
  duplicate |> string.contains("\"status\":\"error\"") |> should.be_true
  duplicate |> string.contains("duplicate_ref") |> should.be_true

  // Completing the original request frees the key.
  let assert Ok(_) = socket.notify(sender, ReplyStashed)
  let first_reply = app_test_helper.recv(frames)
  first_reply |> string.contains("\"status\":\"ok\"") |> should.be_true

  // The same effective key can be used again after completion.
  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")
  app_test_helper.recv_none(frames)
  let assert Ok(_) = socket.notify(sender, ReplyStashed)
  let reused_reply = app_test_helper.recv(frames)
  reused_reply |> string.contains("\"status\":\"ok\"") |> should.be_true
  reused_reply |> string.contains("\"late\":true") |> should.be_true
}

pub fn completed_reply_ref_cannot_consume_reused_wire_key_test() -> Nil {
  let #(channels, senders) = start()
  let frames = app_test_helper.connect(channels, "s1")
  let assert Ok(sender) = process.receive(senders, 500)
  app_test_helper.join_ok(channels, frames, "s1", "room:a", "jr-1", "r-1")

  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")
  app_test_helper.recv_none(frames)
  let assert Ok(_) = socket.notify(sender, ReplyStashed)
  app_test_helper.recv(frames)
  |> string.contains("\"status\":\"ok\"")
  |> should.be_true

  // Keep the completed handle alongside a new handle with identical wire fields.
  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")
  app_test_helper.recv_none(frames)
  assert_current_ref_survives_stale_replies(channels, sender, frames)
}

pub fn discarded_reply_ref_cannot_consume_reused_wire_key_test() -> Nil {
  let #(channels, senders) = start()
  let frames = app_test_helper.connect(channels, "s1")
  let assert Ok(sender) = process.receive(senders, 500)
  app_test_helper.join_ok(channels, frames, "s1", "room:a", "jr-1", "r-1")

  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")
  app_test_helper.recv_none(frames)
  let assert Ok(_) = socket.notify(sender, DiscardStashed)
  wait_for_barrier(sender)
  app_test_helper.recv_none(frames)

  // A discarded key is reusable, but the old capability cannot consume it.
  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")
  app_test_helper.recv_none(frames)
  let assert Ok(_) = socket.notify(sender, DiscardPrevious)
  wait_for_barrier(sender)
  app_test_helper.recv_none(frames)

  app_test_helper.route(
    channels,
    "s1",
    "[\"jr-1\",\"r-2\",\"room:a\",\"stash\",{}]",
  )
  let duplicate = app_test_helper.recv(frames)
  duplicate |> string.contains("duplicate_ref") |> should.be_true

  let assert Ok(_) = socket.notify(sender, ReplyStashed)
  app_test_helper.recv(frames)
  |> should.equal(
    "[\"jr-1\",\"r-2\",\"room:a\",\"phx_reply\","
    <> "{\"status\":\"ok\",\"response\":{\"late\":true}}]",
  )
}

fn wait_for_barrier(sender: socket.Sender(AppMessage)) -> Nil {
  let done = process.new_subject()
  let assert Ok(_) = socket.notify(sender, Barrier(done))
  process.receive(done, 1000) |> should.equal(Ok(Nil))
}

pub fn closed_reply_ref_cannot_consume_rejoined_wire_key_test() -> Nil {
  let #(channels, senders) = start()
  let frames = app_test_helper.connect(channels, "s1")
  let assert Ok(sender) = process.receive(senders, 500)
  app_test_helper.join_ok(channels, frames, "s1", "room:a", "jr-1", "r-1")

  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")
  app_test_helper.route(
    channels,
    "s1",
    "[\"jr-1\",\"r-3\",\"room:a\",\"phx_leave\",{}]",
  )
  let _leave_reply = app_test_helper.recv(frames)
  app_test_helper.recv(frames)
  |> string.contains("phx_close")
  |> should.be_true

  // Reuse the join ref as well as the message ref from the closed instance.
  app_test_helper.join_ok(channels, frames, "s1", "room:a", "jr-1", "r-1")
  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")
  app_test_helper.recv_none(frames)
  assert_current_ref_survives_stale_replies(channels, sender, frames)
}

fn assert_current_ref_survives_stale_replies(
  channels: beryl.Sockets,
  sender: socket.Sender(AppMessage),
  frames: process.Subject(String),
) -> Nil {
  let assert Ok(_) = socket.notify(sender, ReplyPrevious)
  app_test_helper.recv_none(frames)

  // Rejecting the stale effects must leave the new request outstanding.
  app_test_helper.route(
    channels,
    "s1",
    "[\"jr-1\",\"r-2\",\"room:a\",\"stash\",{}]",
  )
  let duplicate = app_test_helper.recv(frames)
  duplicate |> string.contains("\"status\":\"error\"") |> should.be_true
  duplicate |> string.contains("duplicate_ref") |> should.be_true

  let assert Ok(_) = socket.notify(sender, ReplyStashed)
  app_test_helper.recv(frames)
  |> should.equal(
    "[\"jr-1\",\"r-2\",\"room:a\",\"phx_reply\","
    <> "{\"status\":\"ok\",\"response\":{\"late\":true}}]",
  )
  let assert Ok(_) = socket.notify(sender, ReplyStashed)
  app_test_helper.recv_none(frames)
}

pub fn reply_after_topic_close_is_dropped_test() -> Nil {
  let #(channels, senders) = start()
  let frames = app_test_helper.connect(channels, "s1")
  let assert Ok(sender) = process.receive(senders, 500)
  app_test_helper.join_ok(channels, frames, "s1", "room:a", "jr-1", "r-1")
  app_test_helper.join_ok(channels, frames, "s1", "room:b", "jr-1", "r-1")

  // Both topics have the same wire refs but hold independent queue credit.
  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")
  app_test_helper.push(channels, "s1", "room:b", "stash", "r-2")

  // Leave the topic: reply to the leave ref, then the terminal close frame.
  app_test_helper.route(
    channels,
    "s1",
    "[\"jr-1\",\"r-3\",\"room:a\",\"phx_leave\",{}]",
  )
  let _leave_reply = app_test_helper.recv(frames)
  let close_frame = app_test_helper.recv(frames)
  close_frame |> string.contains("phx_close") |> should.be_true

  // Closing room:a invalidates only its reference and releases only its credit.
  let assert Ok(_) = socket.notify(sender, ReplyPrevious)
  app_test_helper.recv_none(frames)
  await_queue_items(sender, 1)
  let assert Ok(_) = socket.notify(sender, ReplyStashed)
  app_test_helper.recv(frames)
  |> should.equal(
    "[\"jr-1\",\"r-2\",\"room:b\",\"phx_reply\","
    <> "{\"status\":\"ok\",\"response\":{\"late\":true}}]",
  )
  await_queue_items(sender, 0)
}

fn await_queue_items(sender: socket.Sender(AppMessage), expected: Int) -> Nil {
  test_helper.wait_until(
    fn() {
      let assert Ok(occupancy) = socket.queue_snapshot(sender)
      occupancy.items == expected
    },
    1000,
    5,
  )
}

pub fn reply_after_rejoin_is_dropped_test() -> Nil {
  let #(channels, senders) = start()
  let frames = app_test_helper.connect(channels, "s1")
  let assert Ok(sender) = process.receive(senders, 500)
  app_test_helper.join(channels, "s1", "room:a", "jr-1", "r-1")
  let _join_reply = app_test_helper.recv(frames)

  app_test_helper.push(channels, "s1", "room:a", "stash", "r-2")

  // Leave and rejoin the same topic under a fresh join_ref.
  app_test_helper.route(
    channels,
    "s1",
    "[\"jr-1\",\"r-3\",\"room:a\",\"phx_leave\",{}]",
  )
  let _leave_reply = app_test_helper.recv(frames)
  let _close_frame = app_test_helper.recv(frames)
  app_test_helper.join(channels, "s1", "room:a", "jr-2", "r-4")
  let rejoin_reply = app_test_helper.recv(frames)
  rejoin_reply |> string.contains("\"status\":\"ok\"") |> should.be_true

  // The socket is joined again, but the reference stashed under the previous
  // instance is stale: replying with it is dropped, not delivered against
  // the new join.
  let assert Ok(_) = socket.notify(sender, ReplyStashed)
  app_test_helper.recv_none(frames)
}
