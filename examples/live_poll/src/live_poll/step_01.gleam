import beryl
import beryl/wire
import live_poll/raw
import live_poll/server
import live_poll/store
import live_poll/timer

pub fn main() -> Nil {
  let assert Ok(polls) = store.start()
  let assert Ok(clock) = timer.start()
  // #region child-spec
  let assert Ok(#(sockets, child_specification)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec()),
      init: raw.init,
      // Build the update function from the poll stage, the shared store, the
      // timer, and the poll duration in milliseconds.
      update: raw.update(raw.ReadOnly, polls, clock, 60_000),
    )
  // #endregion child-spec
  server.run(
    sockets,
    child_specification,
    "Step 01 - raw joins and state",
    8101,
    server.HealthEndpointDisabled,
    server.GuideChannelDisabled,
  )
}
