import beryl
import beryl/channel
import beryl/presence
import beryl/wire
import gleam/otp/static_supervisor
import live_poll/channel_handler
import live_poll/server
import live_poll/store
import live_poll/timer

pub fn main() -> Nil {
  // Store, timer, and Ewe stay unsupervised here; step_05 moves all five
  // children into one RestForOne supervision tree.
  let assert Ok(polls) = store.start()
  let assert Ok(clock) = timer.start()
  let #(presence_handle, presence_specification) =
    presence.supervised(presence.default_config("node1"))
  // #region child-spec
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_presence_handle(presence_handle)

  let assert Ok(#(sockets, beryl_specification)) =
    channel.supervised(
      config,
      handlers: channel_handler.handlers(polls, clock, 60_000),
    )
  // #endregion child-spec

  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.add(presence_specification)
    |> static_supervisor.add(beryl_specification)
    |> static_supervisor.start()

  server.listen(
    sockets,
    "Step 04 - timers and multiple channels",
    8104,
    server.HealthEndpointDisabled,
    server.Full,
  )
}
