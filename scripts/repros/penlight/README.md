# Penlight Erlang reproductions

This standalone package reproduces two runner bugs and one coverage reporting
defect in Penlight 0.3.0. It has no beryl, Git, or local path dependencies.
Copy this directory to run it outside the beryl workspace.

Tested with Gleam 1.19.2 and Erlang/OTP 28. Penlight's documentation lists OTP 29
as its verified Erlang runtime; these results cover OTP 28.

## Baseline

```sh
cd scripts/repros/penlight
export ERL_FLAGS='+S 4:4'
gleam deps download
gleam test
```

The baseline gleeunit runner passes all three tests with exit status 0.
Keep the generated `manifest.toml` to use the same dependency versions.

## Exception stacks change inside callbacks

```sh
gleam run -m penlight -- --no-config --no-coverage \
  --filter exception_stack_test --timeout 15000 --no-color
```

Expected: the callback raises an exception with one explicit frame named
`failure`, and its caller catches that original stack.

Observed: exit status 1. The caller receives
`["exception_stack_test", "failure"]` instead of `["failure"]`.
This reproduces the stack-sensitive beryl test failure without beryl or coverage.

Penlight's [`with_location` helper](https://github.com/altenwald/penlight/blob/v0.3.0/src/penlight_ffi.erl#L116-L118)
prepends a frame when re-raising an exception. Its
[call transformation](https://github.com/altenwald/penlight/blob/v0.3.0/src/penlight_ffi.erl#L132-L139)
also wraps calls inside callbacks supplied to the code under test. Those
calls can raise a modified stack that the code under test catches before the
exception reaches the runner.
Diagnostic instrumentation changes the behavior under test.

## Peer nodes cannot execute local closures

```sh
gleam run -m penlight -- --no-config --no-coverage \
  --filter peer_callback_test --timeout 15000 --no-color
```

Expected: a local Gleam closure returns `42` when invoked on an OTP peer.

Observed: exit status 1 with `Badfun`. This reproduces the three
`beryl_heirloom` peer-callback failures with one closure and no ETS code.
The test helper stops its peer in a `try`/`after` block.

Penlight [loads rewritten test modules in memory](https://github.com/altenwald/penlight/blob/v0.3.0/src/penlight_ffi.erl#L103-L113).
The peer loads the original modules from disk. A serialized local closure
identifies its module's code version, which differs between the two nodes.
The peer therefore cannot execute the closure, even with coverage disabled.

## External declarations inflate uncovered line counts

```sh
gleam run -m penlight -- --no-config --coverage \
  --filter external_coverage_test --timeout 15000 --no-color \
  --json build/repro-results.json
```

Expected: the test passes after calling `erlang:abs(-42)` and an ordinary Gleam
function. The only executable Gleam body line is covered.

Observed: exit status 0 and one passing test, but 50% coverage. The JSON report
contains these counts for `src/penlight_repro.gleam`:

```json
{"3": 0, "7": 1}
```

Line 3 declares `absolute`; line 7 contains the covered `add_one` expression.
Gleam compiles the test's `absolute` call to `erlang:abs`, bypassing the generated
Gleam wrapper. Penlight's [coverage collector](https://github.com/altenwald/penlight/blob/v0.3.0/src/penlight_ffi.erl#L83-L88)
counts that unused wrapper as an uncovered source declaration. It does not
indicate a missing test for the foreign operation.

Measuring Erlang FFI source or aggregating distributed EUnit coverage would
require additional coverage support. Those scope limits are separate from the
false uncovered declaration reproduced here.
