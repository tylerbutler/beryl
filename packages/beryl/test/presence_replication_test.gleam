import beryl/presence
import beryl/pubsub
import gleam/erlang/process
import gleam/erlang/reference
import gleam/json
import gleam/list
import gleeunit/should
import test_helper
import unitest

pub fn main() -> Nil {
  unitest.main()
}

// ── Helper ──────────────────────────────────────────────────────────

/// Create a unique PubSub scope per test to avoid cross-test interference
fn test_pubsub(name: String) -> pubsub.PubsubConfig {
  pubsub.config_with_scope("test_presence_repl_" <> name)
}

fn sync_pubsub(
  config: pubsub.PubsubConfig,
) -> pubsub.Pubsub(presence.SyncPayload) {
  let assert Ok(instance) = pubsub.start(config)
  instance
}

fn test_config(
  pubsub_instance: pubsub.PubsubConfig,
  replica: String,
  interval_ms: Int,
) -> presence.Config {
  presence.default_config(replica)
  |> presence.with_pubsub(pubsub_instance)
  |> presence.with_broadcast_interval(interval_ms)
}

// ── BroadcastTick sends state via PubSub ────────────────────────────

pub fn broadcast_tick_requests_state_test() -> Nil {
  let pubsub_instance = test_pubsub("bcast_tick")

  // Start presence with a short broadcast interval
  let config = test_config(pubsub_instance, "node1", 50)
  let assert Ok(tracker) = presence.start(config)
  let assert Ok(owner) = process.subject_owner(presence.subject(tracker))

  // Track an entry
  let assert Ok(_) =
    presence.track(
      tracker,
      "room:lobby",
      "user:1",
      "socket-1",
      json.string("meta"),
    )

  // Subscribe to the sync topic to observe broadcasts
  let subscriber = pubsub.subscriber(sync_pubsub(pubsub_instance))
  pubsub.join(subscriber, "beryl:presence:sync") |> should.equal(Ok(Nil))

  // Poll until a PubSub message arrives from the broadcast tick
  let selector =
    process.new_selector()
    |> pubsub.selecting(subscriber, fn(message) {
      message.topic == "beryl:presence:sync"
      && message.event == "presence_sync"
      && message.from == pubsub.FromPid(owner)
      && message.payload.version == 2
    })

  test_helper.wait_until(
    fn() {
      case process.selector_receive(from: selector, within: 0) {
        Ok(matches) -> matches
        Error(_) -> False
      }
    },
    2000,
    20,
  )

  // Clean up: leave to avoid polluting other tests
  pubsub.leave(subscriber, "beryl:presence:sync") |> should.equal(Ok(Nil))

  // Drain any remaining messages from the mailbox
  drain_sync(subscriber)
}

// ── Two presence actors converge via PubSub ─────────────────────────

pub fn two_replicas_converge_via_pubsub_test() -> Nil {
  let pubsub_instance = test_pubsub("converge_2")

  let config1 = test_config(pubsub_instance, "node1", 50)
  let config2 = test_config(pubsub_instance, "node2", 50)

  let assert Ok(tracker1) = presence.start(config1)
  let assert Ok(tracker2) = presence.start(config2)

  let assert Ok(_) =
    presence.track(tracker1, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) =
    presence.track(tracker2, "room:lobby", "user:2", "socket-2", json.null())

  // Wait for broadcast ticks to fire and replicate
  test_helper.wait_until(
    fn() { list.length(presence_entries(tracker1, "room:lobby")) == 2 },
    2000,
    20,
  )
  test_helper.wait_until(
    fn() { list.length(presence_entries(tracker2, "room:lobby")) == 2 },
    2000,
    20,
  )

  let entries1 = presence_entries(tracker1, "room:lobby")
  let entries2 = presence_entries(tracker2, "room:lobby")

  list.length(entries1) |> should.equal(2)
  list.length(entries2) |> should.equal(2)
}

// ── Self-broadcasts are ignored ─────────────────────────────────────

pub fn self_broadcast_ignored_test() -> Nil {
  let pubsub_instance = test_pubsub("self_bcast")

  let config = test_config(pubsub_instance, "node1", 50)
  let assert Ok(tracker) = presence.start(config)

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())

  // Wait for several broadcast ticks to ensure self-broadcast doesn't duplicate.
  // This is a negative test (verifying something does NOT happen), so a sleep
  // is the correct approach -- there's no condition to poll for.
  process.sleep(200)

  // Should still only have 1 entry (self-broadcast doesn't duplicate)
  let entries = presence_entries(tracker, "room:lobby")
  list.length(entries) |> should.equal(1)
}

// ── Receiving remote state triggers merge ───────────────────────────

pub fn remote_state_triggers_merge_via_pubsub_test() -> Nil {
  let pubsub_instance = test_pubsub("remote_merge")

  // Node1 with broadcasting disabled (manual control)
  let config1 =
    presence.default_config("node1")
    |> presence.with_pubsub(pubsub_instance)
    |> presence.with_broadcast_interval(-1)
  let assert Ok(tracker1) = presence.start(config1)

  // Node2 with broadcasting enabled
  let config2 = test_config(pubsub_instance, "node2", 50)
  let assert Ok(tracker2) = presence.start(config2)

  // Periodic requests from node2 include one reciprocal request, so node1
  // still receives updates even though its own periodic repair is disabled.
  let assert Ok(_) =
    presence.track(tracker2, "room:lobby", "user:2", "socket-2", json.null())

  // Wait for node2's broadcast to reach node1
  test_helper.wait_until(
    fn() { list.length(presence_entries(tracker1, "room:lobby")) == 1 },
    2000,
    20,
  )

  // Node1 should now see node2's entry via PubSub replication
  let entries = presence_entries(tracker1, "room:lobby")
  list.length(entries) |> should.equal(1)

  let assert [entry] = entries
  entry.key |> should.equal("user:2")
}

pub fn remote_merge_updates_read_model_count_test() -> Nil {
  let pubsub_instance = test_pubsub("remote_merge_count")

  let config1 =
    presence.default_config("node1")
    |> presence.with_pubsub(pubsub_instance)
    |> presence.with_broadcast_interval(0)
  let assert Ok(tracker1) = presence.start(config1)

  let config2 = test_config(pubsub_instance, "node2", 50)
  let assert Ok(tracker2) = presence.start(config2)

  presence_count(tracker1, "room:lobby") |> should.equal(0)

  let assert Ok(_) =
    presence.track(tracker2, "room:lobby", "user:2", "socket-2", json.null())

  // `count` is served from the read model too -- confirm the merge
  // republishes it, not just `list`.
  test_helper.wait_until(
    fn() { presence_count(tracker1, "room:lobby") == 1 },
    2000,
    20,
  )
  presence_count(tracker1, "room:lobby") |> should.equal(1)
}

// ── Multi-replica convergence ───────────────────────────────────────

pub fn three_replicas_converge_test() -> Nil {
  let pubsub_instance = test_pubsub("converge_3")

  let config1 = test_config(pubsub_instance, "node1", 50)
  let config2 = test_config(pubsub_instance, "node2", 50)
  let config3 = test_config(pubsub_instance, "node3", 50)

  let assert Ok(tracker1) = presence.start(config1)
  let assert Ok(tracker2) = presence.start(config2)
  let assert Ok(tracker3) = presence.start(config3)

  let assert Ok(_) =
    presence.track(tracker1, "room:lobby", "user:1", "socket-1", json.null())
  let assert Ok(_) =
    presence.track(tracker2, "room:lobby", "user:2", "socket-2", json.null())
  let assert Ok(_) =
    presence.track(tracker3, "room:lobby", "user:3", "socket-3", json.null())

  // Wait for convergence (all replicas see all 3 entries)
  test_helper.wait_until(
    fn() { list.length(presence_entries(tracker1, "room:lobby")) == 3 },
    2000,
    20,
  )
  test_helper.wait_until(
    fn() { list.length(presence_entries(tracker2, "room:lobby")) == 3 },
    2000,
    20,
  )
  test_helper.wait_until(
    fn() { list.length(presence_entries(tracker3, "room:lobby")) == 3 },
    2000,
    20,
  )

  let entries1 = presence_entries(tracker1, "room:lobby")
  let entries2 = presence_entries(tracker2, "room:lobby")
  let entries3 = presence_entries(tracker3, "room:lobby")

  list.length(entries1) |> should.equal(3)
  list.length(entries2) |> should.equal(3)
  list.length(entries3) |> should.equal(3)
}

// ── Start without PubSub still works ────────────────────────────────

pub fn presence_without_pubsub_still_works_test() -> Nil {
  let config = presence.default_config("standalone")
  let assert Ok(tracker) = presence.start(config)

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())

  let entries = presence_entries(tracker, "room:lobby")
  list.length(entries) |> should.equal(1)
}

// ── Untrack propagation via PubSub ───────────────────────────────────

pub fn untrack_propagates_via_pubsub_test() -> Nil {
  let pubsub_instance = test_pubsub("untrack_prop")

  let config1 = test_config(pubsub_instance, "node1", 50)
  let config2 = test_config(pubsub_instance, "node2", 50)

  let assert Ok(tracker1) = presence.start(config1)
  let assert Ok(tracker2) = presence.start(config2)

  // Track on node1
  let assert Ok(ref) =
    presence.track(tracker1, "room:lobby", "user:1", "socket-1", json.null())

  // Wait for convergence -- both should see the entry
  test_helper.wait_until(
    fn() { list.length(presence_entries(tracker2, "room:lobby")) == 1 },
    2000,
    20,
  )

  // Untrack on node1
  let assert Ok(_) = presence.untrack(tracker1, ref)

  // Wait for the untrack to propagate via next broadcast tick
  test_helper.wait_until(
    fn() { presence_entries(tracker2, "room:lobby") == [] },
    2000,
    20,
  )

  // Node2 should see the removal
  list.length(presence_entries(tracker2, "room:lobby")) |> should.equal(0)
}

pub fn untrack_all_reports_only_removed_local_entries_test() -> Nil {
  let pubsub_instance = test_pubsub("untrack_all_local_only")
  let leaves = process.new_subject()
  let config1 =
    test_config(pubsub_instance, "node1", 30)
    |> presence.with_on_diff(fn(diff) {
      case presence.diff_leaves(diff, "room:lobby") {
        [] -> Nil
        entries -> process.send(leaves, entries)
      }
    })
  let assert Ok(tracker1) = presence.start(config1)
  let assert Ok(tracker2) =
    presence.start(test_config(pubsub_instance, "node2", 30))

  let assert Ok(_) =
    presence.track(
      tracker2,
      "room:lobby",
      "user:remote",
      "shared-session",
      json.null(),
    )
  test_helper.wait_until(
    fn() { presence_count(tracker1, "room:lobby") == 1 },
    2000,
    20,
  )

  let assert Ok(_) = presence.untrack_all(tracker1, "shared-session")

  presence_count(tracker1, "room:lobby") |> should.equal(1)
  process.receive(leaves, 0) |> should.equal(Error(Nil))

  let assert Ok(_) =
    presence.track(
      tracker1,
      "room:lobby",
      "user:local",
      "shared-session",
      json.null(),
    )
  presence_count(tracker1, "room:lobby") |> should.equal(2)

  let assert Ok(_) = presence.untrack_all(tracker1, "shared-session")

  let assert [remaining] = presence_entries(tracker1, "room:lobby")
  remaining.key |> should.equal("user:remote")
  let assert Ok([left]) = process.receive(leaves, 1000)
  left.key |> should.equal("user:local")
  process.receive(leaves, 0) |> should.equal(Error(Nil))
}

// ── Resilience: malformed sync messages ──────────────────────────────
//
// A correctly typed handle prevents malformed payload construction, but
// independently started same-scope handles still have a caller obligation
// to use compatible types. The version check below is not a general decoder
// for arbitrary BEAM terms.

pub fn survives_unknown_envelope_version_test() -> Nil {
  let pubsub_instance = test_pubsub("malform_version")
  let config =
    presence.default_config("node1")
    |> presence.with_pubsub(pubsub_instance)
  let assert Ok(tracker) = presence.start(config)

  // Track an entry to prove the actor is alive
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "s1", json.null())
  list.length(presence_entries(tracker, "room:lobby"))
  |> should.equal(1)

  // Send a sync envelope with a version this node does not understand
  let other_handle = sync_pubsub(test_pubsub("malform_version"))
  let replies = process.new_subject()
  pubsub.broadcast(
    other_handle,
    "beryl:presence:sync",
    "presence_sync",
    presence.SyncPayload(
      version: 99,
      request: reference.new(),
      reply: replies,
      request_back: False,
    ),
  )
  |> should.equal(Ok(Nil))

  // A valid request on the same ingress confirms the earlier request was handled.
  let barrier = reference.new()
  pubsub.broadcast(
    other_handle,
    "beryl:presence:sync",
    "presence_sync",
    presence.SyncPayload(
      version: 2,
      request: barrier,
      reply: replies,
      request_back: False,
    ),
  )
  |> should.equal(Ok(Nil))
  let assert Ok(reply) = process.receive(replies, 1000)
  reply.request |> should.equal(barrier)

  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:2", "s2", json.null())
  list.length(presence_entries(tracker, "room:lobby"))
  |> should.equal(2)
  process.receive(replies, 0) |> should.equal(Error(Nil))
}

// ── Resilience: exception raised by a remote-merge callback ───────────

/// A valid remote sync can trigger an `on_diff` callback exception. The
/// callback boundary reports the failure, but the merge and publication
/// complete and the presence actor stays alive. This does not test protection
/// against a hostile distribution peer.
pub fn remote_callback_panic_is_reported_and_merge_is_published_test() -> Nil {
  use <- unitest.tag("serial")
  let pubsub_instance = test_pubsub("processing_crash")
  use selector <- test_helper.with_capture()

  let config1 =
    presence.default_config("node1")
    |> presence.with_pubsub(pubsub_instance)
    |> presence.with_on_diff(fn(diff) {
      case presence.diff_joins(diff, "room:poison") {
        [] -> Nil
        _ -> panic as "poisoned diff"
      }
    })
  let assert Ok(tracker1) = presence.start(config1)
  let assert Ok(owner_before) =
    process.subject_owner(presence.subject(tracker1))

  let assert Ok(_) =
    presence.track(
      tracker1,
      "room:lobby",
      "user:safe",
      "socket-safe",
      json.null(),
    )
  list.length(presence_entries(tracker1, "room:lobby")) |> should.equal(1)

  let config2 = test_config(pubsub_instance, "node2", 50)
  let assert Ok(tracker2) = presence.start(config2)
  let assert Ok(_) =
    presence.track(
      tracker2,
      "room:poison",
      "user:boom",
      "socket-boom",
      json.null(),
    )

  test_helper.receive_log(selector, "Presence on_diff callback failed", 10)
  |> should.be_ok
  test_helper.wait_until(
    fn() { presence_count(tracker1, "room:poison") == 1 },
    2000,
    10,
  )

  let assert Ok(_) =
    presence.track(
      tracker1,
      "room:lobby",
      "user:safe2",
      "socket-safe2",
      json.null(),
    )
  list.length(presence_entries(tracker1, "room:lobby")) |> should.equal(2)
  presence_count(tracker1, "room:poison") |> should.equal(1)
  process.subject_owner(presence.subject(tracker1))
  |> should.equal(Ok(owner_before))

  test_helper.stop_capture()
  // The serial lane reuses the caller: unlink each actor before killing it.
  test_helper.kill_presence(tracker1)
  test_helper.kill_presence(tracker2)
}

// ── Helper to drain stray messages ──────────────────────────────────

fn drain_sync(subscriber: pubsub.Subscriber(presence.SyncPayload)) -> Nil {
  let selector =
    process.new_selector()
    |> pubsub.selecting(subscriber, fn(message) { message })

  case process.selector_receive(from: selector, within: 10) {
    Ok(_) -> drain_sync(subscriber)
    Error(_) -> Nil
  }
}

// ── Restart safety: incarnation-unique replicas ───────────────────────

pub fn restarted_node_presences_replicate_to_peers_test() -> Nil {
  let pubsub_instance = test_pubsub("restart_join")
  let assert Ok(tracker1) =
    presence.start(test_config(pubsub_instance, "node1", 30))
  let assert Ok(tracker2) =
    presence.start(test_config(pubsub_instance, "node2", 30))

  // Seed replication both ways so node2's context covers node1's clocks.
  let assert Ok(_) =
    presence.track(
      tracker1,
      "room:lobby",
      "user:old",
      "socket-old",
      json.null(),
    )
  test_helper.wait_until(
    fn() { list.length(presence_entries(tracker2, "room:lobby")) == 1 },
    2000,
    10,
  )

  // Crash node1 and restart it under the same configured base name.
  test_helper.kill_presence(tracker1)
  let assert Ok(restarted_tracker1) =
    presence.start(test_config(pubsub_instance, "node1", 30))

  // A presence tracked by the restarted incarnation must become visible on
  // node2. Without incarnation-unique replicas, node2's causal context
  // already covered the reused clocks and silently dropped this join.
  let assert Ok(_) =
    presence.track(
      restarted_tracker1,
      "room:lobby",
      "user:new",
      "socket-new",
      json.null(),
    )
  test_helper.wait_until(
    fn() {
      presence_entries(tracker2, "room:lobby")
      |> list.any(fn(entry) { entry.key == "user:new" })
    },
    2000,
    10,
  )
  presence_entries(tracker2, "room:lobby")
  |> list.any(fn(entry) { entry.key == "user:new" })
  |> should.be_true
}

pub fn restart_prunes_previous_incarnations_ghosts_test() -> Nil {
  let pubsub_instance = test_pubsub("restart_ghosts")
  let assert Ok(tracker1) =
    presence.start(test_config(pubsub_instance, "node1", 30))
  let assert Ok(tracker2) =
    presence.start(test_config(pubsub_instance, "node2", 30))

  // node1 tracks a presence whose session dies with the node.
  let assert Ok(_) =
    presence.track(
      tracker1,
      "room:lobby",
      "user:ghost",
      "socket-dead",
      json.null(),
    )
  test_helper.wait_until(
    fn() { list.length(presence_entries(tracker2, "room:lobby")) == 1 },
    2000,
    10,
  )

  test_helper.kill_presence(tracker1)
  let assert Ok(restarted_tracker1) =
    presence.start(test_config(pubsub_instance, "node1", 30))
  // Give the new incarnation something to gossip so peers observe it.
  let assert Ok(_) =
    presence.track(
      restarted_tracker1,
      "room:lobby",
      "user:live",
      "socket-live",
      json.null(),
    )

  // The dead incarnation's entry disappears from the peer once it observes
  // the new incarnation, and it must not resurrect into the restarted node
  // via merges of the peer's state.
  test_helper.wait_until(
    fn() {
      let on_tracker2 =
        presence_entries(tracker2, "room:lobby")
        |> list.map(fn(entry) { entry.key })
      let on_restarted_tracker1 =
        presence_entries(restarted_tracker1, "room:lobby")
        |> list.map(fn(entry) { entry.key })
      on_tracker2 == ["user:live"] && on_restarted_tracker1 == ["user:live"]
    },
    3000,
    10,
  )
  presence_entries(tracker2, "room:lobby")
  |> list.map(fn(entry) { entry.key })
  |> should.equal(["user:live"])
  presence_entries(restarted_tracker1, "room:lobby")
  |> list.map(fn(entry) { entry.key })
  |> should.equal(["user:live"])
}

pub fn restart_prune_updates_read_model_count_test() -> Nil {
  let pubsub_instance = test_pubsub("restart_prune_count")
  let assert Ok(tracker1) =
    presence.start(test_config(pubsub_instance, "node1", 30))
  let assert Ok(tracker2) =
    presence.start(test_config(pubsub_instance, "node2", 30))

  let assert Ok(_) =
    presence.track(
      tracker1,
      "room:lobby",
      "user:ghost",
      "socket-dead",
      json.null(),
    )
  test_helper.wait_until(
    fn() { presence_count(tracker2, "room:lobby") == 1 },
    2000,
    10,
  )

  test_helper.kill_presence(tracker1)
  let assert Ok(restarted_tracker1) =
    presence.start(test_config(pubsub_instance, "node1", 30))
  let assert Ok(_) =
    presence.track(
      restarted_tracker1,
      "room:lobby",
      "user:live",
      "socket-live",
      json.null(),
    )

  // The pruned ghost must not inflate the peer's count once it converges
  // on the restarted incarnation.
  test_helper.wait_until(
    fn() {
      let identities =
        presence_entries(tracker2, "room:lobby")
        |> list.map(fn(entry) { #(entry.session_id, entry.key) })
      presence_count(tracker2, "room:lobby") == 1
      && identities == [#("socket-live", "user:live")]
    },
    3000,
    10,
  )
  presence_count(tracker2, "room:lobby") |> should.equal(1)
  presence_entries(tracker2, "room:lobby")
  |> list.map(fn(entry) { #(entry.session_id, entry.key) })
  |> should.equal([#("socket-live", "user:live")])
}

// ── Reads stay responsive while the actor mailbox is busy ────────────
//
// Both tests below hold the actor busy from *inside* a test-supplied
// `with_on_diff` callback rather than any production-only message or API:
// `on_diff` already runs synchronously on the actor process, before a local
// mutation publishes or replies, and after a remote merge publishes, so a
// callback that blocks is a legitimate (if deliberately slow) user of the
// existing public API. Synchronization uses subjects exclusively -- the
// test always waits on an `entered` signal sent from inside the callback
// before it reads or asserts anything, so there is no sleep-and-hope: the
// assertions run only once the actor is deterministically known to be
// parked inside the callback.

pub fn reads_stay_responsive_while_actor_mailbox_is_blocked_test() -> Nil {
  // Fires only for user:2's join, so tracking user:1 below completes and
  // publishes normally; only the second track call blocks the actor.
  let entered = process.new_subject()
  let config =
    presence.default_config("node1")
    |> presence.with_on_diff(fn(diff) {
      let joined_user2 =
        presence.diff_joins(diff, "room:lobby")
        |> list.any(fn(entry) { entry.key == "user:2" })
      case joined_user2 {
        False -> Nil
        True -> {
          let release = process.new_subject()
          process.send(entered, release)
          let assert Ok(_) = process.receive(release, 5000)
          Nil
        }
      }
    })
  let assert Ok(tracker) = presence.start(config)
  let assert Ok(owner_before) = process.subject_owner(presence.subject(tracker))
  let assert Ok(_) =
    presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())

  // Track user:2 from another process: this call blocks (behind on_diff)
  // until we release it below, so it must not run on the test process.
  let track_done = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(_) =
      presence.track(tracker, "room:lobby", "user:2", "socket-2", json.null())
    process.send(track_done, Nil)
  })

  // Deterministically wait until the actor is parked inside the blocked
  // callback for user:2's diff -- it is now busy in its message handler,
  // ahead of both that diff's read-model publish and its own reply.
  let assert Ok(release) = process.receive(entered, 1000)

  let unrelated_done = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(_) =
      presence.track(tracker, "room:other", "user:3", "socket-3", json.null())
    process.send(unrelated_done, Nil)
  })
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = presence.queue_snapshot(tracker)
      current.items == 2
    },
    1000,
    5,
  )

  // Reads must stay responsive, and still see the already-published
  // user:1 state, even though the actor's mailbox is busy handling the
  // still-blocked second track call.
  presence_count(tracker, "room:lobby") |> should.equal(1)
  list.length(presence_entries(tracker, "room:lobby"))
  |> should.equal(1)
  list.length(presence_metas(tracker, "room:lobby", "user:1"))
  |> should.equal(1)

  // The second track call genuinely has not returned yet: this is a
  // present-tense check on a fixed synchronization point, not a timing
  // race, since the actor cannot have replied while parked above.
  process.receive(track_done, 0) |> should.equal(Error(Nil))
  process.receive(unrelated_done, 0) |> should.equal(Error(Nil))
  presence_count(tracker, "room:other") |> should.equal(0)
  process.is_alive(owner_before) |> should.be_true

  // Release the callback and drain completion so it can't bleed into a
  // later test.
  process.send(release, Nil)
  let assert Ok(_) = process.receive(track_done, 1000)
  let assert Ok(Nil) = process.receive(unrelated_done, 1000)
  presence_count(tracker, "room:lobby") |> should.equal(2)
  presence_count(tracker, "room:other") |> should.equal(1)
  process.subject_owner(presence.subject(tracker))
  |> should.equal(Ok(owner_before))
}

pub fn remote_publication_precedes_callback_and_later_mutations_test() -> Nil {
  let pubsub_instance = test_pubsub("slow_remote_callback")
  let entered = process.new_subject()
  let receiver_config =
    presence.default_config("receiver")
    |> presence.with_pubsub(pubsub_instance)
    |> presence.with_broadcast_interval(0)
    |> presence.with_on_diff(fn(diff) {
      case presence.diff_joins(diff, "room:remote") {
        [] -> Nil
        _ -> {
          let release = process.new_subject()
          process.send(entered, release)
          let assert Ok(Nil) = process.receive(release, 5000)
          Nil
        }
      }
    })
  let assert Ok(receiver) = presence.start(receiver_config)
  let assert Ok(owner_before) =
    process.subject_owner(presence.subject(receiver))
  let assert Ok(source) =
    presence.start(test_config(pubsub_instance, "source", 30))

  let assert Ok(_) =
    presence.track(
      source,
      "room:remote",
      "user:remote",
      "socket-remote",
      json.null(),
    )
  let assert Ok(release) = process.receive(entered, 2000)

  let local_done = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(_) =
      presence.track(
        receiver,
        "room:local",
        "user:local",
        "socket-local",
        json.null(),
      )
    process.send(local_done, Nil)
  })
  test_helper.wait_until(
    fn() {
      let assert Ok(current) = presence.queue_snapshot(receiver)
      current.items == 1
    },
    1000,
    5,
  )

  presence_count(receiver, "room:remote") |> should.equal(1)
  presence_count(receiver, "room:local") |> should.equal(0)
  process.receive(local_done, 0) |> should.equal(Error(Nil))
  process.is_alive(owner_before) |> should.be_true

  process.send(release, Nil)
  let assert Ok(Nil) = process.receive(local_done, 1000)
  presence_count(receiver, "room:remote") |> should.equal(1)
  presence_count(receiver, "room:local") |> should.equal(1)
  process.subject_owner(presence.subject(receiver))
  |> should.equal(Ok(owner_before))
}

// ── track/untrack reply only after the read model is published ───────

pub fn actor_reply_is_ordered_after_read_model_publication_test() -> Nil {
  let entered = process.new_subject()
  let config =
    presence.default_config("node1")
    |> presence.with_on_diff(fn(_diff) {
      let release = process.new_subject()
      process.send(entered, release)
      let assert Ok(_) = process.receive(release, 5000)
      Nil
    })
  let assert Ok(tracker) = presence.start(config)

  // `track` blocks (behind on_diff) until released below, so it must run
  // on another process while the test drives the synchronization.
  let track_done = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(ref) =
      presence.track(tracker, "room:lobby", "user:1", "socket-1", json.null())
    process.send(track_done, ref)
  })

  // Deterministically wait until the actor is parked inside the blocked
  // callback -- it has not yet published the read model or replied.
  let assert Ok(release) = process.receive(entered, 1000)

  // While the callback is blocked, neither the publish nor the reply has
  // happened yet: the tracking call has not returned, and the read model
  // still reports the pre-track state.
  process.receive(track_done, 0) |> should.equal(Error(Nil))
  presence_count(tracker, "room:lobby") |> should.equal(0)

  // Release the callback so the actor finishes handling `Track`: publish
  // the read model, then reply.
  process.send(release, Nil)
  let assert Ok(_ref) = process.receive(track_done, 1000)

  // The moment `track` returns, its read-model snapshot is already
  // published -- this is a reply-ordering guarantee, not eventual
  // consistency, so no polling is needed here.
  presence_count(tracker, "room:lobby") |> should.equal(1)
}

fn presence_entries(
  tracker: presence.Presence,
  topic: String,
) -> List(presence.PresenceEntry) {
  let assert Ok(entries) = presence.list(tracker, topic)
  entries
}

fn presence_count(tracker: presence.Presence, topic: String) -> Int {
  let assert Ok(count) = presence.count(tracker, topic)
  count
}

fn presence_metas(
  tracker: presence.Presence,
  topic: String,
  key: String,
) -> List(#(String, json.Json)) {
  let assert Ok(metas) = presence.get_by_key(tracker, topic, key)
  metas
}
