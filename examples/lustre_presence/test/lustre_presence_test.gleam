import beryl
import beryl/channel
import beryl/presence
import beryl/pubsub
import beryl/socket
import beryl/transport
import beryl/wire
import beryl/wire/codec
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http/request
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/otp/static_supervisor
import gleam/string
import gleeunit
import gleeunit/should
import lustre_presence/auth
import lustre_presence/dashboard

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn signed_session_authenticates_request_test() -> Nil {
  let secret = bit_array.from_string("test-secret")
  let assert Ok(user) = auth.find_user("ada")
  let cookie = auth.session_cookie(user, secret)
  let http_request =
    request.new()
    |> request.set_header("cookie", cookie)

  auth.authenticate_request(http_request, secret)
  |> should.equal(Ok(user))
}

pub fn tampered_session_is_rejected_test() -> Nil {
  let secret = bit_array.from_string("test-secret")
  let http_request =
    request.new()
    |> request.set_header("cookie", "beryl_session=not-a-valid-token")

  auth.authenticate_request(http_request, secret)
  |> should.equal(Error(Nil))
}

pub fn dashboard_join_requires_authenticated_metadata_test() -> Nil {
  use <- with_isolated_caller
  let #(channels, handle, supervisor) = start_system()

  let unauthenticated = connect(channels, "anonymous", [])
  join(channels, "anonymous")
  let rejected = receive_payload(unauthenticated, "phx_reply")
  decode.run(rejected, reply_decoder()) |> should.equal(Ok("error"))
  decode.run(rejected, decode.at(["response", "reason"], decode.string))
  |> should.equal(Ok("unauthorized"))
  presence.list(handle, "page:dashboard") |> should.equal(Ok([]))
  process.receive(unauthenticated, 0) |> should.equal(Error(Nil))

  let assert Ok(user) = auth.find_user("ada")
  let authenticated = connect(channels, "ada", auth.metadata(user))
  let reference = join_presence(channels, authenticated, "ada", user)
  string.is_empty(reference) |> should.be_false

  stop_system(channels, supervisor)
}

pub fn dashboard_tabs_receive_distinct_presence_refs_and_leave_diffs_test() -> Nil {
  use <- with_isolated_caller
  let #(channels, handle, supervisor) = start_system()
  let assert Ok(user) = auth.find_user("ada")
  let first = connect(channels, "tab-one", auth.metadata(user))
  let first_reference = join_presence(channels, first, "tab-one", user)
  let second = connect(channels, "tab-two", auth.metadata(user))
  join(channels, "tab-two")
  assert_join_reply(second, user)
  let second_reference = assert_diff(second, "joins", user)
  second_reference |> should.not_equal(first_reference)
  assert_diff(first, "joins", user) |> should.equal(second_reference)
  let snapshot = receive_payload(second, "presence_state")
  let assert Ok(metas) = decode.run(snapshot, metas_decoder(user.id))
  list.length(metas) |> should.equal(2)
  list.each(metas, fn(meta) {
    let #(name, avatar_url, reference) = meta
    name |> should.equal(user.name)
    avatar_url |> should.equal(user.avatar_url)
    list.contains([first_reference, second_reference], reference)
    |> should.be_true
  })

  route(
    channels,
    "tab-two",
    "[\"jr-1\",\"r-2\",\"page:dashboard\",\"phx_leave\",{}]",
  )
  receive_payload(second, "phx_reply")
  |> decode.run(reply_decoder())
  |> should.equal(Ok("ok"))
  let _left = receive_payload(second, "phx_close")
  assert_diff(first, "leaves", user) |> should.equal(second_reference)
  wait_until(
    fn() {
      case presence.list(handle, "page:dashboard") {
        Ok([entry]) -> entry.key == user.id
        Ok(_) | Error(_) -> False
      }
    },
    1000,
  )

  transport.socket_disconnected(channels, "tab-one")
  let _closed = receive_payload(first, "phx_close")
  wait_until(fn() { presence.list(handle, "page:dashboard") == Ok([]) }, 1000)
  process.receive(first, 0) |> should.equal(Error(Nil))
  process.receive(second, 0) |> should.equal(Error(Nil))
  stop_system(channels, supervisor)
}

fn start_system() -> #(beryl.Sockets, presence.Presence, process.Pid) {
  let #(handle, presence_specification) =
    presence.default_config("lustre_presence_test")
    |> presence.with_pubsub(pubsub.config_with_scope(
      "lustre_presence_test_sync",
    ))
    |> presence.supervised
  let assert Ok(#(channels, specification)) =
    channel.supervised(
      beryl.config(wire.phoenix_codec()) |> beryl.with_presence_handle(handle),
      handlers: [dashboard.channel()],
    )
  let assert Ok(supervisor) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.add(presence_specification)
    |> static_supervisor.add(specification)
    |> static_supervisor.start()
  #(channels, handle, supervisor.pid)
}

fn stop_system(channels: beryl.Sockets, supervisor: process.Pid) -> Nil {
  beryl.stop(channels) |> should.equal(Ok(Nil))
  let monitor = process.monitor(supervisor)
  process.unlink(supervisor)
  process.kill(supervisor)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down })
  |> process.selector_receive(1000)
  |> should.be_ok
  process.demonitor_process(monitor)
}

fn with_isolated_caller(action: fn() -> Nil) -> Nil {
  let completed = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      action()
      process.send(completed, Nil)
      process.sleep_forever()
    })
  let monitor = process.monitor(caller)
  let outcome =
    process.new_selector()
    |> process.select_map(completed, fn(_) { Ok(Nil) })
    |> process.select_specific_monitor(monitor, Error)
    |> process.selector_receive(5000)
  process.kill(caller)
  case outcome {
    Ok(Error(_)) -> Nil
    Ok(Ok(Nil)) | Error(Nil) -> {
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(down) { down })
      |> process.selector_receive(1000)
      |> should.be_ok
      Nil
    }
  }
  process.demonitor_process(monitor)
  case process.receive(completed, 0) {
    Ok(Nil) | Error(Nil) -> Nil
  }
  outcome |> should.equal(Ok(Ok(Nil)))
}

fn wait_until(check: fn() -> Bool, timeout_ms: Int) -> Nil {
  case check(), timeout_ms > 0 {
    True, _ -> Nil
    False, True -> {
      process.sleep(10)
      wait_until(check, timeout_ms - 10)
    }
    False, False -> should.be_true(False)
  }
}

fn connect(
  channels: beryl.Sockets,
  socket_id: String,
  metadata: List(#(String, String)),
) -> process.Subject(String) {
  let frames = process.new_subject()
  let assert Ok(owner) = transport.runtime_pid(channels)
  transport.admit_socket(
    sockets: channels,
    owner: owner,
    socket_id: socket_id,
    send: fn(frame) {
      process.send(frames, frame)
      Ok(Nil)
    },
    send_binary: fn(_) { Ok(Nil) },
    codec: None,
    seed: socket.ConnectSeed(path: "", query: [], headers: [], metadata:),
    close: fn() { Nil },
  )
  |> should.equal(Ok(Nil))
  frames
}

fn join(channels: beryl.Sockets, socket_id: String) -> Nil {
  route(
    channels,
    socket_id,
    "[\"jr-1\",\"r-1\",\"page:dashboard\",\"phx_join\",{}]",
  )
}

fn route(channels: beryl.Sockets, socket_id: String, frame: String) -> Nil {
  let assert Ok(decoded) =
    codec.decode_text(transport.active_codec(channels))(frame)
  transport.route_decoded(channels, socket_id, decoded)
  |> should.equal(Ok(Nil))
}

fn receive_payload(frames: process.Subject(String), event: String) -> Dynamic {
  let assert Ok(frame) = process.receive(frames, 1000)
  let decoder = {
    use topic <- decode.field(2, decode.string)
    use event <- decode.field(3, decode.string)
    use payload <- decode.field(4, decode.dynamic)
    decode.success(#(topic, event, payload))
  }
  let assert Ok(#(actual_topic, actual_event, payload)) =
    json.parse(frame, decoder)
  actual_topic |> should.equal("page:dashboard")
  actual_event |> should.equal(event)
  payload
}

fn reply_decoder() -> decode.Decoder(String) {
  use status <- decode.field("status", decode.string)
  decode.success(status)
}

fn assert_join_reply(frames: process.Subject(String), user: auth.User) -> Nil {
  let decoder = {
    use status <- decode.field("status", decode.string)
    use #(id, name) <- decode.field("response", {
      use id <- decode.field("user_id", decode.string)
      use name <- decode.field("name", decode.string)
      decode.success(#(id, name))
    })
    decode.success(#(status, id, name))
  }
  receive_payload(frames, "phx_reply")
  |> decode.run(decoder)
  |> should.equal(Ok(#("ok", user.id, user.name)))
}

fn metas_decoder(
  key: String,
) -> decode.Decoder(List(#(String, String, String))) {
  decode.at(
    [key, "metas"],
    decode.list({
      use name <- decode.field("name", decode.string)
      use avatar_url <- decode.field("avatar_url", decode.string)
      use reference <- decode.field("phx_ref", decode.string)
      decode.success(#(name, avatar_url, reference))
    }),
  )
}

fn assert_meta(payload: Dynamic, user: auth.User) -> String {
  let assert Ok([#(name, avatar_url, reference)]) =
    decode.run(payload, metas_decoder(user.id))
  name |> should.equal(user.name)
  avatar_url |> should.equal(user.avatar_url)
  string.is_empty(reference) |> should.be_false
  reference
}

fn assert_diff(
  frames: process.Subject(String),
  side: String,
  user: auth.User,
) -> String {
  let payload = receive_payload(frames, "presence_diff")
  let assert Ok(entries) =
    decode.run(payload, decode.at([side], decode.dynamic))
  assert_meta(entries, user)
}

fn join_presence(
  channels: beryl.Sockets,
  frames: process.Subject(String),
  socket_id: String,
  user: auth.User,
) -> String {
  join(channels, socket_id)
  assert_join_reply(frames, user)
  let reference = assert_diff(frames, "joins", user)
  assert_meta(receive_payload(frames, "presence_state"), user)
  |> should.equal(reference)
  reference
}
