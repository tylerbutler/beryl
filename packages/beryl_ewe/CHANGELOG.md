# beryl_ewe changelog

## v0.3.4 - 2026-12-25

### Dependencies

#### The beryl dependency updates.

Updated beryl to 0.7.1.

## v0.3.3 - 2026-12-12

### Fixed

#### HTTP/2 connections watch their admitted runtime.

The lifecycle watcher starts only after successful connection initialization and monitors the runtime that admitted the socket. Runtime restarts cannot attach the watcher to a different owner. Unavailable runtimes follow the normal connection close path.

#### Runtime exit cancels stalled HTTP/2 WebSocket writes.

HTTP/2 WebSockets now end when their owning beryl runtime exits, even when
flow control blocks an outbound write. The affected stream releases its
connection slot and Ewe discards its unsent buffered output. The shared
HTTP/2 connection stays open for streams owned by other runtimes. HTTP/1
behavior is unchanged.


### Dependencies

#### The beryl dependency updates.

Updated beryl to 0.7.0.

## v0.3.2 - 2026-11-23

### Dependencies

#### The beryl dependency updates.

Updated beryl to 0.6.2.

## v0.3.1 - 2026-11-20

### Dependencies

#### The beryl dependency updates.

Updated beryl to 0.6.1.

## v0.3.0 - 2026-11-18

### Changed

- Upgrade Ewe to 9.0.0. Handler responses now use ewe.Body instead of ewe.ResponseBody; applications must also update Ewe body constructors and server builder labels. Route HTTP/2 extended CONNECT through the same admission checks as HTTP/1 WebSockets, using the parsed authority for same-origin checks.

### Fixed

- Preserve Ewe socket-write error reasons for outbound text and binary frames.
- Release connection slots and runtime sockets when clients disconnect during WebSocket initialization before the socket handoff.

### Dependencies

- Updated beryl to 0.6.0

## v0.2.3 - 2026-09-24

### Fixed

- Clarify that total connection limits apply independently to each beryl system on a node.

### Dependencies

- Remove the unused direct gleam_crypto dependency.
- Updated beryl to 0.5.0

## v0.2.2 - 2026-08-25

### Dependencies

- Updated beryl to 0.4.1

## v0.2.1 - 2026-08-24

### Dependencies

- Updated beryl to 0.4.0

## v0.2.0 - 2026-08-21

### Changed

- BREAKING: `with_on_connect` now returns ordered connection metadata in `Result(List(#(String, String)), ConnectError)`. Beryl merges this metadata into `ConnectSeed.metadata` instead of treating the callback as a `Nil`-only authentication gate.

### Dependencies

- Updated beryl to 0.3.0

## v0.1.1 - 2026-08-07

### Dependencies

- Updated beryl to 0.2.0

## v0.1.0 - 2026-08-07

### Added

- Initial release: Ewe WebSocket transport for beryl. Mirrors the beryl_mist config-builder and handler API using Ewe request and response types, with socket-level authentication, Origin policies, Phoenix version negotiation, and edge enforcement of frame-size, rate, and connection limits.

### Dependencies

- Update locked Gleam dependencies.
- Updated beryl to 0.1.0
