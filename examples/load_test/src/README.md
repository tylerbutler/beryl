# Benchmark server entry points

## Overview

`gleam run` starts Ewe by default. Set `SERVER=mist` to run the same
benchmark app and HTTP endpoints on Mist.

## Interface

- `load_test/ewe_server.gleam:main` and `load_test/mist_server.gleam:main` start the transports.
- `load_test_bench_ffi.erl:wait_elapsed` supplies benchmark delay.
- `load_test_runtime_snapshot_ffi.erl:snapshot` supplies BEAM statistics.
- [Shared app modules](./load_test/README.md) own benchmark behavior.

## Invariants

- Both entry points mount the WebSocket transport at `/socket`.
- `load_test/app.gleam:port` and `bind_address` default to `127.0.0.1:8000`;
  environment variables can override them.
- `load_test_bench_ffi.erl:wait_elapsed` returns immediately for nonpositive
  durations and otherwise waits against a monotonic deadline.

## Side effects

- Each `main` starts a listener, prints its address, and sleeps indefinitely.
- The FFI reads runtime counters or busy-waits to model callback delay.

## Verification

From the repository root: `cd examples/load_test && gleam build`.
