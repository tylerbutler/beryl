import beryl
import beryl/channel
import beryl/wire
import live_poll/channel_handler
import live_poll/server
import live_poll/store
import live_poll/timer

pub fn main() -> Nil {
  let assert Ok(polls) = store.start()
  let assert Ok(clock) = timer.start()
  // #region config
  let config =
    beryl.config(wire.phoenix_codec())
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
  // Checks the config and handlers. Nothing starts until a supervisor starts
  // the child specification.
  let assert Ok(#(sockets, child_specification)) =
    channel.supervised(
      config,
      handlers: channel_handler.handlers(polls, clock, 60_000),
    )
  // #endregion child-spec
  server.run(
    sockets,
    child_specification,
    "Step 05 - runtime limits",
    8105,
    server.HealthEndpointEnabled,
    server.GuideChannelEnabled,
  )
}
