import beryl
import beryl/channel
import beryl/overload
import beryl/socket
import beryl/transport
import beryl/wire
import firmware_stream/stream
import gleam/erlang/process.{type Subject}
import gleam/option.{None}
import gleam/otp/static_supervisor
import gleam/string
import gleeunit/should
import unitest

pub fn main() -> Nil {
  unitest.main()
}

pub fn revoke_retries_a_full_worker_after_access_is_removed_test() -> Nil {
  let #(store, sockets, frames, release) = saturated_subscription()

  process.send(release, Nil)
  process.receive(frames, 2000)
  |> should.equal(Ok("[\"join\",\"join\",\"device:alpha\",\"phx_close\",{}]"))
  wait_for_subscriptions(store, [], 100)
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

pub fn exhausted_retries_report_unconfirmed_without_restoring_access_test() -> Nil {
  let #(store, sockets, frames, release) = saturated_subscription()
  wait_for_subscriptions(
    store,
    [
      stream.Subscription(
        "alpha",
        stream.Unconfirmed(overload.Overloaded(overload.WorkerQueue)),
      ),
    ],
    150,
  )
  process.send(release, Nil)
  stream.publish(store, "alpha", stream.Progress("completed", None))
  |> should.equal(Ok([]))
  process.receive(frames, 0) |> should.equal(Error(Nil))
  beryl.stop(sockets) |> should.equal(Ok(Nil))
}

fn saturated_subscription() -> #(
  stream.Stream,
  beryl.Sockets,
  Subject(String),
  Subject(Nil),
) {
  let assert Ok(store) = stream.start()
  let senders = process.new_subject()
  let entered = process.new_subject()
  let handler =
    channel.handler("device:alpha", fn(context) {
      let assert Ok(subscription) =
        stream.register(store, stream.fixture_user, "alpha", context.self)
      process.send(senders, context.self)
      channel.accept(Nil)
      |> channel.on_info(fn(_, info) {
        case info {
          stream.FirmwareProgress(stream.Progress("hold", _)) -> {
            let release = process.new_subject()
            process.send(entered, release)
            let assert Ok(Nil) = process.receive(release, 3000)
            channel.stay(Nil)
          }
          stream.FirmwareProgress(_) -> channel.stay(Nil)
          stream.RecheckAccess -> channel.close([])
        }
      })
      |> channel.on_terminate(fn(_, _) {
        stream.unregister(store, subscription)
        []
      })
    })
  let assert Ok(limits) = overload.limits(items: 2, bytes: 4096)
  let config =
    beryl.config(wire.phoenix_codec()) |> beryl.with_worker_queue_limits(limits)
  let assert Ok(#(sockets, specification)) =
    channel.supervised(config, handlers: [handler])
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()

  let frames = process.new_subject()
  let assert Ok(owner) = transport.runtime_pid(sockets)
  let assert Ok(Nil) =
    transport.admit_socket(
      sockets: sockets,
      owner: owner,
      socket_id: "fixture",
      send: fn(frame) {
        process.send(frames, frame)
        Ok(Nil)
      },
      send_binary: fn(_) { Ok(Nil) },
      codec: None,
      seed: socket.empty_seed(),
      close: fn() { Nil },
    )
  let assert Ok(join) =
    wire.decode_message("[\"join\",\"join\",\"device:alpha\",\"phx_join\",{}]")
  let assert Ok(Nil) = transport.route_decoded(sockets, "fixture", join)
  let assert Ok(reply) = process.receive(frames, 1000)
  string.contains(reply, "\"status\":\"ok\"") |> should.be_true()
  let assert Ok(sender) = process.receive(senders, 1000)

  stream.publish(store, "alpha", stream.Progress("hold", None))
  |> should.equal(Ok([Ok(Nil)]))
  let assert Ok(release) = process.receive(entered, 1000)
  stream.publish(store, "alpha", stream.Progress("queued", None))
  |> should.equal(Ok([Ok(Nil)]))

  stream.revoke(store, "alpha") |> should.equal(Ok([stream.Retrying]))
  stream.register(store, stream.fixture_user, "alpha", sender)
  |> should.equal(Error(stream.NotAuthorized))
  stream.publish(store, "alpha", stream.Progress("completed", None))
  |> should.equal(Ok([]))
  #(store, sockets, frames, release)
}

fn wait_for_subscriptions(
  store: stream.Stream,
  expected: List(stream.Subscription),
  attempts_left: Int,
) -> Nil {
  let actual = stream.subscriptions(store)
  case actual == Ok(expected) || attempts_left == 0 {
    True -> actual |> should.equal(Ok(expected))
    False -> {
      let tick = process.new_subject()
      let _ = process.send_after(tick, 10, Nil)
      let assert Ok(Nil) = process.receive(tick, 1000)
      wait_for_subscriptions(store, expected, attempts_left - 1)
    }
  }
}
