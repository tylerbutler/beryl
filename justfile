# beryl workspace tasks — gleam packages are managed by trellis
# (https://trellis.tylerbutler.com); see [tools.trellis] in gleam.toml.

# === ALIASES ===
alias b := build
alias t := test
alias f := format
alias c := check
alias d := docs

default:
    @just --list

# === DEPENDENCIES ===

# Download all dependencies (gleam packages + pnpm workspaces)
deps: deps-gleam
    pnpm -C examples install
    pnpm -C website install

# Download Gleam dependencies for default workspace members and standalone fixtures
deps-gleam:
    node scripts/prepare-gleam-deps.mjs
    node website/scripts/check-snippets.mjs --deps-only

# Check dependency preparation, cache reuse, artifact transfer, and docs policy
deps-test:
    node --test scripts/prepare-gleam-deps.test.mjs scripts/archive-gleam-deps.test.mjs scripts/docs-tender.test.mjs

# === BUILD ===

# Build all packages (Erlang target)
build *ARGS:
    trellis run build {{ ARGS }}

# Build with warnings as errors
build-strict:
    trellis run build --strict

# === TESTING ===

# Run all tests (optionally scope to packages: `just test beryl_mist`)
test *PACKAGES:
    BERYL_PARALLEL_TESTS=1 trellis run test {{ PACKAGES }}
    @packages='{{ PACKAGES }}'; case " $packages " in "  "|*" beryl "*) cd packages/beryl && gleam test -- --tag serial ;; esac
    @packages='{{ PACKAGES }}'; case " $packages " in "  "|*" beryl "*) just test-distributed ;; esac

# Presence dependency compatibility and real-node recovery, including retirement
test-distributed:
    cd packages/beryl && gleam build && erl +S 4:4 -noshell -pa build/dev/erlang/*/ebin -eval 'case eunit:test([beryl_presence_state_compatibility_test, beryl_presence_distributed_test], [verbose]) of ok -> halt(0); _ -> halt(1) end.'

# Build and run the same portable protocol cases on both targets
protocol-test:
    trellis run build --strict --target all beryl_protocol
    trellis run test --target all beryl_protocol
    node --test scripts/protocol-operation-kinds.test.mjs

# Install the optional Bend proof checker and its matching Lean kernel toolchain
protocol-pilot-deps:
    mise trust verification/protocol/.mise.toml
    mise -C verification/protocol install github:bendlang/bend github:leanprover/lean4

# Check Bend laws and compare the reference model with both Gleam targets
protocol-pilot:
    mise -C verification/protocol exec -- node --test check.test.mjs

# Exercise extracted ETS ownership alongside consumer-owned heirloom modules
namespace-test:
    node scripts/prepare-gleam-deps.mjs heirloom_namespace
    cd scripts/fixtures/heirloom_namespace && gleam format --check src && gleam clean && gleam build --warnings-as-errors && gleam run

# Test Phoenix framing and the Durable Object host in the Cloudflare runtime
portable-host-test:
    pnpm -C examples/portable_channels test
    node --test scripts/check-portable-deps.test.mjs
    node scripts/check-portable-deps.mjs

# === CODE QUALITY ===

# Format source code in every package
format:
    trellis run format

# Check formatting without changes
format-check:
    trellis run format --check

# Type check without building
check:
    trellis run check

# Run the glinter linter (packages only; examples are excluded)
lint:
    trellis run lint

# Analyze package Erlang sources against their compiled Gleam modules
dialyzer: build-strict
    bash scripts/check-ffi-dialyzer.sh

# Check package Erlang sources for undefined function calls
xref: build-strict
    bash scripts/check-ffi-xref.sh

# Run all BEAM FFI checks
beam-check: dialyzer xref

# Check workspace invariants (members, graph, versions, fragments)
doctor:
    trellis doctor

# Report locked dependency licences (defaults to the library packages)
audit-licences *PACKAGES="beryl_heirloom beryl_protocol beryl beryl_mist beryl_ewe":
    mise exec -- trellis run audit-licences --serial {{ PACKAGES }}

# Report known vulnerabilities; findings do not fail this task
audit-vulns *PACKAGES="beryl_heirloom beryl_protocol beryl beryl_mist beryl_ewe":
    mise exec -- trellis run audit-vulns --serial {{ PACKAGES }}

# Enforce each package's licence policy and vulnerability threshold
audit-check *PACKAGES="beryl_heirloom beryl_protocol beryl beryl_mist beryl_ewe":
    mise exec -- trellis run audit-check --serial --keep-going {{ PACKAGES }}

# Generate reproducible CycloneDX SBOMs in each package's build directory
sbom *PACKAGES="beryl_heirloom beryl_protocol beryl beryl_mist beryl_ewe":
    mise exec -- trellis run sbom --serial {{ PACKAGES }}

# === DOCUMENTATION ===

# Build Gleam API documentation for publishable workspace packages
gleam-docs:
    trellis run docs

# Build documentation: Gleam docs + regenerated website reference pages
docs: gleam-docs
    cd website && pnpm run generate:reference

# Render the architecture deck to HTML
deck:
    npx -y -p @marp-team/marp-core -p @marp-team/marp-cli marp docs/architecture-deck.md --engine docs/marp.engine.mjs --html -o docs/architecture-deck.html

# === CHANGELOG / RELEASE ===

# Create a new changelog entry, e.g. `just change beryl Fixed "handle X"`
change PACKAGE KIND BODY:
    trellis changelog new --package {{ PACKAGE }} --kind {{ KIND }} --body "{{ BODY }}"

# Check fragments against changes since main
changelog-check:
    trellis changelog check --base origin/main

# Preview the next versions computed from unreleased fragments
version-plan *ARGS:
    trellis version plan {{ ARGS }}

# Prepare a release PR from main; this pushes release/pending
release-pr *ARGS:
    trellis release pr {{ ARGS }} --prepare-command "just namespace-test && just site-reference"

# === WEBSITE ===

# Start website dev server
site-dev:
    pnpm -C website dev

# Install website dependencies
site-deps:
    pnpm -C website install

# Regenerate website reference docs (delegates to `docs`, which regenerates them)
site-reference: docs

# Test the website reference docs generator
site-reference-test:
    pnpm -C website test:reference

# Test snippet extraction, source-region excerpts, and strict compilation regressions
site-snippets-test:
    pnpm -C website test:snippets
    pnpm -C website test:regions

# Type-check documentation fragments and complete published quick starts
site-snippets: gleam-docs site-snippets-test
    pnpm -C website check:snippets

# Build website
site-build: site-reference
    pnpm -C website build:site

# Check website (Astro check)
site-check: site-reference
    pnpm -C website check:astro

# Check, build, and exercise the browser-only tutorial demos
site-demos-test:
    pnpm -C website check:astro
    CI=1 pnpm -C website build:site
    pnpm -C website test:demos

# Clean website build artifacts
site-clean:
    pnpm -C website clean

# === EXAMPLES ===

# List all examples
examples-list:
    @ls examples/

# Build all examples
examples-build: examples-client-build
    trellis run build chatroom collab_document cursor example_helper showcase load_test live_poll collab_docs_client lustre_presence_client

# Build JavaScript clients used by examples
examples-client-build:
    pnpm -C examples/collab_docs build:client
    pnpm -C examples/lustre_presence build:client

# Install example test dependencies (Playwright)
examples-deps:
    pnpm -C examples install

# Run example Playwright tests
examples-test: examples-build
    pnpm -C examples/cursors test
    pnpm -C examples/chatrooms test
    pnpm -C examples/collab_docs test
    pnpm -C examples/lustre_presence test
    pnpm -C examples/showcase test
    cd examples/live_poll && LIVE_POLL_STEP=4 node ../node_modules/@playwright/test/cli.js test
    cd examples/live_poll && LIVE_POLL_STEP=5 node ../node_modules/@playwright/test/cli.js test

# Build the cursors example Docker image (must run from repo root for path-based beryl dep)
examples-cursors-docker tag="beryl-cursors":
    docker build -f examples/cursors/Dockerfile -t {{ tag }} .

# Run the headless benchmark target with Ewe or Mist.
load-server-ewe:
    cd examples/load_test && gleam run -m load_test/ewe_server

load-server-mist:
    cd examples/load_test && gleam run -m load_test/mist_server

# Build the benchmark image from the repository root. Select SERVER=ewe|mist.
load-server-docker server="ewe" tag="beryl-load-test":
    docker build -f examples/load_test/Dockerfile --build-arg SERVER={{ server }} -t {{ tag }} .

# === MAINTENANCE ===

# Remove build artifacts
clean:
    trellis run clean
    pnpm -C website clean

# === CI ===

# Run all CI checks (format, check, test, build, examples)
ci: deps-test audit-check namespace-test format-check docs site-snippets beam-check test protocol-test portable-host-test examples-test site-demos-test

# Alias for PR checks
alias pr := ci

# Run extended checks for main branch
main: ci docs

# === LOAD TESTING ===

# Install the optional codec benchmark toolchain and package dependencies
bench-codec-deps:
    cd benchmarks/codec && mise install elixir
    cd benchmarks/codec && mise exec -- mix local.hex --force --if-missing
    cd benchmarks/codec && mise exec -- node ../../scripts/prepare-gleam-deps.mjs beryl_codec_bench

# Check codec benchmark fixtures without running measurements
bench-codec-check:
    cd benchmarks/codec && mise exec -- gleam format --check
    cd benchmarks/codec && mise exec -- gleam build --warnings-as-errors
    cd benchmarks/codec && mise exec -- gleam test

# Measure codec operations locally; first run bench-codec-deps
bench-codec:
    git rev-parse HEAD
    cd benchmarks/codec && mise exec -- gleam --version
    cd benchmarks/codec && mise exec -- elixir --version
    cd benchmarks/codec && mise exec -- gleam run -m beryl_codec_bench

# Parse every local k6 JavaScript file without contacting a target
load-syntax:
    npm --prefix load/k6 run syntax

# Run pure client, configuration, profile, and lifecycle checks
load-helpers:
    npm --prefix load/k6 run check

# Validate local helpers and inspect the selected script with official k6
load-check profile="protocol-smoke":
    just load-syntax
    just load-helpers
    docker run --rm -v "$PWD:/work" -w /work grafana/k6:2.1.0 inspect -e PROFILE="{{ profile }}" -e TARGET_URL="ws://example.invalid/socket" -e HTTP_TARGET_URL="http://example.invalid/health" load/k6/run.js

# Run a profile; target may be one URL or comma-separated cluster URLs
load-run profile target transport="unknown":
    mkdir -p load/results
    docker run --rm --network host --user "$(id -u):$(id -g)" -v "$PWD:/work" -w /work -e PROFILE="{{ profile }}" -e TARGET_URLS="{{ target }}" -e TRANSPORT="{{ transport }}" -e VUS -e RATE -e DURATION -e PREALLOCATED_VUS -e MAX_VUS -e WS_PATH -e TOKEN -e TOKEN_PARAM -e TOPICS -e CONNECT_TIMEOUT_MS -e REPLY_TIMEOUT_MS -e LEAVE_TIMEOUT_MS -e HEARTBEAT_INTERVAL_MS -e HEARTBEAT_TIMEOUT_MS -e EXPIRED_REF_LIMIT -e TOPIC -e EVENT -e HTTP_TARGET_URL -e SESSION_DURATION_MS -e OPERATION_INTERVAL_MS -e DELIVERY_TIMEOUT_MS -e BROADCAST_TOPIC -e BROADCAST_EVENT -e BROADCAST_DELIVERY_EVENT -e BROADCAST_ACK_EVENT -e BROADCAST_GROUP_SIZE -e BROADCAST_EXPECTED_RECIPIENTS -e BROADCAST_WARMUP_MS -e PRESENCE_TRACK_EVENT -e PRESENCE_UNTRACK_EVENT -e PRESENCE_DELIVERY_EVENT -e GUARDRAIL_TOPIC -e GIT_SHA -e RUNTIME -e HARDWARE -e SOURCE_IP -e CLUSTER -e LOAD_GENERATOR -e LOAD_GENERATOR_INDEX -e LOAD_GENERATOR_COUNT -e EXECUTION_SEGMENT -e EXECUTION_SEGMENT_SEQUENCE -e TARGET_LABEL -e RUN_ID -e SUMMARY_PATH grafana/k6:2.1.0 run load/k6/run.js
