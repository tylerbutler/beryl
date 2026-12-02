//// Core lifecycle contract for app-side dispatch systems (ADR 0002 phase 2,
//// task 1): eager config validation shared by `start` and `supervised`,
//// a stable non-generic handle usable before startup, name-backed pre-start
//// admission/dispatch that degrades to no-ops rather than crashing, and
//// idempotent `stop`.

import app_test_helper
import beryl
import beryl/overload
import beryl/topic
import beryl/transport
import beryl/wire
import beryl/wire/codec
import beryl_protocol as protocol
import gleam/erlang/process
import gleam/list
import gleam/otp/static_supervisor
import gleam/string
import gleeunit/should
import test_helper

// A control character (U+0001) that topic-pattern validation rejects.
const control_char = "\u{0001}"

// ── validate_config ─────────────────────────────────────────────────────────

pub fn validate_config_accepts_default_test() -> Nil {
  beryl.config(wire.phoenix_codec())
  |> beryl.validate_config
  |> should.equal(Ok(Nil))
}

pub fn validate_config_rejects_low_heartbeat_test() -> Nil {
  beryl.config(wire.phoenix_codec())
  |> beryl.with_heartbeat(timeout_milliseconds: 1)
  |> beryl.validate_config
  |> should.equal(Error(beryl.HeartbeatTimeoutTooLow(2)))
}

pub fn connection_ceiling_validation_boundaries_test() -> Nil {
  list.each(
    [
      #(beryl.with_max_connections_per_ip, beryl.PerIpConnections),
      #(beryl.with_max_connections, beryl.TotalConnections),
    ],
    fn(entry) {
      let #(builder, limit) = entry
      assert_invalid_config(
        builder(beryl.config(wire.phoenix_codec()), -1),
        beryl.NegativeConnectionLimit(limit, -1),
      )
      list.each([0, 1], fn(value) {
        builder(beryl.config(wire.phoenix_codec()), value)
        |> beryl.validate_config
        |> should.equal(Ok(Nil))
      })
    },
  )
}

pub fn translated_protocol_limit_validation_boundaries_test() -> Nil {
  list.each(
    [
      #(
        beryl.with_max_topic_length,
        protocol.MaxTopicBytes,
        9_007_199_254_740_991,
      ),
      #(
        beryl.with_max_event_length,
        protocol.MaxEventBytes,
        9_007_199_254_740_991,
      ),
      #(
        beryl.with_max_joined_topics_per_socket,
        protocol.MaxChannels,
        9_007_199_254_740_991,
      ),
      #(with_pending_limit, protocol.MaxPending, 9_007_199_254_740_991),
      #(
        beryl.with_heartbeat,
        protocol.HeartbeatTimeoutMilliseconds,
        9_007_199_254_740_990,
      ),
    ],
    fn(entry) {
      let #(builder, limit, maximum) = entry
      let config = beryl.config(wire.phoenix_codec())
      builder(config, maximum)
      |> beryl.validate_config
      |> should.equal(Ok(Nil))
      assert_invalid_config(
        builder(config, maximum + 1),
        beryl.InvalidProtocolConfig(protocol.InvalidConfig(limit, maximum + 1)),
      )
    },
  )
  beryl.config(wire.phoenix_codec())
  |> beryl.with_heartbeat(timeout_milliseconds: 2)
  |> beryl.with_max_topic_length(0)
  |> beryl.with_max_event_length(0)
  |> beryl.validate_config
  |> should.equal(Ok(Nil))
}

fn with_pending_limit(config: beryl.Config, items: Int) -> beryl.Config {
  let assert Ok(limits) = overload.limits(items: items, bytes: 8_388_608)
  beryl.with_socket_queue_limits(config, limits)
}

fn assert_invalid_config(
  config: beryl.Config,
  expected: beryl.ConfigError,
) -> Nil {
  beryl.validate_config(config) |> should.equal(Error(expected))
  let assert Error(error) =
    beryl.supervised(
      config,
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  error |> should.equal(expected)
}

pub fn validation_preserves_documented_non_positive_settings_test() -> Nil {
  beryl.config(wire.phoenix_codec())
  |> beryl.with_frame_rate(per_second: -1, burst: -1)
  |> beryl.with_message_rate(per_second: -1, burst: -1)
  |> beryl.with_join_rate(per_second: -1, burst: -1)
  |> beryl.with_channel_rate(per_second: -1, burst: -1)
  |> beryl.with_connection_rate_per_ip(per_second: -1, burst: -1)
  |> beryl.with_topic_rate(pattern: "room:*", per_second: -1, burst: -1)
  |> beryl.with_channel_rate_max_keys_per_socket(-1)
  |> beryl.with_max_inbound_frame_bytes(-1)
  |> beryl.with_max_joined_topics_per_socket(-1)
  |> beryl.validate_config
  |> should.equal(Ok(Nil))
}

pub fn valid_protocol_limits_still_admit_and_dispatch_a_socket_test() -> Nil {
  use <- test_helper.with_isolated_caller(5000)
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_max_connections(1)
    |> beryl.with_max_connections_per_ip(1)
    |> beryl.with_max_topic_length(9_007_199_254_740_991)
    |> beryl.with_max_event_length(9_007_199_254_740_991)
    |> beryl.with_max_joined_topics_per_socket(9_007_199_254_740_991)
  let assert Ok(sockets) =
    app_test_helper.start_app(
      config,
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )
  let assert Ok(permit) =
    transport.acquire_connection_slot(sockets, "192.0.2.1")
  transport.bind_connection_slot(permit) |> should.equal(Ok(Nil))
  let frames = app_test_helper.connect(sockets, "valid-limits")
  app_test_helper.join_ok(
    sockets,
    frames,
    "valid-limits",
    "room:a",
    "join-1",
    "ref-1",
  )
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  app_test_helper.recv(frames)
  |> string.contains("\"phx_close\"")
  |> should.be_true
  transport.release_connection_slot(permit)
}

pub fn validate_config_accepts_max_rate_test() -> Nil {
  beryl.config(wire.phoenix_codec())
  |> beryl.with_message_rate(per_second: 1_000_000_000, burst: 1)
  |> beryl.validate_config
  |> should.equal(Ok(Nil))
}

pub fn validate_config_rejects_rate_rounding_to_zero_test() -> Nil {
  beryl.config(wire.phoenix_codec())
  |> beryl.with_message_rate(per_second: 1_000_000_001, burst: 1)
  |> beryl.validate_config
  |> should.equal(Error(beryl.RateLimitTooHigh(1_000_000_000)))
}

pub fn frame_rate_burst_boundaries_test() -> Nil {
  assert_burst_boundaries(beryl.with_frame_rate)
}

pub fn message_rate_burst_boundaries_test() -> Nil {
  assert_burst_boundaries(beryl.with_message_rate)
}

pub fn join_rate_burst_boundaries_test() -> Nil {
  assert_burst_boundaries(beryl.with_join_rate)
}

pub fn channel_rate_burst_boundaries_test() -> Nil {
  assert_burst_boundaries(beryl.with_channel_rate)
}

pub fn connection_rate_per_ip_burst_boundaries_test() -> Nil {
  assert_burst_boundaries(beryl.with_connection_rate_per_ip)
}

pub fn topic_rate_burst_boundaries_test() -> Nil {
  assert_burst_boundaries(fn(config, rate, burst) {
    config
    |> beryl.with_topic_rate(pattern: "room:*", per_second: 1, burst: 1)
    |> beryl.with_topic_rate(pattern: "other:*", per_second: rate, burst: burst)
  })
}

fn assert_burst_boundaries(
  builder: fn(beryl.Config, Int, Int) -> beryl.Config,
) -> Nil {
  let config = beryl.config(wire.phoenix_codec())
  list.each([-100, -1], fn(burst) {
    let config = builder(config, 1, burst)
    config
    |> beryl.validate_config
    |> should.equal(Error(beryl.InvalidRateLimitBurst(burst)))

    let assert Error(error) =
      beryl.supervised(
        config,
        init: app_test_helper.accepting_init,
        update: app_test_helper.accepting_update,
      )
    error |> should.equal(beryl.InvalidRateLimitBurst(burst))
  })
  list.each([0, 1], fn(burst) {
    builder(config, 1, burst)
    |> beryl.validate_config
    |> should.equal(Ok(Nil))
  })
  list.each([0, -1], fn(rate) {
    builder(config, rate, -1)
    |> beryl.validate_config
    |> should.equal(Ok(Nil))
  })
}

pub fn validate_config_accepts_valid_topic_pattern_test() -> Nil {
  beryl.config(wire.phoenix_codec())
  |> beryl.with_topic_rate(pattern: "room:*", per_second: 5, burst: 10)
  |> beryl.validate_config
  |> should.equal(Ok(Nil))
}

pub fn validate_config_rejects_invalid_topic_pattern_test() -> Nil {
  let bad = "room:" <> control_char
  beryl.config(wire.phoenix_codec())
  |> beryl.with_topic_rate(pattern: bad, per_second: 5, burst: 10)
  |> beryl.validate_config
  |> should.equal(
    Error(beryl.InvalidTopicPattern(
      bad,
      topic.InvalidFormat("pattern contains control characters"),
    )),
  )
}

pub fn validate_config_rejects_empty_topic_pattern_test() -> Nil {
  beryl.config(wire.phoenix_codec())
  |> beryl.with_topic_rate(pattern: "", per_second: 5, burst: 10)
  |> beryl.validate_config
  |> should.equal(Error(beryl.InvalidTopicPattern("", topic.EmptyTopic)))
}

// ── start / supervised config validation parity ────────────────────────

pub fn start_rejects_invalid_config_test() -> Nil {
  app_test_helper.start_app(
    beryl.config(wire.phoenix_codec())
      |> beryl.with_heartbeat(timeout_milliseconds: 1),
    init: app_test_helper.accepting_init,
    update: app_test_helper.accepting_update,
  )
  |> should.equal(Error(beryl.HeartbeatTimeoutTooLow(2)))
}

pub fn validate_config_rejects_invalid_disabled_topic_pattern_test() -> Nil {
  let bad = "room:" <> control_char
  let result =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_topic_rate(pattern: bad, per_second: 0, burst: 0)
    |> beryl.validate_config

  case result {
    Error(beryl.InvalidTopicPattern(pattern, _reason)) ->
      pattern |> should.equal(bad)
    Ok(_) | Error(_) -> should.fail()
  }
}

pub fn child_spec_rejects_invalid_config_test() -> Nil {
  let result =
    beryl.supervised(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_topic_rate(
          pattern: "room:" <> control_char,
          per_second: 5,
          burst: 10,
        ),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  case result {
    Error(beryl.InvalidTopicPattern(_, _)) -> Nil
    Ok(_) | Error(_) -> should.fail()
  }
}

// ── supervised handle lifecycle ────────────────────────────────────────────

pub fn child_spec_handle_is_usable_before_and_after_start_test() -> Nil {
  let assert Ok(#(sockets, spec)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  // Before the owning supervisor starts, the runtime is not running: the
  // handle reports unavailability instead of pretending work was admitted.
  beryl.app_runtime_pid(sockets) |> should.be_error
  let assert Ok(message) =
    codec.decode_text(wire.phoenix_codec())(
      "[null,\"r-0\",\"room:a\",\"noop\",{}]",
    )
  transport.route_decoded(sockets, "s0", message)
  |> should.equal(Error(overload.Unavailable))

  // Start the application's own supervisor with the returned child spec.
  let assert Ok(_root) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(spec)
    |> static_supervisor.start()

  // The same handle is now backed by a live runtime and serves sockets.
  test_helper.wait_until(
    fn() {
      case beryl.app_runtime_pid(sockets) {
        Ok(_) -> True
        Error(Nil) -> False
      }
    },
    2000,
    10,
  )

  let frames = app_test_helper.connect(sockets, "s1")
  app_test_helper.join(sockets, "s1", "room:a", "jr-1", "r-1")
  app_test_helper.recv(frames)
  |> string.contains("\"status\":\"ok\"")
  |> should.be_true
}

// ── stop idempotence ───────────────────────────────────────────────────────

pub fn stop_is_idempotent_test() -> Nil {
  let assert Ok(sockets) =
    app_test_helper.start_app(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  let monitors = test_helper.monitor_count(process.self())
  let messages = test_helper.mailbox_length(process.self())
  beryl.stop(sockets) |> should.equal(Ok(Nil))
  test_helper.monitor_count(process.self()) |> should.equal(monitors)
  test_helper.mailbox_length(process.self()) |> should.equal(messages)
  // A second stop after the runtime is already down is safe and reports
  // NotRunning rather than crashing.
  beryl.stop(sockets) |> should.equal(Error(beryl.NotRunning))
  test_helper.monitor_count(process.self()) |> should.equal(monitors)
  test_helper.mailbox_length(process.self()) |> should.equal(messages)
}

pub fn stop_before_start_returns_not_running_test() -> Nil {
  let assert Ok(#(sockets, _spec)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec()),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  // The subtree was never started, so stop is a safe no-op.
  let monitors = test_helper.monitor_count(process.self())
  let messages = test_helper.mailbox_length(process.self())
  beryl.stop(sockets) |> should.equal(Error(beryl.NotRunning))
  test_helper.monitor_count(process.self()) |> should.equal(monitors)
  test_helper.mailbox_length(process.self()) |> should.equal(messages)
}

pub fn child_spec_admission_fails_before_start_test() -> Nil {
  let assert Ok(#(sockets, _spec)) =
    beryl.supervised(
      beryl.config(wire.phoenix_codec())
        |> beryl.with_max_connections_per_ip(1),
      init: app_test_helper.accepting_init,
      update: app_test_helper.accepting_update,
    )

  // The limiter is supervised inside the not-yet-started subtree, so
  // admission fails cleanly rather than panicking.
  transport.acquire_connection_slot(sockets, "1.2.3.4")
  |> should.be_error
}
