import beryl
import beryl/snapshot
import beryl/transport/server
import beryl_ewe
import ewe
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/io

pub type HealthEndpoint {
  HealthEndpointEnabled
  HealthEndpointDisabled
}

pub type UiMode {
  ReadOnly
  Voting
  Presence
  Full
}

pub fn http_handler(
  sockets: beryl.Sockets,
  health_endpoint: HealthEndpoint,
  ui_mode: UiMode,
) -> fn(request.Request(ewe.Connection)) -> response.Response(ewe.Body) {
  let index_html = client_html(ui_mode)
  // #region upgrade
  fn(http_request) {
    use <- beryl_ewe.upgrade(
      http_request,
      sockets,
      server.default_config("/socket/websocket"),
    )
    route_http(sockets, http_request, health_endpoint, index_html)
  }
  // #endregion upgrade
}

pub fn listen(
  sockets: beryl.Sockets,
  title: String,
  port: Int,
  health_endpoint: HealthEndpoint,
  ui_mode: UiMode,
) -> Nil {
  let assert Ok(_) =
    http_handler(sockets, health_endpoint, ui_mode)
    |> ewe.new
    |> ewe.listening(on: port)
    |> ewe.bind(to: "localhost")
    |> ewe.start

  announce(title, port)
  process.sleep_forever()
}

pub fn announce(title: String, port: Int) -> Nil {
  io.println(title)
  io.println("Open http://localhost:" <> int.to_string(port))
}

@internal
pub fn health_response(sockets: beryl.Sockets) -> response.Response(ewe.Body) {
  case snapshot.queue(sockets) {
    Ok(_) -> text(200, "ok")
    Error(_) -> text(503, "unavailable")
  }
}

fn route_http(
  sockets: beryl.Sockets,
  http_request: request.Request(ewe.Connection),
  health_endpoint: HealthEndpoint,
  index_html: String,
) -> response.Response(ewe.Body) {
  case request.path_segments(http_request), health_endpoint {
    ["healthz"], HealthEndpointEnabled -> health_response(sockets)
    ["healthz"], HealthEndpointDisabled -> text(404, "Not found")
    [], HealthEndpointEnabled | [], HealthEndpointDisabled -> html(index_html)
    [_, ..], HealthEndpointEnabled | [_, ..], HealthEndpointDisabled ->
      text(404, "Not found")
  }
}

fn text(status: Int, body: String) -> response.Response(ewe.Body) {
  response.new(status)
  |> response.set_header("content-type", "text/plain; charset=utf-8")
  |> response.set_body(ewe.Text(body))
}

fn html(body: String) -> response.Response(ewe.Body) {
  response.new(200)
  |> response.set_header("content-type", "text/html; charset=utf-8")
  |> response.set_body(ewe.Text(body))
}

fn client_html(ui_mode: UiMode) -> String {
  let vote_buttons = case ui_mode {
    ReadOnly -> ""
    Voting | Presence | Full ->
      "    <button data-vote=\"gleam\">Vote Gleam</button>
    <button data-vote=\"erlang\">Vote Erlang</button>
"
  }

  let viewers_row = case ui_mode {
    ReadOnly | Voting -> ""
    Presence | Full -> "    <div id=\"viewers\">Viewers online: 0</div>\n"
  }

  let close_button = case ui_mode {
    ReadOnly | Voting | Presence -> ""
    Full -> "    <button id=\"close\" type=\"button\">Close poll now</button>\n"
  }

  let tip_row = case ui_mode {
    ReadOnly | Voting | Presence -> ""
    Full -> "  <p id=\"tip\"></p>\n"
  }

  let guide_enabled = case ui_mode {
    ReadOnly | Voting | Presence -> "false"
    Full -> "true"
  }

  let subtitle = case ui_mode {
    ReadOnly -> "Join a room to read the live poll state."
    Voting -> "Open this page in two tabs, join the same room, and vote."
    Presence ->
      "Open this page in two tabs to vote and watch live viewers update."
    Full ->
      "Open this page in two tabs to vote, watch live viewers, and close the poll."
  }

  "<!doctype html>
<html lang=\"en\">
<head>
  <meta charset=\"utf-8\">
  <meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">
  <title>beryl live poll</title>
  <style>
    body{font:16px system-ui;max-width:42rem;margin:3rem auto;padding:0 1rem}
    fieldset{display:grid;gap:.75rem;border:1px solid #bbb;border-radius:.5rem;padding:1rem}
    label{display:grid;gap:.25rem}button,input{font:inherit;padding:.6rem}
    #counts{font-size:1.2rem}#viewers{font-size:.95rem;color:#333}
    #status{min-height:1.5rem;color:#555}#tip{color:#2d5a27;font-style:italic}
  </style>
</head>
<body>
  <h1>Room-scoped live poll</h1>
  <p>" <> subtitle <> "</p>
  <label>Room <input id=\"room\" value=\"demo\" pattern=\"[A-Za-z0-9_-]+\"></label>
  <p><button id=\"join\">Join poll</button></p>
  <fieldset disabled id=\"poll\">
    <legend id=\"question\">Poll</legend>
" <> vote_buttons <> "    <div id=\"counts\">Gleam 0 / Erlang 0</div>
" <> viewers_row <> close_button <> "  </fieldset>
  <p id=\"status\">Disconnected</p>
" <> tip_row <> "  <script src=\"https://unpkg.com/phoenix@1.7.20/priv/static/phoenix.js\"></script>
  <script>
    const q = s => document.querySelector(s)
    let socket, channel
    q('#join').onclick = () => {
      if (socket) socket.disconnect()
      delete window.livePoll
      q('#poll').disabled = true
      if (q('#viewers')) q('#viewers').textContent = 'Viewers online: 0'
      if (q('#tip')) q('#tip').textContent = ''
      q('#status').textContent = 'Joining poll'
      socket = new Phoenix.Socket('/socket')
      socket.connect()
      channel = socket.channel(`poll:${q('#room').value}`, {})
      const joined = channel
      let latest
      let joinAttempt = 0
      let pending = new Map()
      function render(state) {
        if (channel !== joined) return
        if (!latest) {
          if (pending) {
            const previous = pending.get(state.generation)
            if (!previous || state.revision > previous.revision) pending.set(state.generation, state)
          }
          return
        }
        if (state.generation !== latest.generation || state.revision <= latest.revision) return
        display(state)
      }
      function display(state) {
        latest = state
        q('#question').textContent = state.question
        q('#counts').textContent = `Gleam ${state.gleam} / Erlang ${state.erlang}`
        q('#poll').disabled = !state.open
        q('#status').textContent = state.open ? 'Poll open' : 'Poll closed'
      }
      function push(event, payload = {}) {
        const attempt = joinAttempt
        joined.push(event, payload)
          .receive('ok', state => {
            if (channel !== joined || attempt !== joinAttempt) return
            if (event === 'get_state' && !latest) {
              const buffered = pending?.get(state.generation)
              pending = null
              // Only this join's correlated reply establishes its generation.
              display(state)
              if (buffered) render(buffered)
            } else render(state)
          })
          .receive('error', error => {
            if (channel !== joined || attempt !== joinAttempt) return
            if (event === 'get_state') pending = null
            q('#status').textContent = error.reason
          })
          .receive('timeout', () => {
            if (channel !== joined || attempt !== joinAttempt) return
            if (event === 'get_state') pending = null
            q('#status').textContent = `No reply to ${event}`
          })
      }
      window.livePoll = { push: (event, payload = {}) => push(event, payload) }
      joined.on('poll_state', render)
      joined.on('poll_closed', render)
      joined.on('viewers', data => {
        if (channel === joined && q('#viewers')) {
          q('#viewers').textContent = `Viewers online: ${data.count}`
        }
      })
      joined.join()
        .receive('ok', () => {
          if (channel !== joined) return
          joinAttempt += 1
          latest = undefined
          pending = new Map()
          q('#poll').disabled = true
          push('get_state')
        })
        .receive('error', error => {
          if (channel === joined) q('#status').textContent = JSON.stringify(error)
        })
      if (" <> guide_enabled <> ") {
        const guide = socket.channel('guide', {})
        guide.on('tip', tip => {
          if (channel === joined && q('#tip')) q('#tip').textContent = tip.text
        })
        guide.join()
      }
      document.querySelectorAll('[data-vote]').forEach(button => {
        button.onclick = () => push('vote', {option: button.dataset.vote})
      })
      if (q('#close')) q('#close').onclick = () => push('close_poll')
    }
  </script>
</body>
</html>"
}
