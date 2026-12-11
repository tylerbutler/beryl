import beryl
import beryl/channel
import beryl/presence
import beryl/wire
import ewe
import gleam/erlang/process
import gleam/otp/static_supervisor
import gleam/otp/supervision
import live_poll/channel_handler
import live_poll/server
import live_poll/store
import live_poll/timer

pub fn main() -> Nil {
  let #(presence_handle, presence_specification) =
    presence.supervised(presence.default_config("node1"))
  let #(polls, store_specification) = store.supervised()
  let #(clock, timer_specification) = timer.supervised()

  // #region config
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_presence_handle(presence_handle)
    // Close a socket that sends no heartbeat for 45 seconds.
    |> beryl.with_heartbeat(timeout_milliseconds: 45_000)
    // At most 500 connections to this system on this node, and 20 per client
    // IP address.
    |> beryl.with_max_connections(500)
    |> beryl.with_max_connections_per_ip(20)
    // Close a connection that sends a frame larger than 16 KiB.
    |> beryl.with_max_inbound_frame_bytes(16_384)
    // Rate limits: frames per connection at the transport, then decoded
    // messages and joins per socket in the runtime.
    |> beryl.with_frame_rate(per_second: 20, burst: 40)
    |> beryl.with_message_rate(per_second: 10, burst: 20)
    |> beryl.with_join_rate(per_second: 4, burst: 8)
    // A separate message rate for topics that match `poll:*`.
    |> beryl.with_topic_rate(pattern: "poll:*", per_second: 5, burst: 10)
  // #endregion config

  // #region child-spec
  // Checks the config and handlers. Nothing starts until the supervisor starts
  // each child specification in order.
  let assert Ok(#(sockets, beryl_specification)) =
    channel.supervised(
      config,
      handlers: channel_handler.handlers(polls, clock, 60_000),
    )

  let listener_specification =
    server.http_handler(sockets, server.HealthEndpointEnabled, server.Full)
    |> ewe.new
    |> ewe.listening(on: 8105)
    |> ewe.bind(to: "localhost")
    |> ewe.supervised
  // #endregion child-spec

  // #region supervise
  // Start dependencies before the children that call them. RestForOne restarts
  // downstream children whenever an upstream dependency restarts, and marking
  // beryl significant shuts down the listener too if `beryl.stop` is called.
  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.auto_shutdown(static_supervisor.AnySignificant)
    |> static_supervisor.add(presence_specification)
    |> static_supervisor.add(store_specification)
    |> static_supervisor.add(timer_specification)
    |> static_supervisor.add(
      beryl_specification |> supervision.significant(True),
    )
    |> static_supervisor.add(listener_specification)
    |> static_supervisor.start()
  // #endregion supervise

  server.announce("Step 05 - limits and supervision", 8105)
  process.sleep_forever()
}
