//// Application-owned routes between the inspected browser and fixture debugger.
//// Adapted from LiveDebugger's Phoenix channel for a loopback fixture.
//// Copyright 2025 Software Mansion. Apache-2.0; see the example's LICENSE.

import beryl/channel
import beryl/overload
import beryl/pubsub
import beryl/socket
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option}
import gleam/otp/actor
import gleam/result
import gleam/string

pub opaque type Target {
  Target(socket_id: String, root_id: String)
}

const targets = [Target("browser-a", "root-a"), Target("browser-b", "root-b")]

const all_pushes = "client:*"

const all_receipts = "client:receive"

const window_initialized = "window-initialized"

type Push {
  Push(event: String, payload: Json)
}

pub opaque type Event {
  WindowInitialized(window_id: String, socket_id: String)
  OperatorPush(Push)
}

pub type Bus =
  pubsub.Pubsub(Event)

/// Start a fixed app scope, separate from beryl's wire-topic broadcast bus.
pub fn start_bus() -> Result(Bus, pubsub.PubsubError) {
  pubsub.start(pubsub.config_with_scope("live_debugger_browser"))
}

/// Find the fixture with this wire socket ID.
pub fn by_socket(socket_id: String) -> Result(Target, Nil) {
  list.find(targets, fn(target) { target.socket_id == socket_id })
}

/// Find the fixture with this operator root ID.
pub fn by_root(root_id: String) -> Result(Target, Nil) {
  list.find(targets, fn(target) { target.root_id == root_id })
}

fn receive_route(socket_id: String) -> String {
  "client:" <> socket_id <> ":receive"
}

/// Publish once to the chosen root, then send a global observation probe.
pub fn highlight(bus: Bus, target: Target) -> Result(Nil, pubsub.PubsubError) {
  let payload =
    json.object([
      #("attr", json.string("id")),
      #("val", json.string("fixture")),
      #("type", json.string("LiveView")),
      #("module", json.string("Fixture")),
      #("id_key", json.string("PID")),
      #("id_value", json.string(target.root_id)),
    ])
  use _ <- result.try(publish_push(
    bus,
    "client:" <> target.root_id,
    Push("highlight", payload),
  ))
  publish_push(
    bus,
    all_pushes,
    Push(
      "fixture-probe",
      json.object([#("root_id", json.string(target.root_id))]),
    ),
  )
}

fn publish_push(
  bus: Bus,
  route: String,
  push: Push,
) -> Result(Nil, pubsub.PubsubError) {
  pubsub.broadcast(bus, route, push.event, OperatorPush(push))
}

/// Register one wire topic per browser, independently of the PubSub routes.
pub fn handler(bus: Bus) -> channel.Handler {
  channel.handler("client:*", fn(context) {
    let target = fixture_target(context.parameters, context.seed.query)
    case target {
      Error(Nil) -> channel.reject(reason("invalid fixture route"))
      Ok(target) ->
        case start_relay(bus, target.root_id, context.self) {
          Error(error) -> {
            io.println_error(
              "Browser relay failed to start: " <> string.inspect(error),
            )
            channel.reject(reason("browser relay unavailable"))
          }
          Ok(_) ->
            channel.accept(target.socket_id)
            |> channel.on_decoded_message(
              decode: decode_window,
              handle: fn(socket_id, window, reply) {
                handle_window(bus, socket_id, window, reply)
              },
              on_error: fn(socket_id, _, reply) {
                channel.next(socket_id, [
                  channel.reply_error(reply, reason("invalid browser event")),
                ])
              },
            )
            |> channel.on_info(fn(socket_id, push: Push) {
              channel.next(socket_id, [channel.push(push.event, push.payload)])
            })
        }
    }
  })
}

fn fixture_target(
  parameters: List(String),
  query: List(#(String, String)),
) -> Result(Target, Nil) {
  case
    parameters,
    query_values(query, "socketID"),
    query_values(query, "rootSocketIDs[0]")
  {
    [joined_id], [socket_id], [root_id] if joined_id == socket_id -> {
      use target <- result.try(by_socket(socket_id))
      case target.root_id == root_id {
        True -> Ok(target)
        False -> Error(Nil)
      }
    }
    _, _, _ -> Error(Nil)
  }
}

fn query_values(query: List(#(String, String)), key: String) -> List(String) {
  list.filter_map(query, fn(pair) {
    case pair {
      #(name, value) if name == key -> Ok(value)
      _ -> Error(Nil)
    }
  })
}

type Window {
  Window(window_id: String, socket_id: String)
}

fn decode_window(event: String, payload: Dynamic) -> Result(Window, Nil) {
  case event == window_initialized {
    False -> Error(Nil)
    True -> {
      let decoder = {
        use window_id <- decode.field("window_id", decode.string)
        use socket_id <- decode.field("socket_id", decode.string)
        decode.success(Window(window_id, socket_id))
      }
      decode.run(payload, decoder) |> result.replace_error(Nil)
    }
  }
}

fn handle_window(
  bus: Bus,
  socket_id: String,
  window: Window,
  reply: Option(socket.ReplyReference),
) -> channel.Next(String) {
  let size = window.window_id |> bit_array.from_string |> bit_array.byte_size
  case window.socket_id == socket_id && size > 0 && size <= 64 {
    False ->
      channel.next(socket_id, [
        channel.reply_error(reply, reason("invalid window")),
      ])
    True -> {
      let event = WindowInitialized(window.window_id, socket_id)
      let dispatched = {
        use _ <- result.try(pubsub.broadcast(
          bus,
          receive_route(socket_id),
          window_initialized,
          event,
        ))
        pubsub.broadcast(bus, all_receipts, window_initialized, event)
      }
      case dispatched {
        Ok(Nil) -> channel.next(socket_id, [channel.discard_reply(reply)])
        Error(error) -> {
          io.println_error(pubsub.describe_error(error))
          channel.next(socket_id, [
            channel.reply_error(reply, reason("debugger routes unavailable")),
          ])
        }
      }
    }
  }
}

fn reason(message: String) -> Json {
  json.object([#("reason", json.string(message))])
}

type RelayMessage {
  PushReceived(pubsub.Message(Event))
  ChannelDown
}

fn start_relay(
  bus: Bus,
  root_id: String,
  sender: channel.Sender(Push),
) -> Result(actor.Started(Nil), actor.StartError) {
  let worker = process.self()
  actor.new_with_initialiser(1000, fn(_) {
    let monitor = process.monitor(worker)
    let subscriber = pubsub.subscriber(bus)
    use _ <- result.try(
      join_routes(subscriber, [all_pushes, "client:" <> root_id]),
    )
    let selector =
      process.new_selector()
      |> pubsub.selecting(subscriber, PushReceived)
      |> process.select_specific_monitor(monitor, fn(_) { ChannelDown })
    Ok(actor.initialised(sender) |> actor.selecting(selector))
  })
  |> actor.on_message(relay_message)
  |> actor.start
}

fn relay_message(
  sender: channel.Sender(Push),
  message: RelayMessage,
) -> actor.Next(channel.Sender(Push), RelayMessage) {
  case message {
    ChannelDown -> actor.stop()
    PushReceived(pubsub.Message(payload: OperatorPush(push), ..)) -> {
      case channel.notify(sender, push) {
        Ok(Nil) -> actor.continue(sender)
        Error(overload.Closed) -> actor.stop()
        Error(error) -> {
          io.println_error(
            "Browser push not admitted: " <> overload.describe(error),
          )
          actor.continue(sender)
        }
      }
    }
    PushReceived(pubsub.Message(payload: WindowInitialized(..), ..)) -> {
      io.println_error("Window event on an operator route")
      actor.continue(sender)
    }
  }
}

fn join_routes(
  subscriber: pubsub.Subscriber(Event),
  routes: List(String),
) -> Result(Nil, String) {
  list.try_each(routes, fn(route) {
    pubsub.join(subscriber, route) |> result.map_error(pubsub.describe_error)
  })
}

pub opaque type Debugger {
  Debugger(Subject(DebuggerMessage))
}

type DebuggerMessage {
  WindowReceived(pubsub.Message(Event))
  ReadReceipts(Subject(Json))
}

type Receipt {
  Receipt(window_id: String, count: Int)
}

type Receipts =
  Dict(#(String, String), Receipt)

/// Start the fixture debugger. Its mailbox receives both kinds of receipt.
pub fn start_debugger(bus: Bus) -> Result(Debugger, actor.StartError) {
  actor.new_with_initialiser(1000, fn(subject) {
    let subscriber = pubsub.subscriber(bus)
    let routes = [
      all_receipts,
      ..list.map(targets, fn(target) { receive_route(target.socket_id) })
    ]
    use _ <- result.try(join_routes(subscriber, routes))
    let selector =
      process.new_selector()
      |> process.select(subject)
      |> pubsub.selecting(subscriber, WindowReceived)
    Ok(
      actor.initialised(dict.new())
      |> actor.selecting(selector)
      |> actor.returning(Debugger(subject)),
    )
  })
  |> actor.on_message(debugger_message)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

/// Return what the debugger processed, not what the publisher enqueued.
pub fn receipts(bus: Bus, debugger: Debugger) -> Result(Json, String) {
  use _ <- result.try(
    pubsub.subscriber_count(bus, all_receipts)
    |> result.map_error(pubsub.describe_error),
  )
  let Debugger(subject) = debugger
  let completed = process.new_subject()
  // Own the timed reply outside the reusable HTTP connection's mailbox.
  let reader =
    process.spawn_unlinked(fn() {
      let reply = process.new_subject()
      process.send(subject, ReadReceipts(reply))
      process.send(
        completed,
        process.receive(reply, 1000)
          |> result.replace_error("Fixture debugger did not respond"),
      )
    })
  let monitor = process.monitor(reader)
  let reply =
    process.new_selector()
    |> process.select(completed)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error("Fixture receipt reader exited")
    })
    |> process.selector_receive_forever
  process.demonitor_process(monitor)
  reply
}

fn debugger_message(
  receipts: Receipts,
  message: DebuggerMessage,
) -> actor.Next(Receipts, DebuggerMessage) {
  case message {
    WindowReceived(pubsub.Message(
      topic:,
      payload: WindowInitialized(window_id, socket_id),
      ..,
    )) -> {
      let updated =
        dict.upsert(receipts, #(topic, socket_id), fn(previous) {
          case previous {
            option.None -> Receipt(window_id, 1)
            option.Some(receipt) -> Receipt(window_id, receipt.count + 1)
          }
        })
      actor.continue(updated)
    }
    WindowReceived(pubsub.Message(payload: OperatorPush(_), ..)) -> {
      io.println_error("Operator push on a debugger receipt route")
      actor.continue(receipts)
    }
    ReadReceipts(reply) -> {
      process.send(reply, json.array(dict.to_list(receipts), encode_receipt))
      actor.continue(receipts)
    }
  }
}

fn encode_receipt(entry: #(#(String, String), Receipt)) -> Json {
  let #(#(route, socket_id), Receipt(window_id, count)) = entry
  json.object([
    #("route", json.string(route)),
    #("socket_id", json.string(socket_id)),
    #("window_id", json.string(window_id)),
    #("count", json.int(count)),
  ])
}
