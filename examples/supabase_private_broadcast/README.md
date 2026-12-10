# Private Broadcast

Two fixture tenants join the same private topic without receiving each other's
messages. This example implements one part of Supabase Realtime with the public
beryl channel, transport, and PubSub APIs. It does not require a database.

## Run the example

From this directory, run `gleam run`. The server prints a loopback WebSocket
URL with an ephemeral port. Connect a Phoenix V2 text-frame client, such as
`websocat`, with one of these `Authorization: Bearer <token>` headers:

| Token | Tenant | Read | Write |
| --- | --- | --- | --- |
| `demo-amber-writer` | Amber | Yes | Yes |
| `demo-amber-reader` | Amber | Yes | No |
| `demo-amber-write-only` | Amber | No | Yes |
| `demo-indigo-writer` | Indigo | Yes | Yes |

Send a private join on each connection. Send the second line on a writer's
connection to publish. Each line is a separate WebSocket text frame.

```text
["1","1","realtime:updates","phx_join",{"config":{"private":true,"broadcast":{"ack":true,"self":false}}}]
["1","2","realtime:updates","broadcast",{"type":"broadcast","event":"update","payload":{"text":"hello"}}]
```

Join an Amber writer, an Amber reader, and an Indigo writer. When the Amber
writer sends, the Amber reader gets the event and the Indigo writer does not.
The sender receives a reply if it set `ack: true` and a copy of the event if it
set `self: true`. Both options default to `false`. An acknowledgment reports
the channel's result, not delivery to recipients. A read-only client can join
and receive events. Its sends get an unauthorized reply with `ack: true` and
no reply with `ack: false`. A client without read permission cannot join.

Run `just test supabase_private_broadcast` from the repository root. The
Gluegun fixture opens real Ewe WebSockets and checks both directions of tenant
isolation, scoped PubSub fan-out, permissions, replies, and sender exclusion.

## Where tenant routing happens

The application checks the fixture header before upgrade and selects a beryl
runtime. It passes the verified principal in transport metadata. The channel
uses that metadata for read and write policy. A join or Broadcast message
cannot select a tenant. Both runtimes register the unchanged `realtime:updates`
topic, with a distinct, fixed PubSub scope for each runtime.

Channel broadcast actions target the joined wire topic. They do not expose a
separate subscription key for a shared runtime. This example uses two
preconfigured partitions; it does not create a PubSub scope atom for each
tenant added at runtime. The fixture credentials are only for local use.

## Upstream and compatibility

This is an independent implementation of
[Supabase Realtime's private join][join] and [Broadcast behavior][broadcast]
at revision `5b4f92db8c647a0abecd336b0df9a01a5bcea284`, licensed under
[Apache-2.0][license]. No upstream code or fixture data is copied.

The example uses the standard Phoenix text codec, not the Supabase SDK's
[custom binary Broadcast kinds 3 and 4][serializer]. An SDK connection or
join would not prove Broadcast compatibility. The example does not cover
Postgres CDC, RLS, persistence, replay, or long polling.

[join]: https://github.com/supabase/realtime/blob/5b4f92db8c647a0abecd336b0df9a01a5bcea284/lib/realtime_web/channels/realtime_channel.ex#L118-L169
[broadcast]: https://github.com/supabase/realtime/blob/5b4f92db8c647a0abecd336b0df9a01a5bcea284/lib/realtime_web/channels/realtime_channel/broadcast_handler.ex#L188-L215
[license]: https://github.com/supabase/realtime/blob/5b4f92db8c647a0abecd336b0df9a01a5bcea284/LICENSE
[serializer]: https://github.com/supabase/supabase-js/blob/a50f6002d96c157d54738e5c4e1bfc71c2a4c834/packages/core/realtime-js/src/lib/serializer.ts#L11-L63
