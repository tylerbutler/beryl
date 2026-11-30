# Security

This document describes what beryl trusts, what it checks, and the settings it
provides. beryl checks everything that WebSocket clients send, and it trusts
every Erlang distribution peer. Read the [trust boundary](#trust-boundary)
before you enable Erlang distribution.

> [!IMPORTANT]
> beryl is not yet 1.0. Minor releases can change the API or remove features,
> and beryl is not ready for production. This document describes the intended
> security model, not a guarantee.

## Supported versions

Only the latest minor release gets security fixes. Upgrade to the latest
release to receive them.

## Reporting a vulnerability

Report suspected vulnerabilities privately through
[GitHub private vulnerability reporting](https://github.com/tylerbutler/beryl/security/advisories/new).
Do not open a public issue with the details. If the form is unavailable, open
an issue that asks for a private contact and leave the details out. We will
acknowledge the report and agree on a fix and disclosure timeline with you.

## Trust boundary

beryl uses Erlang distribution for two features:

- **PubSub** (`beryl/pubsub`) uses Erlang `pg` process groups. Broadcasts reach
  subscribers on every connected node.
- **Presence** (`beryl/presence`) replicates CRDT state between nodes, so
  presence is eventually consistent across the cluster.

Both send messages directly between BEAM nodes. The receiving node does not
authenticate them. It checks the PubSub scope tag and message shape, but not
the payload. This is the standard BEAM model:

> **Every Erlang distribution peer is fully trusted.** A node that can connect
> to your cluster is, for security purposes, part of your application.

Distributed Erlang lets a peer run arbitrary code on connected nodes, so a
hostile or compromised peer compromises the node and can reach the rest of the
cluster. Through beryl alone, such a peer can also:

- Publish any internal PubSub message, including to reserved `beryl:*` topics
  that clients cannot reach. The runtime handles these as cluster input.
- Send a payload of the wrong type. A subscriber can then receive a value of
  the wrong type or crash.
- Inject or corrupt presence replication data, which changes who appears
  present across the cluster.
- Cause unbounded fan-out work by broadcasting to high-cardinality topics.
- Reach any code path that assumes its input came from a trusted node.

None of beryl's client controls apply to distribution peers, and beryl has no
setting that secures distribution. Keeping untrusted nodes out of the cluster
is your deployment's responsibility; Erlang describes its
[distribution security model](https://www.erlang.org/doc/system/distributed.html#security).

## Client controls

beryl treats every WebSocket client as untrusted. It always drops reserved
`phx_*` events, messages to reserved `beryl:*` topics, and messages with a
stale `join_ref`, and clients cannot send events to topics they have not
joined.

These settings control the rest. `server.` settings belong to
`beryl/transport/server.TransportConfig`; the others belong to `beryl.Config`.

| Control | Settings |
|---|---|
| Origin checks | Same authority by default; `server.with_allowed_origins`, or `server.with_allow_all_origins` to turn them off |
| Authentication before the upgrade | `server.with_on_connect` |
| Topic authorization | A channel's `join` callback, or the `Join` arm of a raw `update` |
| Frame, topic, and event size | `with_max_inbound_frame_bytes`, `with_max_topic_length`, `with_max_event_length` |
| Joined topics per socket | `with_max_joined_topics_per_socket` |
| Rate limits | `with_frame_rate`, `with_message_rate`, `with_join_rate`, `with_channel_rate`, `with_channel_rate_max_keys_per_socket`, `with_topic_rate` |
| Connection limits | `with_max_connections`, `with_max_connections_per_ip`, `with_connection_rate_per_ip`, and `server.with_client_ip_extractor` to choose the client address |
| Idle sockets | `with_heartbeat` |
| Outbound buffering | `server.with_outbound_limits` |
| Queue and callback budgets | `with_router_queue_limits`, `with_connection_queue_limits`, `with_socket_queue_limits`, `with_worker_queue_limits`, `with_effect_limits` |

The [production hardening guide](https://beryl.tylerbutler.com/guides/production-hardening/)
gives the defaults and how to choose values.

### Frame size and transport memory

beryl checks `with_max_inbound_frame_bytes` only after the transport has
assembled a frame, so the limit does not bound transport memory. One
connection can exhaust node memory with a large frame sent slowly or with many
fragments. Limit WebSocket frame size and upgrade request size before traffic
reaches beryl, at or below `with_max_inbound_frame_bytes`. See
[Limit frame size at an edge proxy](https://beryl.tylerbutler.com/guides/production-hardening/#limit-frame-size-at-an-edge-proxy).

## Atom table limits

Erlang atoms are never garbage-collected, and the atom table has a fixed size.
If a request or another high-cardinality source can create new atoms, the
table fills and the VM crashes.

These functions create atoms:

- `pubsub.config_with_scope(name)` converts `name` to an atom. Pass only a
  fixed value that the operator chooses, never one derived from a user or a
  request. If you do not need a custom scope, use `pubsub.default_config()`,
  which uses the fixed `beryl_pubsub` scope.
- `beryl.child_spec`, `channel.child_spec`, `presence.child_spec`,
  `group.child_spec`, and `group.child_spec_with_config` create new
  process-name atoms on every call. Call them at startup, not per request or
  per tenant.
- `beryl_heirloom.with_named_table` converts the table name to an atom when
  the table is created. Use a fixed set of names.

## Logs

Debug logs omit payload and frame previews unless you turn them on with
`include_payloads` in `beryl.logging_config`. Previews can record user data,
so turn them on only where the logs cannot expose secrets. See
[Payload previews](https://beryl.tylerbutler.com/guides/observability/#payload-previews).
