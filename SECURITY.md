# Security

This document describes beryl's security model and the deployment hardening it
assumes. beryl checks everything that WebSocket clients send, and it trusts
every Erlang distribution peer. Read the [trust boundary](#trust-boundary)
before you enable Erlang distribution.

> [!IMPORTANT]
> beryl is not yet 1.0. Minor releases can change the API or remove features,
> and beryl is not ready for production. This document describes the intended
> security model, not a guarantee.

## Supported versions

Before 1.0, only the latest minor release gets security fixes. Upgrade to the
latest release to receive them.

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

beryl has no defense against this. The security boundary is the edge of your
Erlang cluster, and keeping untrusted nodes out is a deployment task. See
[Erlang distribution hardening](#erlang-distribution-hardening).

## Client and cluster traffic

beryl's client controls do not apply to messages between nodes:

| | WebSocket clients | Erlang distribution peers |
|---|---|---|
| Source | A browser or device connected through the WebSocket transport | A peer BEAM node in your cluster |
| Trust | **Untrusted**: treat as adversarial input | **Fully trusted**: handled as internal input |
| Checks | Origin checks; `with_on_connect` authentication; join authorization in a channel's `join` callback or the `Join` arm of a raw `update`; frame-size and topic and event length limits; reserved `phx_*` event and `beryl:*` topic filtering; frame, message, join, channel, and topic rate limits; connection limits | PubSub scope tag and message shape only. Payloads and presence data are not validated |
| Enforced by | The Mist or Ewe transport and the runtime. See the [production hardening guide](https://beryl.tylerbutler.com/guides/production-hardening/) | Network isolation and mutually verified TLS distribution |

## Erlang distribution hardening

Apply these controls before you enable Erlang distribution, even on a single
node, and in development and staging as well as production. They apply to any
BEAM application with distribution enabled, whether or not it runs beryl.

### Restrict EPMD and distribution ports

Erlang distribution is reachable through the **EPMD** port mapper (TCP 4369 by
default) and a range of per-node distribution ports.

- Allow EPMD and the distribution ports **only** from other cluster nodes,
  never from the public internet or general workload networks.
- Do not run the cluster on a shared network segment where untrusted hosts can
  reach EPMD.
- Pin the distribution port so firewall rules and security groups can stay
  narrow:

  ```shell
  # vm.args
  -kernel inet_dist_listen_min 9100
  -kernel inet_dist_listen_max 9100
  ```

  Then allow 4369 and 9100 only between cluster nodes.

### Use mutually verified TLS distribution

Plain Erlang distribution traffic is unencrypted, and its handshake is not
cryptographically secure. Use **TLS distribution** (`inet_tls_dist`) with
mutual certificate verification, including on private networks. It
authenticates peers and protects inter-node traffic from eavesdropping and
tampering. See the Erlang/OTP guide
[Using TLS for Erlang Distribution](https://www.erlang.org/doc/apps/ssl/ssl_distribution.html).

### Treat the Erlang cookie as a secret, not a security control

Nodes compare a shared **Erlang cookie** when they connect. Erlang
[uses the cookie](https://www.erlang.org/doc/system/distributed.html#security)
to prevent accidental connections between clusters, not to authenticate peers
against an adversary. With plain distribution, any node that knows the cookie
and can reach a distribution port joins the cluster. A strong cookie still
prevents accidental matches and makes offline guessing harder.

- Generate a long random cookie, for example with `openssl rand -base64 48`.
- Never ship an auto-generated `~/.erlang.cookie`, and never commit a cookie
  to source control.
- Store it as a secret: a secrets manager, an orchestrator secret, or a file
  with `0400` permissions owned by the runtime user. Keep it out of image
  layers, environment dumps, and logs.
- Rotate it if it may have been exposed.

### Keep cluster membership closed

- Run beryl in a dedicated cluster whose membership you control, and do not
  connect nodes you do not trust.
- Prefer static topologies or a vetted cluster-formation mechanism to open
  auto-discovery that could admit an unexpected node.

## Limit frame size at an edge proxy

beryl checks `with_max_inbound_frame_bytes` only after the transport has
assembled a frame, so the limit does not bound transport memory. One
connection can exhaust node memory with a large frame sent slowly or with many
fragments.

In production, put an edge proxy or load balancer in front of beryl. Set a
WebSocket frame or message size limit at or below
`with_max_inbound_frame_bytes`, and a matching size limit for the upgrade
request. See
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
`include_payloads`. Previews can record user data, so turn them on only where
the logs cannot expose secrets. See
[Payload previews](https://beryl.tylerbutler.com/guides/observability/#payload-previews).
